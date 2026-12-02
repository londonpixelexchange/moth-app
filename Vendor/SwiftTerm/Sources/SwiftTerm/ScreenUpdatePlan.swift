// Pure lookahead for completed-chunk frontends. Unsupported controls, scrolling
// and grapheme edits end the eligible run without changing terminal contents.
struct ScreenUpdatePlan {
    struct State {
        var x: Int,y: Int,top: Int,bottom: Int
        var attribute: Attribute
        var hidden: Bool
        var last: (y: Int,x: Int,cols: Int,rows: Int)
        var visibilityChanged = false
        var lineFeed = false
    }
    let end: Int
    let state: State
    struct PreservedWrite {
        var operation: Int,row: Int,column: Int,start: Int,end: Int
        var attribute: Attribute
        var supported: Bool
        var erase = false
    }
    let preserved: [PreservedWrite]

    private struct Mask: Equatable {
        var low: UInt64,high: UInt64
        static func bits(_ n: Int) -> UInt64 { n == 64 ? .max : (UInt64(1) << n)-1 }
        init(columns: Int) {
            low = Self.bits(min(columns,64));high = Self.bits(max(0,columns-64))
        }
        mutating func erase(_ start: Int,_ end: Int) {
            low &= ~(Self.bits(min(end,64)) ^ Self.bits(min(start,64)))
            high &= ~(Self.bits(max(0,end-64)) ^ Self.bits(max(0,start-64)))
        }
        func adding(_ start: Int,_ end: Int) -> Mask {
            var result = self
            result.low |= Self.bits(min(end,64)) ^ Self.bits(min(start,64))
            result.high |= Self.bits(max(0,end-64)) ^ Self.bits(max(0,start-64))
            return result
        }
        func overlaps(_ other: Mask) -> Bool { low & other.low != 0 || high & other.high != 0 }
        var empty: Bool { low == 0 && high == 0 }
    }
    private struct Operation {
        // A write replaces cells; a deletion transfers rows and creates blanks.
        var deletion: Bool,row: Int,column: Int,count: Int
        var wrap = false
    }
    private struct Boundary {
        var operation: Int,position: Int,state: State
        var touched: [Mask]
    }

    /// Avoid planning ordinary single updates. Word probes skip bytes that
    /// cannot contain ESC; candidate positions still receive an exact match.
    private static func hasRepeatedHides(_ data: ArraySlice<UInt8>,from start: Int) -> Bool {
        data.withUnsafeBufferPointer { bytes in
            var position = start-data.startIndex,found = 0
            while position+5 < bytes.count {
                if bytes.count-position >= 8 {
                    let word = UnsafeRawPointer(bytes.baseAddress!.advanced(by:position)).loadUnaligned(as:UInt64.self)
                        ^ 0x1b1b1b1b1b1b1b1b
                    if (word &- 0x0101010101010101) & ~word & 0x8080808080808080 == 0 {
                        position += 8;continue
                    }
                }
                if bytes[position] == 0x1b,bytes[position+1] == 0x5b,bytes[position+2] == 0x3f,
                   bytes[position+3] == 0x32,bytes[position+4] == 0x35,bytes[position+5] == 0x6c {
                    found += 1
                    if found == 2 { return true }
                    position += 6
                } else { position += 1 }
            }
            return false
        }
    }

    /// Live prefix writes are preserved; the retained suffix replaces obsolete cells
    /// and preserves identities
    /// of original rows that survive. Deletion only moves rows upward, so an
    /// untouched original position is a sufficient identity proof.
    static func make(_ data: ArraySlice<UInt8>,from start: Int,columns: Int,rows: Int,base: Int,
                     initial: State,cache: inout UnicodeScalarPrintCache) -> ScreenUpdatePlan? {
        guard columns > 0,columns <= 128,rows > 0,rows <= 64,
              start >= data.startIndex,start < data.endIndex,
              hasRepeatedHides(data,from:start) else { return nil }
        var operations: [Operation] = [],boundaries: [Boundary] = []
        operations.reserveCapacity(min(4096,data.count/8))
        var firstDeletion = Array(repeating:Int.max,count:rows)
        var firstWrapChange = Array(repeating:Int.max,count:rows)
        var touched = Array(repeating:Mask(columns:0),count:rows)
        var writes: [PreservedWrite] = []
        var state = initial
        data.withUnsafeBufferPointer { bytes in
            var p = start-data.startIndex
            scan: while p < bytes.count,operations.count < 4096 {
                let byte = bytes[p]
                if byte == 13 { state.x = 0;p += 1;continue }
                if byte == 10 {
                    // A scrolling line feed has history and row effects owned
                    // by the established path. Ordinary movement is local.
                    guard state.y != state.bottom else { break }
                    state.y = min(rows-1,state.y+1)
                    state.x = min(columns-1,state.x);state.lineFeed = true
                    p += 1;continue
                }
                if byte >= 32,byte < 127 || (byte >= 0xc2 && byte <= 0xf4) {
                    if state.x == columns {
                        guard state.y < state.bottom,state.y < rows-1 else { break }
                        state.x = 0;state.y += 1
                        firstWrapChange[state.y] = min(firstWrapChange[state.y],operations.count)
                        operations.append(Operation(deletion:false,row:state.y,column:0,count:0,wrap:true))
                    }
                    let column = state.x,row = state.y
                    guard column >= 0,column < columns,row >= 0,row < rows else { break }
                    var stopped = false,lastLead = column
                    var ascii = true
                    let begin = p
                    while p < bytes.count {
                        let end = EscapeSequenceParser.printableASCIIEnd(bytes,from:p)
                        if end > p {
                            let count = min(end-p,columns-state.x)
                            state.x += count;lastLead = state.x-1;p += count
                            if p < end { break }
                        }
                        guard p < bytes.count,bytes[p] >= 0xc2,bytes[p] <= 0xf4 else { break }
                        guard let scalar = OrdinaryUTF8Decoder.scalar(bytes,at:p,cache:&cache),
                              Int(scalar.width) <= columns-state.x else { stopped = true;break }
                        ascii = false
                        lastLead = state.x;state.x += Int(scalar.width);p += scalar.bytes
                    }
                    if p > begin {
                        if firstDeletion[row] == Int.max {
                            writes.append(PreservedWrite(operation:operations.count,row:row,column:column,
                                start:data.startIndex+begin,end:data.startIndex+p,attribute:state.attribute,supported:ascii))
                        }
                        operations.append(Operation(deletion:false,row:row,column:column,count:state.x-column))
                        let updated = touched[row].adding(column,state.x)
                        if updated != touched[row] { touched[row] = updated }
                        state.last = (base+row,lastLead,columns,rows)
                    }
                    if stopped || p == begin { break }
                    continue
                }
                guard byte == 0x1b,p+2 < bytes.count,bytes[p+1] == 0x5b else { break }
                let absolute = data.startIndex+p
                if let fast = EscapeSequenceParser.decodeFastCSI(data,from:absolute) {
                    if fast.kind == 72 {
                        state.x = min(columns-1,max(1,fast.second)-1)
                        state.y = min(rows-1,max(1,fast.first)-1)
                    } else if let attribute = fast.applyingColor(to:state.attribute) {
                        state.attribute = attribute
                    } else { break }
                    p = fast.end-data.startIndex;continue
                }
                if p+5 < bytes.count,bytes[p+2] == 0x3f,bytes[p+3] == 0x32,bytes[p+4] == 0x35,
                   bytes[p+5] == 0x6c || bytes[p+5] == 0x68 {
                    if bytes[p+5] == 0x6c {
                        boundaries.append(Boundary(operation:operations.count,position:absolute,state:state,touched:touched))
                    }
                    let hidden = bytes[p+5] == 0x6c
                    state.visibilityChanged = state.visibilityChanged || hidden != state.hidden
                    state.hidden = hidden;p += 6;continue
                }
                var q = p+2,values = [Int](),value = 0,digits = 0
                while q < bytes.count {
                    let b = bytes[q]
                    if b >= 48,b <= 57 {
                        guard digits < 3 else { break scan }
                        value = value*10+Int(b)-48;digits += 1;q += 1
                    } else if b == 0x3b {
                        guard values.count < 1 else { break scan }
                        values.append(value);value = 0;digits = 0;q += 1
                    } else { break }
                }
                guard q < bytes.count else { break }
                if q > p+2 { values.append(value) }
                switch bytes[q] {
                case 0x4b:
                    guard values.count <= 1,(values.first ?? 0) == 0 else { break scan }
                    guard state.x >= 0,state.x <= columns,state.y >= 0,state.y < rows else { break scan }
                    if firstDeletion[state.y] == Int.max {
                        writes.append(PreservedWrite(operation:operations.count,row:state.y,column:state.x,
                            start:0,end:0,
                            attribute:Attribute(fg:CharData.defaultAttr.fg,bg:state.attribute.bg,style:CharData.defaultAttr.style),
                            supported:true,erase:true))
                    }
                    operations.append(Operation(deletion:false,row:state.y,column:state.x,count:columns-state.x))
                    let updated = touched[state.y].adding(state.x,columns)
                    if updated != touched[state.y] { touched[state.y] = updated }
                case 0x4d:
                    guard values.count <= 1 else { break scan }
                    state.x = min(columns-1,max(0,state.x));state.y = min(rows-1,max(0,state.y))
                    if state.y >= state.top,state.y <= state.bottom {
                        let count = min(max(1,values.first ?? 1),state.bottom-state.y+1)
                        for row in state.y...state.bottom {
                            firstDeletion[row] = min(firstDeletion[row],operations.count)
                            firstWrapChange[row] = min(firstWrapChange[row],operations.count)
                            let updated = Mask(columns:columns)
                            if updated != touched[row] { touched[row] = updated }
                        }
                        operations.append(Operation(deletion:true,row:state.y,column:state.bottom,count:count))
                    }
                case 0x72:
                    let top = max(0,(values.first ?? 1)-1)
                    let last = values.count > 1 ? values[1] : 0
                    let bottom = last == 0 ? rows-1 : min(last,rows)-1
                    if top < bottom { state.top = top;state.bottom = bottom }
                    state.x = 0;state.y = 0
                default: break scan
                }
                p = q+1
            }
        }
        guard boundaries.count > 1 else { return nil }
        var live = Array(repeating:Mask(columns:columns),count:rows)
        var identity = Array(0..<rows)
        var wrapDependency = Array(0..<rows)
        var boundaryIndex = boundaries.count-1
        for index in stride(from:operations.count,through:0,by:-1) {
            while boundaryIndex >= 0,boundaries[boundaryIndex].operation == index {
                let boundary = boundaries[boundaryIndex]
                if boundary.position > start,
                   identity.allSatisfy({ $0 < 0 || firstDeletion[$0] >= index }),
                   wrapDependency.allSatisfy({ $0 < 0 || firstWrapChange[$0] >= index }) {
                    let needed = live.indices.map { live[$0].overlaps(boundary.touched[$0]) }
                    let preserved = writes.filter { $0.operation < index && needed[$0.row] }
                    if live.indices.allSatisfy({ !needed[$0] || firstDeletion[$0] >= index }),
                       preserved.allSatisfy({ $0.supported }) {
                        return ScreenUpdatePlan(end:boundary.position,state:boundary.state,preserved:preserved)
                    }
                }
                boundaryIndex -= 1
            }
            guard index > 0 else { break }
            let operation = operations[index-1]
            if operation.wrap {
                for row in wrapDependency.indices where wrapDependency[row] == operation.row { wrapDependency[row] = -1 }
            } else if operation.deletion {
                let start = operation.row,bottom = operation.column,n = operation.count
                if bottom >= start+n {
                    for row in stride(from:bottom,through:start+n,by:-1) { live[row] = live[row-n] }
                }
                for row in start..<start+n { live[row] = Mask(columns:0) }
                for row in identity.indices {
                    let previous = identity[row]
                    if previous >= start,previous <= bottom {
                        identity[row] = previous > bottom-n ? -1 : previous+n
                    }
                    let wrap = wrapDependency[row]
                    if wrap >= start,wrap <= bottom { wrapDependency[row] = wrap > bottom-n ? -1 : wrap+n }
                }
            } else {
                live[operation.row].erase(operation.column,operation.column+operation.count)
            }
        }
        return nil
    }
}

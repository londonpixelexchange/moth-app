//
//  CircularList.swift
//  SwiftTerm
//
//  Created by Miguel de Icaza on 3/25/19.
//  Copyright © 2019 Miguel de Icaza. All rights reserved.
//

import Foundation

enum ArgumentError : Error {
    case invalidArgument(String)
}

class CircularList<T> {
    private var array: [T?]
    private var startIndex: Int
    var count: Int {
        get {
            return _count
        }
        set {
            precondition(newValue <= maxLength)

            if newValue > array.count {
                let start = array.count
                for _ in start..<newValue {
                    array.append (nil)
                }
            }
            _count = newValue
        }
    }
    
    private var _count: Int
    var maxLength: Int {
        didSet {
            if maxLength != oldValue {
                let empty : T? = nil
                var newArray = Array(repeating: empty, count:Int(maxLength))
                let top = min (maxLength, array.count)
                for i in 0..<top {
                    newArray [i] = array [getCyclicIndex(i)]
                }
                startIndex = 0
                array = newArray
                return
            }
        }
    }

    ///
    /// This method is called to fill a slot that might be empty on demand, gets a -1 for a row that
    /// does not exist, or the index requested otherwise
    //
    var makeEmpty: ((_ idx: Int) -> T)? = nil
    
    public init (maxLength: Int)
    {
        array = Array.init(repeating: nil, count: Int(maxLength))
        self.maxLength = maxLength
        self._count = 0
        self.startIndex = 0
    }
    
    private func getCyclicIndex(_ index: Int) -> Int {
        return Int(startIndex + index) % (array.count)
    }
    
    func debugGetCyclicIndex(_ index: Int) -> Int {
        getCyclicIndex(index)
    }
    
    subscript (index: Int) -> T {
        get {
            let idx = getCyclicIndex(index)
            if let p = array [idx] {
                return p
            } else {
                // print ("Making empty for \(index) on type \(String (describing: self))")
                let new = makeEmpty! (idx)
                array [idx] = new
                return new
            }
        }
        set (newValue){
            array [getCyclicIndex(index)] = newValue
      }
    }
    
    func push (_ value: T)
    {
        array [getCyclicIndex(count)] = value
        if count == array.count {
            startIndex = startIndex + 1
            if startIndex == array.count {
                startIndex = 0
            }
        } else {
            count = count + 1
        }
    }

    func recycle ()
    {
        if count != maxLength {
            print ("can only recycle when the buffer is full")
            abort ()
        }
        let index = getCyclicIndex(count)
        startIndex += 1
        startIndex = startIndex % maxLength        
        array [index] = makeEmpty! (-1)
    }
    
    @discardableResult
    func pop () -> T {
        let v = array [getCyclicIndex(count-1)]!
        count = count - 1
        return v
    }
    
    func splice (start: Int, deleteCount: Int, items: [T], change: (Int) -> Void)
    {
        if deleteCount > 0 {
            var i = start
            let limit = count-deleteCount
            while i < limit {
                array [getCyclicIndex(i)] = array [getCyclicIndex(i+deleteCount)]
                change(i)
                i += 1
            }
            count = count - deleteCount
        }
        // add items
        var i = count-1
        let ic = items.count
        while i >= start {
#if DEBUG
            // print("Moving line \(i) to \(i + ic): \(array[getCyclicIndex(i)].debugDescription)")
#endif
            array [getCyclicIndex(i + ic)] = array [getCyclicIndex(i)]
            change(i + ic)
            i -= 1
        }
        for i in 0..<ic {
            change(start + i)
            array [getCyclicIndex(start + i)] = items [i]
        }
        
        // Adjust length as needed
        if Int(count) + ic > array.count {
            let countToTrim = count + items.count - array.count
            startIndex = startIndex + countToTrim
            count = array.count
        } else {
            count = count + items.count
        }
     }
    
    func trimStart (count: Int)
    {
        let c = count > self.count ? self.count : count
        startIndex = startIndex + c
        self.count -= count
    }
    
    func shiftElements (start: Int, count: Int, offset: Int) -> Bool
    {
        func dumpState (_ msg: String) -> Bool {
            print ("Assertion at start=\(start) count=\(count) offset=\(offset): \(msg)")
            return false
        }
        
        if count < 0 {
            return dumpState ("count < 0")
        }
        if start < 0 {
            return dumpState ("start < 0")
        }
        if start >= self.count {
            return dumpState ("start >= self.count")
        }
        if start+offset <= 0 {
            return dumpState ("start+offset <= 0")
        }
//        precondition (count > 0)
//        precondition (start >= 0)
//        precondition (start < self.count)
//        precondition (start+offset > 0)
        if offset > 0 {
            for i in (0..<count).reversed() {
                self [start + i + offset] = self [start + i]
            }
            let expandListBy = start + count + offset - self.count
            if expandListBy > 0 {
                self._count += expandListBy
                while self._count > maxLength {
                    self._count -= 1
                    startIndex += 1
                    // trimmed callback invoke
                }
            }
        } else {
            for i in 0..<count {
                self [start + i + offset] = self [start + i]
            }
        }
        return true
    }
    
    var isFull: Bool {
        get {
            return count == maxLength
        }
    }
}

// Rows retain only the change log, never the ring or its frozen cells.
final class SnapshotChanges {
    var indices: [Int] = []
    var valid = true
    var discard: (() -> Void)?

    func record(_ index: Int) {
        guard discard != nil else { return }
        indices.append(index)
        // Bound stale cell storage when synchronized output stops and a
        // long stream recycles the entire history without another frame.
        if indices.count >= 512 { discard?(); invalidate() }
    }

    func invalidate() {
        valid = false
        discard = nil
        indices = []
    }
}

internal class CircularBufferLineList {
    private var array: [BufferLine?] {
        // Replacing or rearranging slots invalidates physical row indices.
        didSet { frozenRows = nil }
    }
    private final class FrozenRows {
        let changes = SnapshotChanges()
        var rows: [BufferLine?]
        init(capacity: Int) {
            rows = Array(repeating:nil, count:capacity)
            changes.discard = { [weak self] in self?.rows = [] }
        }
        deinit { changes.discard = nil }
    }
    private var frozenRows: FrozenRows?

    // Each live row reports its first mutation since the last frame. Reusing
    // the array is cheap once the previous display buffer has been released.
    // Swift copy-on-write also protects frames retained by a reader.
    private func synchronizedRows() -> [BufferLine?] {
        if let frozen = frozenRows, frozen.changes.valid {
            for index in frozen.changes.indices {
                frozen.rows[index] = array[index]?.snapshot(tracking:frozen.changes, at:index)
            }
            frozen.changes.indices.removeAll(keepingCapacity:true)
            return frozen.rows
        }
        let frozen = FrozenRows(capacity:array.count)
        for offset in 0..<_count {
            let index = getCyclicIndex(offset)
            frozen.rows[index] = array[index]?.snapshot(tracking:frozen.changes, at:index)
        }
        frozenRows = frozen
        return frozen.rows
    }
    private var startIndex: Int

    init(snapshotOf source: CircularBufferLineList, detached: Bool) {
        maxLength = source.maxLength
        startIndex = source.startIndex
        _count = source._count
        if !detached && source._count >= 256 {
            array = source.synchronizedRows()
        } else {
            array = Array(repeating:nil, count:source.maxLength)
            copySnapshot(from:source, detached:detached)
        }
    }

    func copySnapshot(from source: CircularBufferLineList, detached: Bool = false) {
        // Empty buffers can retain their backing capacity after a resize.
        // Match the actual ring before copying its physical indices.
        if maxLength != source.maxLength {
            maxLength = source.maxLength
        }
        for offset in 0..<source._count {
            let index = source.getCyclicIndex(offset)
            array[index] = source.array[index].map { detached ? BufferLine(from:$0) : $0.snapshot() }
        }
        startIndex = source.startIndex
        _count = source._count
    }
    var count: Int {
        get {
            return _count
        }
        set {
            precondition(newValue <= maxLength)

            if newValue > array.count {
                let start = array.count
                for _ in start..<newValue {
                    array.append (nil)
                }
            }
            if _count != newValue { frozenRows = nil }
            _count = newValue
        }
    }
    
    public func getArray() -> [BufferLine?] {
        array
    }
    
    public func getStartIndex() -> Int {
        startIndex
    }
    
    private var _count: Int
    var maxLength: Int {
        didSet {
            if maxLength != oldValue {
                let empty : BufferLine? = nil
                var newArray = Array(repeating: empty, count:Int(maxLength))
                let top = min (maxLength, array.count)
                for i in 0..<top {
                    newArray [i] = array [getCyclicIndex(i)]
                }
                startIndex = 0
                array = newArray
                return
            }
        }
    }

    ///
    /// This method is called to fill a slot that might be empty on demand, gets a -1 for a row that
    /// does not exist, or the index requested otherwise
    //
    var makeEmpty: ((_ idx: Int) -> BufferLine)? = nil

    /// Called when a line is about to be recycled, with true if the line had images
    var onLineRecycled: ((_ hadImages: Bool) -> Void)? {
        didSet { tracksImagesOnly = false }
    }
    private var tracksImagesOnly = false

    /// The buffer only counts images. Other observers still receive every
    /// recycle, including image-free rows in a batch.
    func trackRecycledImages(_ decrement: @escaping () -> Void) {
        onLineRecycled = { if $0 { decrement() } }
        tracksImagesOnly = true
    }

    private func notifyImageFreeRecycles(_ count: Int) {
        guard !tracksImagesOnly, onLineRecycled != nil else { return }
        for _ in 0..<count { onLineRecycled?(false) }
    }

    /// Called when a line is pushed, with true if the line has images
    var onLinePushed: ((_ hasImages: Bool) -> Void)? = nil
    
    public init (maxLength: Int)
    {
        array = Array.init(repeating: nil, count: Int(maxLength))
        self.maxLength = maxLength
        self._count = 0
        self.startIndex = 0
    }
    
    /// The private version exists to allow the Swift optimizer to avoid calls to
    /// `swift_beginAccess`
    private func getCyclicIndex(_ index: Int) -> Int {
        return Int(startIndex &+ index) % (array.count)
    }
    
    /// Public version of the same method
    func debugGetCyclicIndex(_ index: Int) -> Int {
        return getCyclicIndex(index)
    }
    
    subscript (index: Int) -> BufferLine {
        get {
            let idx = getCyclicIndex(index)
            if let p = array [idx] {
                return p
            } else {
                // print ("Making empty for \(index) on type \(String (describing: self))")
                let new = makeEmpty! (idx)
                array [idx] = new
                return new
            }
        }
        set (newValue){
            array [getCyclicIndex(index)] = newValue
      }
    }
    
    func push (_ value: BufferLine)
    {
        // An append to unused space preserves every earlier physical slot.
        let growing = count < array.count ? frozenRows : nil
        let index = getCyclicIndex(count)
        array[index] = value
        if count == array.count {
            startIndex = (startIndex + 1) % array.count
        } else {
            count += 1
            if let growing {
                growing.changes.record(index)
                frozenRows = growing
            }
        }
        onLinePushed?(value.images != nil)
    }

    func recycle (attribute: Attribute = CharData.defaultAttr, isWrapped: Bool = false)
    {
        if count != maxLength {
            print ("can only recycle when the buffer is full")
            abort ()
        }
        let line = array[getCyclicIndex(count)]
        startIndex = (startIndex + 1) % maxLength
        let hadImages = line?.images != nil
        line?.clear(with:attribute)
        if isWrapped { line?.isWrapped = true }
        if hadImages || !tracksImagesOnly { onLineRecycled?(hadImages) }
    }

    /// Steady-state full-width output with no image-bearing rows. Borrow the
    /// ring storage once rather than resolving and rotating it for each row.
    func consumeASCIIRows(_ data: ArraySlice<UInt8>,from start: Int,firstEnd: Int?,cols: Int,attribute: Attribute,blank: Attribute) -> (end: Int,rows: Int,lastColumn: Int) {
        precondition(count == maxLength)
        var position = start,consumed = 0,lastColumn = 0,head = startIndex
        let capacity = array.count
        var current = (head+capacity-1)%capacity
        data.withUnsafeBufferPointer { bytes in
            array.withUnsafeBufferPointer { cells in
                while position < data.endIndex {
                    let begin = position
                    if begin == start,let firstEnd { position = firstEnd }
                    else { position = data.startIndex + EscapeSequenceParser.printableASCIIEnd(bytes,from:position-data.startIndex) }
                    let length = position-begin
                    guard length > 0,length <= cols,position+1 < data.endIndex,
                          data[position] == 13,data[position+1] == 10,
                          let line = cells[current],(consumed > 0 || line.renderMode == .single),line.count == cols,
                          cells[head] != nil else { position = begin;break }
                    if consumed > 0 { line.writeRecycledASCII(data[begin..<position],attribute:attribute,blank:blank) }
                    else { line.writeASCII(data[begin..<position],at:0,attribute:attribute) }
                    current = head;head += 1
                    if head == capacity { head = 0 }
                    position += 2;consumed += 1;lastColumn = length-1
                }
                // A stopped or completed stream must still expose a blank
                // new bottom row before any fallback command or callback.
                if consumed > 0 { cells[current]?.clear(with:blank) }
            }
        }
        startIndex = head
        notifyImageFreeRecycles(consumed)
        return (position,consumed,lastColumn)
    }
    
    /// Decode a complete SGR-prefixed line before changing the buffer. A reset
    /// after CRLF preserves the previous background on the new blank line.
    @inline(__always)
    static func coloredRow(_ data: ArraySlice<UInt8>, bytes: UnsafeBufferPointer<UInt8>,
                           from position: Int, cols: Int, attribute: Attribute, firstCSI: FastCSI?)
        -> (text: Range<Int>, paint: Attribute, blank: Attribute, end: Int)? {
        var next = position,paint = attribute,commands = 0
        while next < data.endIndex,data[next] == 0x1b {
            let decoded = next == position && firstCSI != nil ? firstCSI : EscapeSequenceParser.decodeFastCSI(data,from:next)
            guard commands < 8,let command = decoded,let nextPaint = command.applyingColor(to:paint) else { return nil }
            paint = nextPaint
            next = command.end;commands += 1
        }
        guard commands > 0,next < data.endIndex else { return nil }
        let textStart = next
        let offset = textStart-data.startIndex
        let bounded = UnsafeBufferPointer(start:bytes.baseAddress,count:offset+min(cols,bytes.count-offset))
        let textEnd = data.startIndex+EscapeSequenceParser.printableASCIIEnd(bounded,from:offset)
        let length = textEnd-textStart
        guard length > 0,length <= cols else { return nil }
        let rowEnd: Int,nextBlank: Attribute
        if textEnd+2 < data.endIndex,data[textEnd] == 0x1b,
           let resetEnd = EscapeSequenceParser.sgrResetEnd(data,from:textEnd),
           resetEnd+1 < data.endIndex,data[resetEnd] == 13,data[resetEnd+1] == 10 {
            rowEnd = resetEnd+2;nextBlank = CharData.defaultAttr
        } else if textEnd+3 < data.endIndex,data[textEnd] == 13,data[textEnd+1] == 10,data[textEnd+2] == 0x1b,
                  let resetEnd = EscapeSequenceParser.sgrResetEnd(data,from:textEnd+2) {
            rowEnd = resetEnd
            nextBlank = Attribute(fg:CharData.defaultAttr.fg,bg:paint.bg,style:CharData.defaultAttr.style)
        } else { return nil }
        return (textStart..<textEnd, paint, nextBlank, rowEnd)
    }

    /// Complete color-prefixed rows share the ordinary full-history rotation.
    /// Look ahead through each complete reset/CRLF before mutating that row.
    func consumeColoredASCIIRows(_ data: ArraySlice<UInt8>,from start: Int,firstCSI: FastCSI,
                                cols: Int,attribute: Attribute,blank: Attribute) -> (end: Int,rows: Int,lastColumn: Int) {
        precondition(count == maxLength)
        var position = start,consumed = 0,lastColumn = 0,head = startIndex
        let capacity = array.count
        var current = (head+capacity-1)%capacity
        var pendingBlank = blank
        data.withUnsafeBufferPointer { bytes in
            array.withUnsafeBufferPointer { cells in
                while position < data.endIndex {
                    guard let row = Self.coloredRow(data, bytes:bytes, from:position, cols:cols,
                            attribute:consumed == 0 ? attribute:CharData.defaultAttr,
                            firstCSI:consumed == 0 ? firstCSI:nil) else { break }
                    guard
                          let line = cells[current],(consumed > 0 || line.renderMode == .single),line.count == cols,
                          cells[head] != nil else { break }
                    if consumed == 0 { line.writeASCII(data[row.text],at:0,attribute:row.paint) }
                    else { line.writeRecycledASCII(data[row.text],attribute:row.paint,blank:pendingBlank) }
                    pendingBlank = row.blank
                    current = head;head += 1
                    if head == capacity { head = 0 }
                    position = row.end;consumed += 1;lastColumn = row.text.count-1
                }
                if consumed > 0 { cells[current]?.clear(with:pendingBlank) }
            }
        }
        startIndex = head
        notifyImageFreeRecycles(consumed)
        return (position,consumed,lastColumn)
    }

    /// Decode fitting ordinary rows directly into the ring. Stop before any
    /// grapheme mutation, malformed byte, control, wrap or complex row which
    /// needs the established parser/scalar path.
    func consumeOrdinaryRows(_ bytes: UnsafeBufferPointer<UInt8>,cols: Int,attribute: Attribute,continuation: Attribute,blank: Attribute,cache: inout UnicodeScalarPrintCache) -> (bytes: Int,rows: Int,columns: Int,lastColumn: Int) {
        precondition(count == maxLength)
        var position = 0,consumed = 0,columns = 0,lastColumn = 0,head = startIndex
        let capacity = array.count
        var nextProbe = 1
        var current = (head+capacity-1)%capacity
        array.withUnsafeBufferPointer { cells in
            while position < bytes.count {
                guard let line = cells[current],line.renderMode == .single,line.count == cols,
                      let recycled = cells[head] else { break }
                let remaining = UnsafeBufferPointer(rebasing:bytes[position...])
                guard case .written(let written) = line.writeOrdinaryUTF8(remaining,at:0,maximumColumns:cols,
                                      attribute:attribute,continuation:continuation,cache:&cache) else { break }
                // A multibyte glyph always takes more bytes than columns.
                // Preserve both writes when the ordinary parser would split
                // an ASCII prefix from its Unicode suffix.
                let mixedPrefix = remaining[0] < 0x80 && written.bytes > written.columns
                if mixedPrefix { line.recordSkippedASCIIWrites(1) }
                position += written.bytes;columns = written.columns;lastColumn = written.lastLeadOffset
                guard position+1 < bytes.count,bytes[position] == 13,bytes[position+1] == 10 else { break }
                recycled.clear(with:blank)
                current = head;head += 1
                if head == capacity { head = 0 }
                position += 2;consumed += 1;columns = 0

                // Consecutive log rows often differ only in a timestamp or
                // counter. Compare the complete suffix, including CRLF, within
                // this borrow. A mismatch leaves the next row for the decoder.
                // Sample again periodically after a miss. Avoid comparing
                // every pair in a stream of unrelated lines.
                guard consumed >= nextProbe else { continue }
                nextProbe = consumed + 32
                let stride = written.bytes + 2
                guard bytes.count-position >= stride, written.bytes >= 16,
                      bytes[position+stride-2] == 13, bytes[position+stride-1] == 10 else { continue }
                let prefix = max(0,EscapeSequenceParser.printableASCIIEnd(remaining,from:0)-1)
                let suffix = remaining.baseAddress!.advanced(by:prefix)
                while bytes.count-position >= stride, let target = cells[current],
                      target.renderMode == .single, target.count == cols, let blankLine = cells[head],
                      line !== blankLine {
                    let row = bytes.baseAddress!.advanced(by:position)
                    let changed = UnsafeBufferPointer(start:row,count:prefix)
                    guard memcmp(row.advanced(by:prefix),suffix,stride-prefix) == 0,
                          EscapeSequenceParser.printableASCIIEnd(changed,from:0) == prefix,
                          target.reuseOrdinaryRow(line,prefix:changed,columns:written.columns,attribute:attribute)
                    else { break }
                    if mixedPrefix { target.recordSkippedASCIIWrites(1) }
                    blankLine.clear(with:blank)
                    current = head;head += 1
                    if head == capacity { head = 0 }
                    position += stride;consumed += 1
                }
            }
        }
        startIndex = head
        notifyImageFreeRecycles(consumed)
        return (position,consumed,columns,lastColumn)
    }

    @discardableResult
    func pop () -> BufferLine {
        let v = array [getCyclicIndex(count-1)]!
        count = count - 1
        return v
    }
    
    /// Transfer row ownership within a bounded deletion region in one borrow.
    /// Retired rows stay alive until all array slots are initialized again, so
    /// image destruction cannot call client code during the storage mutation.
    func hasUnaliasedOrdinaryRows(start: Int,count: Int,columns: Int) -> Bool {
        guard start >= 0,count > 0,start <= _count,count <= _count-start else { return false }
        let head = startIndex,capacity = array.count
        // A mutable borrow first makes any externally retained array snapshot
        // own its row references separately, exposing those aliases below.
        return array.withUnsafeMutableBufferPointer { cells in
            for row in start..<start+count {
                let index = (head+row)%capacity
                guard isKnownUniquelyReferenced(&cells[index]),let line = cells[index],
                      line.count == columns,line.renderMode == .single,line.images == nil else { return false }
            }
            return true
        }
    }

    func deleteLinesMovingOwnership(start: Int,bottom: Int,blanks: [BufferLine]) {
        let capacity = array.count,n = blanks.count,head = startIndex
        precondition(n > 0 && start >= 0 && bottom < _count && n <= bottom-start+1)
        withUnsafeTemporaryAllocation(of:BufferLine?.self,capacity:n) { retired in
            for offset in 0..<n {
                retired.initializeElement(at:offset,to:array[(head+start+offset)%capacity])
            }
            defer { retired.baseAddress!.deinitialize(count:n) }
            array.withUnsafeMutableBufferPointer { cells in
                let storage = cells.baseAddress!
                for offset in 0..<n {
                    storage.advanced(by:(head+start+offset)%capacity).deinitialize(count:1)
                }
                var destination = (head+start)%capacity,source = (destination+n)%capacity
                for _ in 0..<(bottom-start+1-n) {
                    storage.advanced(by:destination).initialize(to:storage.advanced(by:source).move())
                    destination += 1;if destination == capacity { destination = 0 }
                    source += 1;if source == capacity { source = 0 }
                }
                for line in blanks {
                    storage.advanced(by:destination).initialize(to:line)
                    destination += 1;if destination == capacity { destination = 0 }
                }
            }
        }
    }

    func splice (start: Int, deleteCount: Int, items: [BufferLine], change: (Int) -> Void)
    {
        if deleteCount > 0 {
            var i = start
            let limit = count-deleteCount
            while i < limit {
                array [getCyclicIndex(i)] = array [getCyclicIndex(i+deleteCount)]
                change(i)
                i += 1
            }
            count = count - deleteCount
        }
        // add items
        var i = count-1
        let ic = items.count
        while i >= start {
#if DEBUG
            // print("Moving line \(i) to \(i + ic): \(array[getCyclicIndex(i)].debugDescription)")
#endif
            array [getCyclicIndex(i + ic)] = array [getCyclicIndex(i)]
            change(i + ic)
            i -= 1
        }
        for i in 0..<ic {
            change(start + i)
            array [getCyclicIndex(start + i)] = items [i]
        }
        
        // Adjust length as needed
        if Int(count) + ic > array.count {
            let countToTrim = count + items.count - array.count
            startIndex = startIndex + countToTrim
            count = array.count
        } else {
            count = count + items.count
        }
     }
    
    func trimStart (count: Int)
    {
        let removed = min(count, self.count)
        guard removed > 0 else { return }
        // Erasing scrollback can leave the ring at its original capacity.
        // Drop the cells and attached images even when no resize follows.
        for offset in 0..<removed {
            let index = getCyclicIndex(offset)
            let hadImages = array[index]?.images != nil
            array[index] = nil
            if hadImages || !tracksImagesOnly { onLineRecycled?(hadImages) }
        }
        startIndex = getCyclicIndex(removed)
        self.count -= removed
    }
    
    func shiftElements (start: Int, count: Int, offset: Int) -> Bool
    {
        func dumpState (_ msg: String) -> Bool {
            print ("Assertion at start=\(start) count=\(count) offset=\(offset): \(msg)")
            return false
        }
        
        if count < 0 {
            return dumpState ("count < 0")
        }
        if start < 0 {
            return dumpState ("start < 0")
        }
        if start >= self.count {
            return dumpState ("start >= self.count")
        }
        if start+offset <= 0 {
            return dumpState ("start+offset <= 0")
        }
//        precondition (count > 0)
//        precondition (start >= 0)
//        precondition (start < self.count)
//        precondition (start+offset > 0)
        if offset > 0 {
            for i in (0..<count).reversed() {
                self [start + i + offset] = self [start + i]
            }
            let expandListBy = start + count + offset - self.count
            if expandListBy > 0 {
                self._count += expandListBy
                while self._count > maxLength {
                    self._count -= 1
                    startIndex += 1
                    // trimmed callback invoke
                }
            }
        } else {
            for i in 0..<count {
                self [start + i + offset] = self [start + i]
            }
        }
        return true
    }
    
    var isFull: Bool {
        get {
            return count == maxLength
        }
    }
}


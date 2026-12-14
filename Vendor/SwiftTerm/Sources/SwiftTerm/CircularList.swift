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

internal class CircularBufferLineList {
    private var array: [BufferLine?]
    private var startIndex: Int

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
    var onLineRecycled: ((_ hadImages: Bool) -> Void)? = nil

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
        array [getCyclicIndex(count)] = value
        if count == array.count {
            startIndex = startIndex + 1
            if startIndex == array.count {
                startIndex = 0
            }
        } else {
            count = count + 1
        }
        onLinePushed?(value.images != nil)
    }

    func recycle (attribute: Attribute = CharData.defaultAttr, isWrapped: Bool = false)
    {
        if count != maxLength {
            print ("can only recycle when the buffer is full")
            abort ()
        }
        let index = getCyclicIndex(count)
        startIndex += 1
        startIndex = startIndex % maxLength
        let hadImages = array[index]?.images != nil
        array[index]?.clear(with: attribute)
        array[index]?.isWrapped = isWrapped
        onLineRecycled?(hadImages)
        //array [index] = makeEmpty! (-1)
    }

    /// Steady-state full-width output with no image-bearing rows. Borrow the
    /// ring storage once rather than resolving and rotating it for each row.
    func consumeASCIIRows(_ data: ArraySlice<UInt8>,from start: Int,firstEnd: Int?,cols: Int,attribute: Attribute,blank: Attribute) -> (end: Int,rows: Int,lastColumn: Int) {
        precondition(count == maxLength)
        var position = start,consumed = 0,lastColumn = 0,head = startIndex
        let capacity = array.count
        var current = (head+capacity-1)%capacity
        var pendingClear: BufferLine?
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
                          let recycled = cells[head] else { position = begin;break }
                    if consumed > 0 { line.writeRecycledASCII(data[begin..<position],attribute:attribute,blank:blank) }
                    else { line.writeASCII(data[begin..<position],at:0,attribute:attribute) }
                    pendingClear = recycled
                    current = head;head += 1
                    if head == capacity { head = 0 }
                    position += 2;consumed += 1;lastColumn = length-1
                }
                // A stopped or completed stream must still expose a blank
                // new bottom row before any fallback command or callback.
                pendingClear?.clear(with:blank)
            }
        }
        startIndex = head
        for _ in 0..<consumed { onLineRecycled?(false) }
        return (position,consumed,lastColumn)
    }
    
    /// Complete color-prefixed rows share the ordinary full-history rotation.
    /// Look ahead through each complete reset/CRLF before mutating that row.
    func consumeColoredASCIIRows(_ data: ArraySlice<UInt8>,from start: Int,firstCSI: FastCSI,
                                cols: Int,attribute: Attribute,blank: Attribute) -> (end: Int,rows: Int,lastColumn: Int) {
        precondition(count == maxLength)
        var position = start,consumed = 0,lastColumn = 0,head = startIndex
        let capacity = array.count
        var current = (head+capacity-1)%capacity,pendingClear: BufferLine?
        var pendingBlank = blank
        data.withUnsafeBufferPointer { bytes in
            array.withUnsafeBufferPointer { cells in
                while position < data.endIndex {
                    var next = position,paint = consumed == 0 ? attribute:CharData.defaultAttr,commands = 0
                    while next < data.endIndex,data[next] == 0x1b {
                        let decoded = next == start ? firstCSI:EscapeSequenceParser.decodeFastCSI(data,from:next)
                        guard commands < 8,let command = decoded,let nextPaint = command.applyingColor(to:paint) else { break }
                        paint = nextPaint
                        next = command.end;commands += 1
                    }
                    guard commands > 0,next < data.endIndex else { break }
                    let textStart = next
                    let offset = textStart-data.startIndex
                    let bounded = UnsafeBufferPointer(start:bytes.baseAddress,count:offset+min(cols,bytes.count-offset))
                    let textEnd = data.startIndex+EscapeSequenceParser.printableASCIIEnd(bounded,from:offset)
                    let length = textEnd-textStart
                    guard length > 0,length <= cols else { break }
                    let rowEnd: Int,nextBlank: Attribute
                    if textEnd+2 < data.endIndex,data[textEnd] == 0x1b,
                       let reset = EscapeSequenceParser.decodeFastCSI(data,from:textEnd),reset.kind == 0,
                       reset.end+1 < data.endIndex,data[reset.end] == 13,data[reset.end+1] == 10 {
                        rowEnd = reset.end+2;nextBlank = CharData.defaultAttr
                    } else if textEnd+3 < data.endIndex,data[textEnd] == 13,data[textEnd+1] == 10,data[textEnd+2] == 0x1b,
                              let reset = EscapeSequenceParser.decodeFastCSI(data,from:textEnd+2),reset.kind == 0 {
                        rowEnd = reset.end
                        nextBlank = Attribute(fg:CharData.defaultAttr.fg,bg:paint.bg,style:CharData.defaultAttr.style)
                    } else { break }
                    guard
                          let line = cells[current],(consumed > 0 || line.renderMode == .single),line.count == cols,
                          let recycled = cells[head] else { break }
                    if consumed == 0 { line.writeASCII(data[textStart..<textEnd],at:0,attribute:paint) }
                    else { line.writeRecycledASCII(data[textStart..<textEnd],attribute:paint,blank:pendingBlank) }
                    pendingClear = recycled;pendingBlank = nextBlank
                    current = head;head += 1
                    if head == capacity { head = 0 }
                    position = rowEnd;consumed += 1;lastColumn = length-1
                }
                pendingClear?.clear(with:pendingBlank)
            }
        }
        startIndex = head
        for _ in 0..<consumed { onLineRecycled?(false) }
        return (position,consumed,lastColumn)
    }

    /// Decode fitting ordinary rows directly into the ring. Stop before any
    /// grapheme mutation, malformed byte, control, wrap or complex row which
    /// needs the established parser/scalar path.
    func consumeOrdinaryRows(_ bytes: UnsafeBufferPointer<UInt8>,cols: Int,attribute: Attribute,continuation: Attribute,blank: Attribute,cache: inout UnicodeScalarPrintCache) -> (bytes: Int,rows: Int,columns: Int,lastColumn: Int) {
        precondition(count == maxLength)
        var position = 0,consumed = 0,columns = 0,lastColumn = 0,head = startIndex
        let capacity = array.count
        var current = (head+capacity-1)%capacity
        array.withUnsafeBufferPointer { cells in
            while position < bytes.count {
                guard let line = cells[current],line.renderMode == .single,line.count == cols,
                      let recycled = cells[head] else { break }
                let remaining = UnsafeBufferPointer(rebasing:bytes[position...])
                guard case .written(let written) = line.writeOrdinaryUTF8(remaining,at:0,maximumColumns:cols,
                                      attribute:attribute,continuation:continuation,cache:&cache) else { break }
                position += written.bytes;columns = written.columns;lastColumn = written.lastLeadOffset
                guard position+1 < bytes.count,bytes[position] == 13,bytes[position+1] == 10 else { break }
                recycled.clear(with:blank)
                current = head;head += 1
                if head == capacity { head = 0 }
                position += 2;consumed += 1;columns = 0
            }
        }
        startIndex = head
        for _ in 0..<consumed { onLineRecycled?(false) }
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


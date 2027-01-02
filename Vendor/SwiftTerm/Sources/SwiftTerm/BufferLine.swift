//
//  BufferLine.swift
//  SwiftTerm
//
//  Created by Miguel de Icaza on 3/26/19.
//  Copyright © 2019 Miguel de Icaza. All rights reserved.
//

import Foundation

/// Decoded, non-combining input for a single fitting row mutation.
struct OrdinaryScalar {
    var code: Int32
    var width: Int8
}

/// BufferLines represents a single line of text displayed on the terminal

public final class BufferLine: CustomDebugStringConvertible {
    public enum RenderLineMode {
        /// Render each character using a single cell
        case single
        /// Render character using two cells
        case doubleWidth
        /// Render the top of a character using two cells
        case doubledTop
        /// Renders the bottom of a character, using two cells
        case doubledDown
    }
    var isWrapped: Bool {
        didSet { if oldValue != isWrapped { invalidateSnapshot() } }
    }
    private var snapshotChanges: SnapshotChanges?
    private var snapshotIndex = 0

    private func invalidateSnapshot() {
        guard cachedSnapshot != nil else { return }
        if let changes = snapshotChanges {
            changes.record(snapshotIndex)
            snapshotChanges = nil
        }
        cachedSnapshot = nil
    }

    func snapshot(tracking changes: SnapshotChanges, at index: Int) -> BufferLine {
        // Aliased rows can belong to multiple slots or rings. Fall back to
        // rebuilding any cache that would lose its mutation notifications.
        snapshotChanges?.invalidate()
        snapshotChanges = changes
        snapshotIndex = index
        return snapshot()
    }
    private var cachedSnapshot: BufferLine?
    /// Main-thread render capture assigns this once on first use. It belongs
    /// to this row object: cell copies, snapshots and resets must not copy it.
    /// Headless/unrendered rows keep zero and never touch a global allocator.
    var renderIdentity: UInt64 = 0
    func invalidateGlyphRendering() { renderRevision &+= 1 }
    public private(set) var renderRevision: UInt64 = 0 {
        didSet { invalidateSnapshot() }
    }
    public internal(set) var renderMode: RenderLineMode = .single { didSet { renderRevision &+= 1 } }
    /// Ordinary output has one attribute for the written prefix and another
    /// for untouched/erased tail cells. Glyphs retain only per-cell information.
    /// Complex edits materialize the traditional dense representation.
    private struct CompactCell {
        // One word keeps the existing eight-byte footprint while allowing
        // ordinary ASCII to be stored with a single machine-word write.
        private var bits: UInt64
        var code: Int32 { Int32(bitPattern:UInt32(truncatingIfNeeded:bits)) }
        var width: Int8 {
            get { Int8(bitPattern:UInt8(truncatingIfNeeded:bits >> 32)) }
            set { bits = (bits & ~(UInt64(255) << 32)) | (UInt64(UInt8(bitPattern:newValue)) << 32) }
        }
        var unused: UInt8 { UInt8(truncatingIfNeeded:bits >> 40) }
        var payload: TinyAtom {
            var atom = TinyAtom.empty
            atom.code = UInt16(truncatingIfNeeded:bits >> 48)
            return atom
        }
        init(_ cell: CharData) {
            self.init(code:cell.code,width:cell.width,payload:cell.payload,unused:cell.unused)
        }
        init(ascii byte: UInt8) { bits = UInt64(byte) | (UInt64(1) << 32) }
        init(code: Int32,width: Int8,payload: TinyAtom = .empty,unused: UInt8 = 0) {
            bits = UInt64(UInt32(bitPattern:code)) | (UInt64(UInt8(bitPattern:width)) << 32)
                | (UInt64(unused) << 40) | (UInt64(payload.code) << 48)
        }
        // Negative public widths use dense storage. This private tag denotes
        // a zero-width continuation whose attribute differs from its glyph.
        var isSeparateContinuation: Bool { width == Int8.min }
        var logicalWidth: Int8 { isSeparateContinuation ? 0 : width }
        func expanded(attribute: Attribute) -> CharData {
            var cell = CharData(attribute:attribute,code:code,size:logicalWidth)
            cell.payload = payload;cell.unused = unused
            return cell
        }
    }
    // Ordinary ASCII needs only its byte values: width, payload and spare
    // fields are implicit. Rich edits convert back to the full compact cells.
    private var asciiCells: [UInt8] = []
    private var usesASCIIStorage = false
    private var compactCells: [CompactCell] = []
    private var denseCells: [CharData]?
    private var prefixLength = 0
    private var prefixAttribute: Attribute
    private var tailAttribute: Attribute
    private var continuationAttribute: Attribute?
    private var data: [CharData] {
        get { materialize(); return denseCells! }
        set { denseCells = newValue; compactCells = [];asciiCells = [];usesASCIIStorage = false }
        _modify { materialize(); yield &denseCells! }
    }

    private static func isBlank(_ cell: CharData) -> Bool {
        cell.code == 0 && cell.width == 1 && !cell.hasPayload && cell.unused == 0
    }
    private func expandedData() -> [CharData] {
        if let denseCells, denseCells.count == dataSize { return denseCells }
        var result = Array(repeating:CharData(attribute:tailAttribute),count:dataSize)
        if let denseCells {
            result.replaceSubrange(0..<denseCells.count,with:denseCells)
            return result
        }
        if usesASCIIStorage {
            for column in 0..<prefixLength { result[column] = CharData(attribute:prefixAttribute,code:Int32(asciiCells[column]),size:1) }
            return result
        }
        for column in 0..<prefixLength {
            let glyph = compactCells[column]
            result[column] = glyph.expanded(attribute:glyph.isSeparateContinuation ? continuationAttribute! : prefixAttribute)
        }
        return result
    }
    /// Rich rows often have a long uniform blank suffix. Once a row leaves
    /// the viewport, release that storage until the next edit. Keep attribute
    /// changes, wide continuations, payloads and explicit spaces intact.
    func compactForHistory() {
        guard let cells = denseCells, cells.count == dataSize, dataSize >= 64,
              let last = cells.last, Self.isBlank(last) else { return }
        var end = cells.count - 1
        while end > 0, Self.isBlank(cells[end-1]), cells[end-1].attribute == last.attribute {
            end -= 1
        }
        guard end <= dataSize / 2 else { return }
        denseCells = Array(cells.prefix(end))
        tailAttribute = last.attribute
    }

    private func materialize() {
        if denseCells?.count != dataSize {
            denseCells = expandedData()
            compactCells = [];asciiCells = [];usesASCIIStorage = false
        }
    }
    @inline(__always)
    private func ensureCompactCells(through end: Int) {
        let needed = max(end,prefixLength)
        guard compactCells.count < needed else { return }
        // A blank tail has no stored cells. Grow in steps for interactive
        // edits, preserving earlier cells and any outstanding snapshots.
        let size = min(dataSize,max(32,needed,compactCells.count * 2))
        let blank = CompactCell(CharData(attribute:tailAttribute))
        if compactCells.isEmpty {
            compactCells = Array(repeating:blank,count:size)
        } else {
            compactCells.append(contentsOf:repeatElement(blank,count:size-compactCells.count))
        }
        if usesASCIIStorage {
            for index in 0..<prefixLength { compactCells[index] = CompactCell(ascii:asciiCells[index]) }
            asciiCells = [];usesASCIIStorage = false
        }
    }
    @inline(__always)
    private func ensureASCIICells(through end: Int) {
        guard asciiCells.count < end else { return }
        let size = min(dataSize,max(32,end,asciiCells.count * 2))
        if asciiCells.isEmpty {
            asciiCells = Array(repeating:0,count:size)
            compactCells = [];usesASCIIStorage = true
        } else {
            asciiCells.append(contentsOf:repeatElement(0,count:size-asciiCells.count))
        }
    }
    @inline(__always)
    private func storeASCIIBytes(_ bytes: ArraySlice<UInt8>,at column: Int) {
        precondition(column >= 0 && column <= asciiCells.count && bytes.count <= asciiCells.count-column)
        guard !bytes.isEmpty else { return }
        asciiCells.withUnsafeMutableBufferPointer { output in
            bytes.withUnsafeBufferPointer { input in
                UnsafeMutableRawPointer(output.baseAddress!.advanced(by:column)).copyMemory(from:input.baseAddress!,byteCount:input.count)
            }
        }
    }
    private func cell(at index: Int) -> CharData {
        if let denseCells { return index < denseCells.count ? denseCells[index] : CharData(attribute:tailAttribute) }
        precondition(index >= 0 && index < dataSize)
        if index >= prefixLength { return CharData(attribute:tailAttribute) }
        if usesASCIIStorage { return CharData(attribute:prefixAttribute,code:Int32(asciiCells[index]),size:1) }
        let glyph = compactCells[index]
        return glyph.expanded(attribute:glyph.isSeparateContinuation ? continuationAttribute! : prefixAttribute)
    }
    /// An owned immutable read view avoids repeated class-property access
    /// checks while capturing a row. Shared arrays retain their normal COW
    /// protection if a native styling callback changes the source row.
    struct CellReader {
        private let dense: [CharData]?
        private let ascii: [UInt8]
        private let compact: [CompactCell]
        private let usesASCII: Bool
        private let count: Int,prefixLength: Int
        private let prefixAttribute: Attribute,tailAttribute: Attribute,continuationAttribute: Attribute?
        fileprivate init(_ line: BufferLine) {
            dense = line.denseCells;ascii = line.asciiCells;compact = line.compactCells
            usesASCII = line.usesASCIIStorage;count = line.dataSize;prefixLength = line.prefixLength
            prefixAttribute = line.prefixAttribute;tailAttribute = line.tailAttribute;continuationAttribute = line.continuationAttribute
        }
        var columnCount: Int { count }
        /// Prefix bytes and the implicit blank tail have uniform attributes,
        /// one-column widths and no payloads. Rich/dense prefixes stay scalar.
        func byteSpanEnd(from column: Int,limit: Int) -> Int? {
            guard dense == nil,column >= 0,column < limit,limit <= count else { return nil }
            if column >= prefixLength { return limit }
            return usesASCII ? min(prefixLength,limit):nil
        }
        func byte(at column: Int) -> UInt8 { column < prefixLength ? ascii[column]:0 }
        subscript(index: Int) -> CharData {
            precondition(index >= 0 && index < count)
            if let dense { return index < dense.count ? dense[index] : CharData(attribute:tailAttribute) }
            if index >= prefixLength { return CharData(attribute:tailAttribute) }
            if usesASCII { return CharData(attribute:prefixAttribute,code:Int32(ascii[index]),size:1) }
            let glyph = compact[index]
            return glyph.expanded(attribute:glyph.isSeparateContinuation ? continuationAttribute! : prefixAttribute)
        }
    }
    func cellReader() -> CellReader { CellReader(self) }

    /// Most rows have no blinking style in any of their compact attributes.
    /// A positive attribute alone is insufficient because it may belong to
    /// an erased continuation, a clipped prefix or an unused blank tail.
    func hasBlink(inFirst columns: Int) -> Bool {
        let end = min(columns, dataSize)
        guard end > 0 else { return false }
        if denseCells == nil, !prefixAttribute.style.contains(.blink),
           !tailAttribute.style.contains(.blink), continuationAttribute?.style.contains(.blink) != true {
            return false
        }
        let reader = cellReader()
        return (0..<end).contains { reader[$0].attribute.style.contains(.blink) }
    }

    private func storeCompact(_ value: CharData,at index: Int) -> Bool {
        guard denseCells == nil,value.width >= 0 else { return false }
        if index >= prefixLength,Self.isBlank(value),value.attribute == tailAttribute { return true }
        guard index <= prefixLength else { return false }
        if prefixLength == 0 || (index == 0 && prefixLength == 1) { prefixAttribute = value.attribute }
        // A scalar at a wrap boundary need not promote the entire row from
        // byte storage. Following ordinary ASCII runs can keep that storage.
        if value.attribute == prefixAttribute,value.width == 1,value.code >= 0,value.code < 128,
           !value.hasPayload,value.unused == 0,
           usesASCIIStorage || (index == 0 && prefixLength <= 1) {
            ensureASCIICells(through:index+1)
            asciiCells[index] = UInt8(value.code)
            if index == 0 && prefixLength <= 1 { continuationAttribute = nil }
            prefixLength = max(prefixLength,index+1)
            return true
        }
        var glyph = CompactCell(value)
        if value.attribute != prefixAttribute {
            guard value.code == 0,value.width == 0,!value.hasPayload,value.unused == 0,
                  continuationAttribute == nil || continuationAttribute == value.attribute else { return false }
            continuationAttribute = value.attribute
            glyph.width = Int8.min
        }
        ensureCompactCells(through:index+1)
        compactCells[index] = glyph
        prefixLength = max(prefixLength,index+1)
        return true
    }
    private func resetStorage(to cell: CharData) {
        denseCells = nil; continuationAttribute = nil
        prefixAttribute = cell.attribute; tailAttribute = cell.attribute
        if cell.width < 0 {
            prefixLength = 0; compactCells = [];asciiCells = [];usesASCIIStorage = false
            denseCells = Array(repeating:cell,count:dataSize)
        } else if Self.isBlank(cell) { prefixLength = 0 }
        else {
            prefixLength = dataSize;asciiCells = [];usesASCIIStorage = false
            compactCells = Array(repeating:CompactCell(cell),count:dataSize)
        }
    }
    private var dataSize: Int
    
    var sizedRuns: [SizedText]? { didSet { renderRevision &+= 1 } }
    var images: [TerminalImage]? { didSet { renderRevision &+= 1 } }
    
    public init (cols: Int, fillData: CharData? = nil, isWrapped: Bool = false)
    {
        let fillCharacter = fillData ?? CharData.Null
        prefixAttribute = fillCharacter.attribute; tailAttribute = fillCharacter.attribute
        dataSize = cols
        self.isWrapped = isWrapped
        if fillCharacter.width < 0 { denseCells = Array(repeating:fillCharacter,count:cols) }
        else if !Self.isBlank(fillCharacter) {
            prefixLength = cols
            compactCells = Array(repeating:CompactCell(fillCharacter),count:cols)
        }
    }
    
    public init (from other: BufferLine)
    {
        isWrapped = other.isWrapped
        renderMode = other.renderMode
        sizedRuns = other.sizedRuns
        images = other.images
        asciiCells = other.asciiCells;usesASCIIStorage = other.usesASCIIStorage
        compactCells = other.compactCells; denseCells = other.denseCells
        prefixLength = other.prefixLength
        prefixAttribute = other.prefixAttribute; tailAttribute = other.tailAttribute
        continuationAttribute = other.continuationAttribute
        dataSize = other.dataSize
    }
    
    /// Frozen synchronized-output rows share cell storage until the live row
    /// changes. Keep one copy per unchanged row across successive sync frames.
    func snapshot() -> BufferLine {
        if let cachedSnapshot,cachedSnapshot.isWrapped == isWrapped { return cachedSnapshot }
        let copy = BufferLine(from:self)
        cachedSnapshot = copy
        return copy
    }

    /// Returns the number of CharData cells in this row
    public var count: Int {
        get {
            return dataSize
        }
    }
    
    public func getData() -> [CharData] {
        expandedData()
    }

    /// Payload collection reads stored identifiers without expanding compact
    /// history rows into temporary CharData arrays.
    func collectPayloadCodes(into used: inout Set<UInt16>) {
        if let denseCells {
            for cell in denseCells where cell.payload.code != 0 { used.insert(cell.payload.code) }
        } else if !usesASCIIStorage {
            for index in 0..<prefixLength {
                let code = compactCells[index].payload.code
                if code != 0 { used.insert(code) }
            }
        }
    }

    /// Accesses the CharIndex at the specified position
    public subscript (index : Int /*, callingMethod: String = #function */) -> CharData {
        get {
            // The x value in a buffer can point beyond the column, due to the way that we allow
            // buffer.x to grow (this is to support some wrapmodes and write on the edge)
            let dataSize = self.dataSize
            if index >= dataSize {
                /* print ("Warning: the method \(callingMethod) has not been audited to clamp buffer.x to cols-1; fixing") */
                return cell(at:dataSize-1)
            }
            return cell(at:index)
        }
        set(value) {
            renderRevision &+= 1
            if index >= dataSize {
                // All bugs I was aware of have been handled, but keep this message here to
                // help future refactorings.
                print("BufferLine: You passed an index out of range, adjusting to prevent crash, but you should debug")
                if !storeCompact(value,at:dataSize-1) { data[dataSize-1] = value }
            } else {
                if !storeCompact(value,at:index) { data[index] = value }
            }
        }
    }
    
    /// The row has just been logically recycled inside a coalesced stream.
    /// Replace its old contents directly instead of separately clearing and
    /// writing the same metadata. Preserve both mutation revisions.
    @inline(__always)
    func writeRecycledASCII(_ bytes: ArraySlice<UInt8>,attribute: Attribute,blank: Attribute) {
        precondition(!bytes.isEmpty && bytes.count <= dataSize)
        replaceASCIIContents(bytes,attribute:attribute,blank:blank)
        if sizedRuns != nil { sizedRuns = nil }
        if images != nil { images = nil }
        if renderMode != .single { renderMode = .single }
        isWrapped = false
    }

    /// Coalesced complete-row replacements keep the exact revision count even
    /// when intermediate contents cannot be observed by a frontend callback.
    func recordSkippedRowReplacements(_ count: UInt64) {
        renderRevision &+= count &* 2
    }

    func recordSkippedASCIIWrites(_ count: UInt64) {
        renderRevision &+= count
    }

    private func storeCompactASCII(_ bytes: ArraySlice<UInt8>,at column: Int) {
        compactCells.withUnsafeMutableBufferPointer { cells in
            precondition(column >= 0 && column <= cells.count && bytes.count <= cells.count-column)
            guard !bytes.isEmpty else { return }
            bytes.withUnsafeBufferPointer { source in
                let input = source.baseAddress!,output = cells.baseAddress!.advanced(by:column)
                for index in 0..<source.count { output[index] = CompactCell(ascii:input[index]) }
            }
        }
    }

    /// A write from column zero followed by EL0 replaces every cell. Keep
    /// wrapping, images and line mode, while preserving both mutation revisions.
    @inline(__always)
    func replaceWithFittingASCII(_ bytes: ArraySlice<UInt8>,attribute: Attribute,blank: Attribute) {
        precondition(!bytes.isEmpty && bytes.count < dataSize)
        replaceASCIIContents(bytes,attribute:attribute,blank:blank)
    }

    @inline(__always)
    private func replaceASCIIContents(_ bytes: ArraySlice<UInt8>,attribute: Attribute,blank: Attribute) {
        if sizedRuns != nil { sizedRuns = nil }
        renderRevision &+= 2
        prefixAttribute = attribute;tailAttribute = blank;prefixLength = bytes.count
        // Scrolling usually replaces an ASCII row with one of the same size.
        // Mutate its array in place, preserving copy-on-write for snapshots.
        if !usesASCIIStorage {
            denseCells = nil
            continuationAttribute = nil
        }
        ensureASCIICells(through:bytes.count)
        storeASCIIBytes(bytes,at:0)
    }

    /// The caller has already bounded a printable ASCII run to this line.
    @inline(__always)
    func writeASCII(_ bytes: ArraySlice<UInt8>,at column: Int,attribute: Attribute) {
        renderRevision &+= 1
        let end = column + bytes.count
        if denseCells == nil,(column <= prefixLength || (attribute == tailAttribute && (prefixLength == 0 || attribute == prefixAttribute))),
           prefixLength == 0 || attribute == prefixAttribute || (column == 0 && end >= prefixLength) {
            if prefixLength == 0 || attribute != prefixAttribute { prefixAttribute = attribute }
            if usesASCIIStorage || (column == 0 && end >= prefixLength) {
                ensureASCIICells(through:end)
                if column > prefixLength {
                    // Erased tails can retain old backing bytes. A cursor jump
                    // exposes blank cells, never the discarded old contents.
                    asciiCells.withUnsafeMutableBufferPointer { cells in
                        for index in prefixLength..<column { cells[index] = 0 }
                    }
                }
                storeASCIIBytes(bytes,at:column)
            } else {
                ensureCompactCells(through:end)
                if column > prefixLength {
                    compactCells.withUnsafeMutableBufferPointer { cells in
                        for index in prefixLength..<column { cells[index] = CompactCell(ascii:0) }
                    }
                }
                storeCompactASCII(bytes,at:column)
            }
            if column == 0 && end >= prefixLength { continuationAttribute = nil }
            prefixLength = max(prefixLength,end)
        } else {
            data.withUnsafeMutableBufferPointer { cells in
                var offset = column
                for byte in bytes {
                    cells[offset] = CharData(attribute:attribute,code:Int32(byte),size:1)
                    offset += 1
                }
            }
        }
    }

    /// Ordinary fitting glyphs and their continuation are one row mutation.
    /// The continuation keeps its original attribute, even when it differs.
    func writeCharacter(_ value: CharData,at column: Int,continuation: Attribute?) {
        renderRevision &+= 1
        if continuation == nil,value.width == 1,value.code >= 0,value.code < 128,
           !value.hasPayload,value.unused == 0,storeCompact(value,at:column) { return }
        let width = continuation == nil ? 1 : 2,end = column + (continuation == nil ? 1 : 2)
        precondition(column >= 0 && end <= dataSize && Int(value.width) == width)
        let replacesPrefix = column == 0 && end >= prefixLength
        let attribute = prefixLength == 0 || replacesPrefix ? value.attribute : prefixAttribute
        var separate = replacesPrefix ? nil : continuationAttribute
        var tag = false
        var compatible = denseCells == nil && column <= prefixLength && value.attribute == attribute
        if let continuation,continuation != attribute {
            if let separate, separate != continuation { compatible = false }
            else { separate = continuation;tag = true }
        }
        if compatible {
            prefixAttribute = attribute;continuationAttribute = separate
            ensureCompactCells(through:end)
            compactCells.withUnsafeMutableBufferPointer { cells in
                cells[column] = CompactCell(value)
                if width == 2 { cells[column+1] = CompactCell(code:0,width:tag ? Int8.min : 0,payload:value.payload) }
            }
            prefixLength = max(prefixLength,end)
        } else {
            data.withUnsafeMutableBufferPointer { cells in
                cells[column] = value
                if let continuation {
                    cells[column+1] = CharData(attribute:continuation,code:0,size:0)
                    cells[column+1].payload = value.payload
                }
            }
        }
    }

    /// Copy a complete, already decoded row from this output batch. Only a
    /// printable ASCII prefix may differ. The caller keeps the last ASCII base
    /// with its suffix so combining marks can never migrate to another base.
    func reuseOrdinaryRow(_ source: BufferLine, prefix: UnsafeBufferPointer<UInt8>,
                          columns: Int, attribute: Attribute) -> Bool {
        guard self !== source, prefixLength == 0, denseCells == nil,
              source.prefixLength == columns, source.compactCells.count >= columns,
              prefix.count <= columns, columns <= dataSize else { return false }
        renderRevision &+= 1
        prefixAttribute = attribute
        continuationAttribute = source.continuationAttribute
        if prefix.isEmpty {
            compactCells = source.compactCells
            asciiCells = []
            usesASCIIStorage = false
        } else {
            ensureCompactCells(through:columns)
            compactCells.withUnsafeMutableBufferPointer { target in
                source.compactCells.withUnsafeBufferPointer { original in
                    for i in prefix.indices { target[i] = CompactCell(ascii:prefix[i]) }
                    target.baseAddress!.advanced(by:prefix.count).update(
                        from:original.baseAddress!.advanced(by:prefix.count), count:columns-prefix.count)
                }
            }
        }
        prefixLength = columns
        return true
    }

    /// Decode and store an ordinary fitting UTF8 prefix in one transaction.
    /// No model/view callbacks occur while either storage or cache is borrowed.
    /// Complex storage retains the existing decoded/scalar paths unchanged.
    @inline(__always)
    func writeOrdinaryUTF8(_ bytes: UnsafeBufferPointer<UInt8>,at column: Int,
                           maximumColumns: Int,attribute: Attribute,continuation: Attribute,
                           cache: inout UnicodeScalarPrintCache, hasScrollback: Bool = true) -> OrdinaryUTF8WriteResult {
        guard denseCells == nil,column >= 0,column <= prefixLength,
              maximumColumns > 0,maximumColumns <= dataSize-column,
              prefixLength == 0 || attribute == prefixAttribute else { return .fallback }
        let separate = continuation != attribute
        if separate,let existing = continuationAttribute,existing != continuation { return .fallback }
        // Do not detach storage, change attributes or invalidate a snapshot if
        // the first candidate needs the old scalar/grapheme reader.
        guard let first = OrdinaryUTF8Decoder.scalar(bytes,at:0,cache:&cache),
              Int(first.width) <= maximumColumns else { return .stopped }
        renderRevision &+= 1
        if prefixLength == 0 { prefixAttribute = attribute }
        // Without history the same few rows are rewritten continually. Size
        // their first allocation for a typical screen line to avoid repeated
        // growth when an ASCII prefix gives way to wide or accented text.
        let reserve = hasScrollback ? Int(first.width) : min(128,maximumColumns)
        ensureCompactCells(through:column+reserve)
        var result = OrdinaryUTF8Result(),hasWide = false
        var current = first
        while true {
            var needsSpace = false
            compactCells.withUnsafeMutableBufferPointer { cells in
                let available = min(maximumColumns,cells.count-column)
                while true {
                    let offset = column+result.columns
                    if current.bytes == 1 {
                        let start = result.bytes
                        let limit = start+min(bytes.count-start,available-result.columns)
                        // The first byte is already known to be printable.
                        // Copy a short run directly, without a second scan.
                        let source = bytes.baseAddress!.advanced(by:start)
                        let target = cells.baseAddress!.advanced(by:offset)
                        var count = 0
                        let length = limit-start
                        repeat {
                            target[count] = CompactCell(ascii:source[count])
                            count += 1
                        } while count < length && source[count] &- 32 <= 94
                        result.lastLeadOffset = result.columns+count-1
                        result.bytes += count;result.columns += count
                    } else {
                        cells[offset] = CompactCell(code:current.code,width:current.width)
                        if current.width == 2 {
                            cells[offset+1] = CompactCell(code:0,width:separate ? Int8.min:0)
                            hasWide = true
                        }
                        result.lastLeadOffset = result.columns
                        result.bytes += current.bytes;result.columns += Int(current.width)
                    }
                    guard result.columns < maximumColumns else { return }
                    var next: OrdinaryUTF8Decoder.Scalar
                    while true {
                        guard let decoded = OrdinaryUTF8Decoder.scalar(bytes,at:result.bytes,cache:&cache,allowCombining:true) else { return }
                        if decoded.width != 0 { next = decoded; break }
                        // Only combine with a lead written in this transaction.
                        // A joiner must also have a known complete second half.
                        // Cold, split and width-changing sequences use the reader.
                        let lead = column+result.lastLeadOffset
                        let old = cells[lead]
                        guard var code = cache.composition(base:old.code,scalar:UInt32(decoded.code)) else { return }
                        var consumed = decoded.bytes
                        if decoded.code == 0x200d {
                            guard let tail = OrdinaryUTF8Decoder.scalar(bytes,at:result.bytes+consumed,cache:&cache),
                                  tail.bytes > 1,
                                  let joined = cache.composition(base:code,scalar:UInt32(tail.code)) else { return }
                            code = joined
                            consumed += tail.bytes
                        }
                        cells[lead] = CompactCell(code:code,width:old.width)
                        result.bytes += consumed
                    }
                    guard Int(next.width) <= maximumColumns-result.columns else { return }
                    current = next
                    if result.columns + Int(next.width) > available {
                        needsSpace = true
                        return
                    }
                }
            }
            guard needsSpace else { break }
            ensureCompactCells(through:column+result.columns+Int(current.width))
        }
        if separate && hasWide { continuationAttribute = continuation }
        prefixLength = max(prefixLength,column+result.columns)
        return .written(result)
    }

    /// Full coverage makes the old representation irrelevant. Preserve row
    /// metadata, image references and the logical writers' revision count.
    func replaceCompleteOrdinaryRun(_ scalars: UnsafeBufferPointer<OrdinaryScalar>,
                                   columns: Int,attribute: Attribute,continuation: Attribute,writes: UInt64) {
        precondition(columns == dataSize && writes > 0)
        denseCells = nil;continuationAttribute = nil;prefixLength = 0
        prefixAttribute = attribute
        writeOrdinaryRun(scalars,at:0,columns:columns,attribute:attribute,continuation:continuation)
        if writes > 1 { recordSkippedASCIIWrites(writes-1) }
    }

    /// The caller bounds the run to one row and excludes grapheme mutations.
    /// Resolve the representation and borrow its storage once for the run.
    func writeOrdinaryRun(_ scalars: UnsafeBufferPointer<OrdinaryScalar>,at column: Int,
                          columns: Int,attribute: Attribute,continuation: Attribute) {
        precondition(!scalars.isEmpty && column >= 0 && columns <= dataSize-column)
        renderRevision &+= 1
        let end = column+columns,replacesPrefix = column == 0 && end >= prefixLength
        let prefix = prefixLength == 0 || replacesPrefix ? attribute : prefixAttribute
        var separate = replacesPrefix ? nil : continuationAttribute
        let needsSeparate = continuation != attribute && scalars.contains { $0.width == 2 }
        var compatible = denseCells == nil && column <= prefixLength && attribute == prefix
        if needsSeparate {
            if let separate,separate != continuation { compatible = false }
            else { separate = continuation }
        }
        if compatible {
            prefixAttribute = prefix;continuationAttribute = separate
            ensureCompactCells(through:end)
            compactCells.withUnsafeMutableBufferPointer { cells in
                var offset = column
                for scalar in scalars {
                    cells[offset] = CompactCell(code:scalar.code,width:scalar.width)
                    offset += 1
                    if scalar.width == 2 {
                        cells[offset] = CompactCell(code:0,width:needsSeparate ? Int8.min : 0)
                        offset += 1
                    }
                }
                assert(offset == end)
            }
            prefixLength = max(prefixLength,end)
        } else {
            data.withUnsafeMutableBufferPointer { cells in
                var offset = column
                for scalar in scalars {
                    cells[offset] = CharData(attribute:attribute,code:scalar.code,size:scalar.width)
                    offset += 1
                    if scalar.width == 2 {
                        cells[offset] = CharData(attribute:continuation,code:0,size:0)
                        offset += 1
                    }
                }
                assert(offset == end)
            }
        }
    }

    /// Returns the number of character cells the element at this position occupies.
    public func getWidth (index: Int) -> Int {
        if let denseCells { return index < denseCells.count ? Int(denseCells[index].width) : 1 }
        precondition(index >= 0 && index < dataSize)
        return !usesASCIIStorage && index < prefixLength ? Int(compactCells[index].logicalWidth) : 1
    }
    
    func clear(with attribute: Attribute) {
        renderRevision &+= 1
        // A cleared line has only a blank tail. Retain the compact buffers
        // for the next write without constructing and classifying a cell.
        denseCells = nil
        continuationAttribute = nil
        prefixLength = 0
        prefixAttribute = attribute
        tailAttribute = attribute
        if sizedRuns != nil { sizedRuns = nil }
        if images != nil { images = nil }
        if renderMode != .single { renderMode = .single }
        isWrapped = false
    }
    /// Test whether contains any chars.
    public func hasContent (index: Int) -> Bool {
        let value = cell(at:index)
        return value.code != 0 || value.attribute != CharData.defaultAttr
    }
    
    /// True if the buffer line has any values stored in it, false otherwise
    public func hasAnyContent () -> Bool {
        for i in 0..<dataSize {
            if hasContent(index: i) {
                return true
            }
        }
        return false
    }
    
    /// Repeatedly inserts a CharData elements into the buffer line.
    /// - Parameters:
    ///  - pos: position where to insert the data
    ///  - n: the number of times the data is inserted
    ///  - fillData: the data that will be filled into the line
    public func insertCells (pos: Int, n: Int, rightMargin: Int, fillData: CharData)
    {
        renderRevision &+= 1
        let len = rightMargin + 1
        //let len = data.count
        let pos = pos % len
        if sizedRuns != nil { eraseSizedText(in:pos..<len) }
        if n < len - pos {
            for i in (0..<len-pos-n).reversed() {
                data [pos+n+i] = data [pos+i]
            }
            for i in 0..<n {
                data [pos+i] = fillData
            }
        } else {
            for i in pos..<len {
                data [i] = fillData
            }
        }
    }
    
    /// Removes the cells at the specified position, shifting data leftwards
    public func deleteCells (pos: Int, n: Int, rightMargin: Int, fillData: CharData)
    {
        renderRevision &+= 1
        // let len = data.count
        let len = rightMargin + 1 
        let p = pos % len
        if sizedRuns != nil { eraseSizedText(in:p..<len) }
        if n < len - p {
            for i in 0..<len-pos-n {
                data [pos+i] = self [pos+n+i]
            }
            for i in len-n..<len {
                data [i] = fillData
            }
        } else {
            for i in pos..<len {
                data [i] = fillData
            }
        }
    }
    
    /// Replaces the cells in the start to end range with the specified fill data
    public func replaceCells (start: Int, end: Int, fillData : CharData)
    {
        renderRevision &+= 1
        if sizedRuns != nil && start < end { eraseSizedText(in:start..<end) }
        let length = dataSize
        if denseCells == nil,end >= length,start >= 0,start <= length,Self.isBlank(fillData) {
            if start <= prefixLength {
                prefixLength = start;tailAttribute = fillData.attribute
                if prefixLength == 0 { continuationAttribute = nil }
                return
            }
            // Erasing an already blank tail is a no-op only if its complete
            // attribute agrees; changing a later suffix needs the dense form.
            if fillData.attribute == tailAttribute { return }
        }
        guard start < end,start < length else { return }
        precondition(start >= 0)
        let limit = min(end,length)
        // Materialize at most once for a complex erase instead of entering a
        // computed inout accessor separately for each individual cell.
        data.withUnsafeMutableBufferPointer { cells in
            for index in start..<limit { cells[index] = fillData }
        }
    }
    
    /// Resizes the buffer line, if the new size is larger, the empty region is filled with
    /// `fillData` values, if it is smaller, the data is trimmed
    public func resize (cols: Int, fillData: CharData)
    {
        renderRevision &+= 1
        let len = dataSize
        if len == cols {
            return
        }
        
        if cols < len && sizedRuns != nil { eraseSizedText(in:cols..<len) }
        if cols > len {
            var newData = Array.init(repeating: fillData, count: cols)
            if len > 0 {
                for i in 0..<len {
                    newData [i] = data [i]
                }
            }
            data = newData
            dataSize = newData.count
        } else {
            if cols > 0 {
                data = Array.init (data [0..<cols])
                dataSize = cols
            } else {
                data = [CharData]()
                dataSize = 0
            }
        }
    }
    
    /// Fills the entire bufferline with the specified ``CharData``
    public func fill (with: CharData)
    {
        renderRevision &+= 1
        if sizedRuns != nil { sizedRuns = nil }
        resetStorage(to:with)
    }
    
    /// Fills the specified region of the bufferline with the specified ``CharData``
    /// - Parameters:
    ///  - with: the ``CharData`` to fill the region with
    ///  - atCol: starting column to fill at
    ///  - len: number of columns to fill
    public func fill (with: CharData, atCol: Int, len: Int)
    {
        renderRevision &+= 1
        if sizedRuns != nil { eraseSizedText(in:atCol..<(atCol+len)) }
        for i in 0..<len {
            data [i+atCol] = with
        }
    }
    
    /// Fills the current BufferLine with the contents of another BufferLine.
    public func copyFrom (line: BufferLine)
    {
        renderRevision &+= 1
        asciiCells = line.asciiCells;usesASCIIStorage = line.usesASCIIStorage
        compactCells = line.compactCells; denseCells = line.denseCells
        prefixLength = line.prefixLength
        prefixAttribute = line.prefixAttribute; tailAttribute = line.tailAttribute
        continuationAttribute = line.continuationAttribute
        dataSize = line.dataSize
        isWrapped = line.isWrapped
        sizedRuns = line.sizedRuns
        renderMode = line.renderMode
    }
    
    /// Returns the trimmed length in terms of cells used from the BufferLine
    ///
    public func getTrimmedLength () -> Int
    {
        if let denseCells {
            for i in denseCells.indices.reversed() {
                if denseCells[i].code != 0 { return min(count, i + Int(denseCells[i].width)) }
            }
        } else if usesASCIIStorage {
            for i in (0..<prefixLength).reversed() { if asciiCells[i] != 0 { return i+1 } }
        } else {
            for i in (0..<prefixLength).reversed() {
                if compactCells[i].code != 0 { return min(count, i + Int(compactCells[i].logicalWidth)) }
            }
        }
        return 0
    }
    
    /// Copies a range of CharData elements from another bufferline into this one
    /// - Parameters:
    ///  - src: the buffer line to copy from
    ///  - srcCol: the column index in the other buffer line
    ///  - dstCol: the destination in this buffer line
    ///  - len: the number of elements to copy
    public func copyFrom (_ src: BufferLine, srcCol: Int, dstCol: Int, len requested: Int)
    {
        guard srcCol >= 0, dstCol >= 0 else { return }
        let len = min(requested, src.count - srcCol, count - dstCol)
        guard len > 0 else { return }
        renderRevision &+= 1
        data.replaceSubrange(dstCol..<(dstCol+len), with: src.data [srcCol..<(srcCol+len)])
    }
    
    /// Returns the contents of the line as a string in the specified range
    /// - Parameter trimRight: if `true`, then this will trim any empty space from the right side
    /// of the terminal, otherwise, blanks will be included
    /// - Parameter startCol: the starting column to copy the data from, defaults toe zero if not provided
    /// - Parameter endCol: the end column (not included) to consume.  If the value -1, this copies all the way to the end
    /// - Returns: a string containing the contents of the BufferLine from [startCol..<endCol]
    public func translateToString (trimRight: Bool = false, startCol: Int = 0, endCol: Int = -1, skipNullCellsFollowingWide: Bool = false, characterProvider: ((CharData) -> Character)? = nil) -> String
    {
        translateToString(trimRight:trimRight,startCol:startCol,endCol:endCol,
            skipNullCellsFollowingWide:skipNullCellsFollowingWide,maskConcealed:false,characterProvider:characterProvider)
    }

    func translateToString(trimRight:Bool,startCol:Int,endCol:Int,skipNullCellsFollowingWide:Bool,
                           maskConcealed:Bool,characterProvider:((CharData) -> Character)?) -> String {
        func character(_ cell:CharData) -> Character {
            if maskConcealed && cell.attribute.style.contains(.invisible) { return " " }
            return characterProvider?(cell) ?? cell.getCharacter()
        }
        var ec = endCol == -1 ? dataSize : endCol
        if trimRight {
            ec = max (startCol, min (ec, getTrimmedLength()))
        }
        let limit = max(ec, startCol)
        if !skipNullCellsFollowingWide {
            var result = ""
            for i in startCol..<limit {
                let character = character(self[i])
                result.append (character)
            }
            return result
        }
        var result = ""
        var idx = startCol
        while idx < limit {
            if let runs = sizedRuns, let run = runs.first(where:{ $0.columns.contains(idx) }) {
                if idx == run.columns.lowerBound && run.row == 0 {
                    result += maskConcealed && self[idx].attribute.style.contains(.invisible) ? " " : run.text
                }
                idx = run.columns.upperBound
                continue
            }
            if idx > 0 && self [idx].code == 0 && self [idx-1].width == 2 {
                idx += 1
                continue
            }
            let cell = self [idx]
            let character = character(cell)
            result.append (character)
            if cell.width == 2 {
                let nextIndex = idx + 1
                if nextIndex < limit && self [nextIndex].code == 0 {
                    idx += 2
                    continue
                }
            }
            idx += 1
        }
        return result
    }
    
    /// Attaches the specified terminal image to this buffer line.
    /// This method is internal - use Buffer.attachImage() to attach images with proper tracking.
    func attach (image: TerminalImage) {
        if var imageArray = self.images {
            imageArray.append (image)
            images = imageArray
        } else {
            images = [image]
        }
    }
    
    public var debugDescription: String {
        get {
            translateToString()
        }
    }
}

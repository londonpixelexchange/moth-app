//
//  Buffer.swift
//  SwiftTerm
//
//  Created by Miguel de Icaza on 3/26/19.
//  Copyright © 2019 Miguel de Icaza. All rights reserved.
//

import Foundation

/**
 * The buffer represents the contents shown to the user.
 *
 * The buffer object contains both the lines that are shwon the user (including the scorllback) as well
 * as attributes like the cursor (x, y) position, the defined scroll region, the tab stops, the left and right margins and the scrolling delta.
 *
 * Some of the saved state information is also tracked here.
 */
public final class Buffer {
    private var _lines: CircularBufferLineList
    var xDisp, _yDisp, xBase: Int
    private var _x, _y, _yBase: Int
    /// The line-list callbacks need only this count, not their owning Buffer.
    /// Sharing a small state value avoids a retain cycle without making every
    /// Buffer weakly referenced (which permanently changes its ARC fast path).
    private final class ImageLineState {
        var count = 0
    }
    private let imageLineState = ImageLineState()
    private var _linesWithImagesCount: Int {
        get { imageLineState.count }
        set { imageLineState.count = newValue }
    }
    
    // this keeps incrementing even as we run out of space in _lines and trim out
    // old lines.
    var linesTop: Int

    // Snapshots share row identities with the live screen. Clearing a reusable
    // alternate buffer starts a new screen even when its row numbers repeat.
    final class ScreenIdentity {}
    private(set) var screenIdentity: ScreenIdentity
    struct RowOrigin {
        let screen: ScreenIdentity
        let linesTop: Int
    }
    var rowOrigin: RowOrigin { RowOrigin(screen: screenIdentity, linesTop: linesTop) }
    
    /// This is the index into the `lines` array that corresponds to the top row of displayed
    /// content in the terminal when the scroll is zero.   So the terminal contents that the application
    /// has access to are `lines [yBase..(yBase+rows)]`
    var yBase: Int {
        get { _yBase }
        set {
            if newValue > _lines.count {
//                #if DEBUG
//                abort ()
//                #else
//                return
//                #endif
            }
            _yBase = newValue
        }
    }
    /// This property tracks the first row in the `lines` array that will be displayed as the top row
    /// when scrolling takes place, this variable is updated to move the window of visible content
    public var yDisp: Int {
        get { return _yDisp }
        set {
            if _yDisp < 0 {
                #if DEBUG
                abort()
                #else
                return
                #endif
            }
            _yDisp = newValue
        }
    }
    /**
     * This is the cursor column 0-based, due to the way that the terminal must behave, buffer.x sometimes can
     * be beyond the boundary of the buffer, so it is important that any writes to a line with [buffer.x] first
     * does so by clamping the value to cols-1.
     *
     */
    public var x: Int {
        get { return _x }
        set(newValue) {
            if newValue < 0 {
                #if DEBUG
                abort()
                #else
                return
                #endif
            }
            _x = newValue
        }
    }
    
    /**
     * This is the cursor row 0-based
     */
    public var y: Int {
        get { return _y }
        set(newValue) {
            if newValue < 0 {
                #if DEBUG
                abort()
                #else
                return
                #endif
            }
            _y = newValue
            if currentLineColumns < _cols { _x = min(_x, currentLineColumns-1) }
        }
    }
    
    private var _scrollBottom: Int
    /**
     * This sets the bottom of the scrolling region in the buffer when Origin Mode is turned on
     */
    public var scrollBottom: Int {
        get { _scrollBottom }
        set {
            if newValue < 0 {
                #if DEBUG
                abort()
                #else
                return
                #endif
            }
            _scrollBottom = newValue
        }
    }
    
    var _scrollTop: Int

    /**
     * This sets the top scrolling region in the buffer when Origin Mode is turned on
     */
    public var scrollTop: Int {
        set(newValue) {
            if newValue >= 0 {
                _scrollTop = newValue
            }
        }
        get {
            return _scrollTop
        }
    }
    var tabStops: [Bool]
    
    /**
     * This records the saved X position
     */
    public var savedX: Int
    
    /**
     * This records the saved Y position
     */
    public var savedY: Int

    /// Saved state for the origin mode
    var savedOriginMode: Bool = false
    /// Saved state for the origin mode
    var savedMarginMode: Bool = false
    /// Saved state for the wrap around mode
    var savedWraparound: Bool = false
    /// Saved state for the reverse wrap around mode
    var savedReverseWraparound: Bool = false

    /**
     * The left margin, 0-indexed, used when marginMode is turned on
     */
    public var marginLeft: Int {
        get {
            _marginLeft
        }
        set {
            _marginLeft = newValue
        }
    }
    private var _marginLeft: Int = 0

    /**
     * The right margin, 0-indexed, used when marginMode is turned on
     */
    public var marginRight: Int {
        get {
            _marginRight
        }
        set {
            _marginRight = newValue
        }
    }
    private var _marginRight: Int = 0
    
    /**
     * This represents the saved attributed
     */
    public var savedAttr = CharData.defaultAttr
    
    /**
     * This tracks the current charset
     */
    public var savedCharset: [UInt8:String]? = nil
    
    var hasScrollback : Bool
    var cols: Int {
        get { _cols }
        set { _cols = newValue }
    }
    var rows: Int {
        get { _rows }
        set { _rows = newValue }
    }
    private var _cols: Int
    private var _rows: Int
    
    var growsHistory = false

    // Extend the ring only when appending or reflowing would evict history.
    func reserveHistory(_ required: Int, screenRows: Int) {
        guard growsHistory, hasScrollback, required > lines.maxLength else { return }
        let capacity = min(Int(Int32.max), max(required, lines.maxLength * 2))
        scrollback = capacity - screenRows
        lines.maxLength = capacity
    }

    var scrollback: Int?
    
    var lines : CircularBufferLineList {
        get { return _lines }
    }

    /// Returns true if any lines in this buffer have images attached
    public var hasAnyImages: Bool {
        return _linesWithImagesCount > 0
    }

    /// Attaches an image to the line at the given index, tracking the count of lines with images
    func attachImage(_ image: TerminalImage, toLineAt index: Int) {
        let line = lines[index]
        let hadImages = line.images != nil
        line.attach(image: image)
        if !hadImages {
            _linesWithImagesCount += 1
        }
    }

    /// Clears images from the line at the given index, tracking the count of lines with images
    func clearImagesFromLine(at index: Int) {
        let line = lines[index]
        if line.images != nil {
            _linesWithImagesCount -= 1
            line.images = nil
        }
    }

    /// Recalculates the count of lines with images (used after reflow operations)
    func recalculateLinesWithImagesCount() {
        var count = 0
        for i in 0..<lines.count {
            if lines[i].images != nil {
                count += 1
            }
        }
        _linesWithImagesCount = count
    }

    func copyLinesForSnapshot(from source: Buffer, detached: Bool = false) {
        _lines.copySnapshot(from:source._lines, detached:detached)
        _linesWithImagesCount = source._linesWithImagesCount
    }

    private func setupLinesCallbacks() {
        let state = imageLineState
        _lines.trackRecycledImages { state.count -= 1 }
        _lines.onLinePushed = { hasImages in
            if hasImages {
                state.count += 1
            }
        }
    }
    
    private var curAttr: Attribute = Attribute.empty
    private var insertMode: Bool = false
    private var marginMode: Bool = false
    private var wraparound: Bool = false
    var scroll: (_ isWrapped: Bool)->() = { x in
        fatalError("This should be set after creating a buffer")
    }
    
    func setInsertMode(_ value: Bool) {
        self.insertMode = value
    }

    func setMarginMode(_ value: Bool) {
        self.marginMode = value
    }

    func setWraparound(_ value: Bool) {
        self.wraparound = value
    }

    public convenience init (cols: Int, rows: Int, tabStopWidth: Int, scrollback: Int?) {
        self.init(cols:cols, rows:rows, tabStopWidth:tabStopWidth, scrollback:scrollback, snapshotOf:nil, detached:false)
    }

    init(cols: Int, rows: Int, tabStopWidth: Int, scrollback: Int?, snapshotOf source: Buffer?, detached: Bool) {
        screenIdentity = source?.screenIdentity ?? ScreenIdentity()
        self.hasScrollback = scrollback != nil
        _yDisp = 0
        xDisp = 0
        _yBase = 0
        tabStops = [Bool]()
        savedX = 0
        savedY = 0
        xBase = 0
        _scrollTop = 0
        _scrollBottom = rows - 1
        linesTop = 0
        _x = 0
        _y = 0
        self._cols = cols
        self._rows = rows
        self.scrollback = scrollback
        
        let len = hasScrollback ? (scrollback ?? 0) + rows : rows
        if let source {
            _lines = CircularBufferLineList(snapshotOf:source._lines, detached:detached)
            imageLineState.count = source._linesWithImagesCount
        } else {
            _lines = CircularBufferLineList(maxLength:len)
        }
        _lines.makeEmpty = { [unowned self] line in getBlankLine(attribute: CharData.defaultAttr, isWrapped: false) }
        setupLinesCallbacks()
        setupTabStops (tabStopWidth: tabStopWidth)
    }
        
    public func getCorrectBufferLength (_ rows: Int) -> Int
    {
        if hasScrollback {
            let correct = rows + (scrollback ?? 0)
            return correct > Int32.max ? Int (Int32.max) : correct
        } else {
            return rows
        }
    }
    
    public func getNullCell (attribute: Attribute? = nil) -> CharData
    {
        let fgbg = attribute == nil ? Attribute.empty : attribute!.justColor ()
        return CharData(attribute: fgbg, scalar: UnicodeScalar(32)!, size: 1)
    }
    
    public func getBlankLine (attribute: Attribute, isWrapped: Bool = false) -> BufferLine
    {
        let cd = CharData (attribute: attribute)
        
        return BufferLine(cols: cols, fillData: cd, isWrapped: isWrapped)
    }
    
    func makeEmptyLine (_ line: Int) -> BufferLine
    {
        return getBlankLine(attribute: CharData.defaultAttr, isWrapped: false)
    }
    
    /**
     * Returns the CharData at the specified position, the screen coordinate is what the user
     * sees.
     */
    public func getChar (at: Position) -> CharData
    {
        let bufferRow = lines [at.row+_yDisp]
        let col = at.col
        if col >= bufferRow.count || col < 0 {
            return CharData.Null
        }
        return bufferRow [at.col]
    }

    public func getChar (atBufferRelative: Position) -> CharData
    {
        let bufferRow = lines [atBufferRelative.row]
        let col = atBufferRelative.col
        if col >= bufferRow.count || col < 0 {
            return CharData.Null
        }
        return bufferRow [atBufferRelative.col]
    }

    public func clear ()
    {
        screenIdentity = ScreenIdentity()
        yDisp = 0
        yBase = 0
        xBase = 0
        linesTop = 0
        x = 0
        y = 0

        _lines = CircularBufferLineList (maxLength: getCorrectBufferLength(rows))
        _lines.makeEmpty = { [unowned self] line in getBlankLine(attribute: CharData.defaultAttr, isWrapped: false) }
        setupLinesCallbacks()
        _linesWithImagesCount = 0
        scrollTop = 0
        scrollBottom = rows - 1

        // Figure out how to do this elegantly
        // SetupTabStops ()
    }
    
    public func softReset ()
    {
        savedAttr = CharData.defaultAttr
        savedY = 0
        savedX = 0
        savedCharset = CharSets.defaultCharset
        marginRight = cols-1
        marginLeft = 0
        savedWraparound = false
        savedOriginMode = false
        savedMarginMode = false
        savedReverseWraparound = false
    }
    
    public var isCursorInViewPort : Bool {
        get {
            let absoluteY = yBase + yDisp
            let relativeY = absoluteY + yDisp
            return relativeY >= 0 && relativeY < rows
        }
    }
    
    public func fillViewportRows (attribute : Attribute? = nil)
    {
        // TODO: limitation in original, this does not cope with partial fills, it is either zero or nothing
        if _lines.count != 0 {
            return
        }
        let attr = attribute != nil ? attribute! : CharData.defaultAttr
        for _ in 0..<rows {
            _lines.push (getBlankLine (attribute: attr))
        }
    }
    
    var reflowEnabled = true
    public var isReflowEnabled: Bool {
        return hasScrollback && reflowEnabled
    }
    
    public func resize (newCols : Int, newRows : Int)
    {
        if marginRight > newCols - 1 {
            marginRight = newCols - 1
        }
        if marginLeft >= marginRight {
            marginLeft = marginRight
        }
        if growsHistory { reserveHistory(lines.count + max(0,rows - newRows),screenRows:rows) }
        let newMaxLength = getCorrectBufferLength(newRows)
        if newMaxLength > lines.maxLength {
            lines.maxLength = newMaxLength
        }
        if lines.count > 0 {
            // Only occupied rows participate. Indexing reserved scrollback slots
            // lazily allocates blank lines, making each resize scale with the
            // configured history limit even when the terminal is nearly empty.
            // Deal with columns increasing (reducing needs to happen after reflow)
            
            if cols < newCols {
                for i in 0..<lines.count {
                    lines [i].resize (cols: newCols, fillData: CharData.Null)
                }

            }

            // Resize rows in both directions as needed
            var addToY = 0
            if rows < newRows {
                for y in rows..<newRows {
                    if lines.count < newRows + yBase {
                        if yBase > 0 && lines.count <= yBase + y + addToY + 1 {
                            // There is room above the buffer and there are no empty elements below the line,
                            // scroll up
                            yBase -= 1
                            addToY += 1
                            if yDisp > 0 {
                                // Viewport is at the top of the buffer, must increase downwards
                                yDisp -= 1
                            }
                        } else {
                            // Add a blank line if there is no buffer left at the top to scroll to, or if there
                            // are blank lines after the cursor
                            lines.push (BufferLine (cols: newCols, fillData: CharData.Null))
                        }
                    }
                }
            } else { // (this._rows >= newRows)
                for _ in (newRows..<rows).reversed () {
                    if lines.count > newRows + yBase {
                        if lines.count > yBase + self.y + 1 {
                            // The line is a blank line below the cursor, remove it
                            lines.pop ()
                        } else {
                            // The line is the cursor, scroll down
                            yBase += 1
                            yDisp += 1
                        }
                    }
                }
            }

            // Reduce max length if needed after adjustments, this is done after as it
            // would otherwise cut data from the bottom of the buffer.
            if newMaxLength < lines.maxLength {
                // Trim from the top of the buffer and adjust ybase and ydisp.
                let amountToTrim = lines.count - newMaxLength
                if amountToTrim > 0 {
                    lines.trimStart(count: amountToTrim)
                    linesTop += amountToTrim
                    yBase = max (yBase - amountToTrim, 0)
                    yDisp = max (yDisp - amountToTrim, 0)
                    savedY = max (savedY - amountToTrim, 0)
                }

                lines.maxLength = newMaxLength
            }

            // Make sure that the cursor stays on screen
            x = min (x, newCols - 1)
            y = min (y, newRows - 1)
            if addToY != 0 {
                y += addToY
            }

            savedX = min (savedX, newCols - 1)

            scrollTop = 0
        }
        scrollBottom = newRows - 1
        if tabStops.count > newCols {
            tabStops.removeSubrange (newCols..<tabStops.count-1)
        } else {
            let n = newCols - tabStops.count
            for _ in 0..<n {
                tabStops.append (false)
            }
        }
        
        if isReflowEnabled {
            reflow (newCols, newRows)
            // Trim the end of the line off if cols shrunk
            if cols > newCols {
                for i in 0..<lines.count {
                    lines [i].resize (cols: newCols, fillData: CharData.Null)
                }
            }
        }
        
        // DEBUG: Post-condition
        if lines.count > 0 {
            for i in 0..<lines.count {
                let line = lines [i]
                if line.count < newCols {
                    print ("stop here newCols=\(newCols) but the element has: \(line.count)")
                    abort ()
                }
            }
        }
        rows = newRows
        cols = newCols
    }
    
    public func changeHistorySize (_ newScrollback: Int?)
    {
        self.scrollback = newScrollback
        self.hasScrollback = newScrollback != nil
        
        let newMaxLength = getCorrectBufferLength(rows)
        let oldMaxLength = lines.maxLength
        
        if newMaxLength != oldMaxLength {
            if newMaxLength > oldMaxLength {
                // Increase buffer size - just update maxLength
                lines.maxLength = newMaxLength
            } else {
                // Decrease buffer size - need to trim and adjust
                let amountToTrim = lines.count - newMaxLength
                if amountToTrim > 0 {
                    lines.trimStart(count: amountToTrim)
                    linesTop += amountToTrim
                    yBase = max(yBase - amountToTrim, 0)
                    yDisp = max(yDisp - amountToTrim, 0)
                    // savedY is relative to the screen, which hasn't moved.
                }
                lines.maxLength = newMaxLength
            }
        }
    }
    
    func translateBufferLineToString (lineIndex: Int, trimRight: Bool, startCol: Int = 0, endCol: Int = -1, skipNullCellsFollowingWide: Bool = false, characterProvider: ((CharData) -> Character)? = nil) -> String
    {
        let line = _lines [lineIndex]
        return line.translateToString(trimRight: trimRight, startCol: startCol, endCol: endCol, skipNullCellsFollowingWide: skipNullCellsFollowingWide, characterProvider: characterProvider)
    }
    
    func setupTabStops (index: Int = -1, tabStopWidth: Int)
    {
        var idx = index
        
        if idx != -1 {
            if tabStops.count > cols {
                tabStops.removeSubrange(cols...)
            } else {
                for _ in cols..<tabStops.count {
                    tabStops.append(false)
                }
            }
            let from = min (index, cols - 1)
            if !tabStops [from] {
                idx = previousTabStop (from)
            }
        } else {
            tabStops = Array.init (repeating: false, count: cols)
            idx = 0
        }
        for i in stride(from: idx, to: cols, by: tabStopWidth) {
            tabStops [i] = true
        }
    }
    
    func tabSet (pos : Int)
    {
        if pos < tabStops.count {
            tabStops [pos] = true
        }
    }
    
    func tabClear (pos : Int)
    {
        if pos < tabStops.count {
            tabStops [pos] = false
        }
    }
    
    func clearTabStops ()
    {
        tabStops = Array.init (repeating: false, count: tabStops.count)
    }
    
    func previousTabStop (_ index : Int = -1) -> Int
    {
        var idx = index == -1 ? x : index
        while idx > 0 && !tabStops [idx-1] {
            idx = idx - 1
        }
        if idx > 0 {
            idx -= 1
        }
        return idx >= cols ? cols - 1 : idx
    }
    
    func nextTabStop (marginMode: Bool, _ index : Int = -1) -> Int
    {
        // Users marginMode because apparently for tabs, there is no need to have originMode set
        let limit = min(marginMode ? marginRight : (cols-1),currentLineColumns-1)
        var idx = index == -1 ? x : index
        
        repeat {
            idx = idx + 1
            if idx > limit {
                break
            }
            if tabStops [idx] {
                break
            }
        } while idx < limit
        return idx >= limit ? limit : idx
    }
    
    func getWrappedLineTrimmedLength (_ lines: CircularBufferLineList, _ row: Int, _ cols: Int) -> Int
    {
        return getWrappedLineTrimmedLength (lines [row], row == lines.count - 1 ? nil : lines [row + 1], cols)
    }

    func getWrappedLineTrimmedLength (_ lines: [BufferLine], _ row: Int, _ cols: Int) -> Int
    {
        return getWrappedLineTrimmedLength (lines [row], row == lines.count - 1 ? nil : lines [row+1], cols)
    }

    func getWrappedLineTrimmedLength (_ line: BufferLine, _ nextLine: BufferLine?, _ cols: Int) -> Int
    {
        // If this is the last row in the wrapped line, get the actual trimmed length
        if nextLine == nil {
            return min (line.getTrimmedLength (), line.count)
        }
        // A line can be shorter than the old width; do not count cells that
        // are not there.
        let cols = min (cols, line.count)
        if cols <= 0 {
            return 0
        }

        // Detect whether the following line starts with a wide character and the end of the current line
        // is null, if so then we can be pretty sure the null character should be excluded from the line
        // length]
        let endsInNull = !(line.hasContent (index: cols - 1)) && line.getWidth (index: cols - 1) == 1
        let followingLineStartsWithWide = nextLine?.getWidth (index: 0) == 2

        if endsInNull && followingLineStartsWithWide {
            return cols - 1
        }

        return cols
    }

    private struct ReflowImageAnchor {
        let offset: Int
        var image: TerminalImage
    }
    private func captureReflowImages(_ group: [BufferLine], columns: Int) -> [ReflowImageAnchor] {
        var offset = 0, result: [ReflowImageAnchor] = []
        for (index, line) in group.enumerated() {
            for image in line.images ?? [] { result.append(ReflowImageAnchor(offset: offset+image.col, image: image)) }
            offset += getWrappedLineTrimmedLength(group, index, columns)
        }
        return result
    }
    private func restoreReflowImages(_ anchors: [ReflowImageAnchor], group: [BufferLine], lengths: [Int]) {
        guard !anchors.isEmpty, !lengths.isEmpty else { return }
        group.forEach { $0.images = nil }
        for anchor in anchors {
            var remaining = anchor.offset, row = 0
            while row+1 < lengths.count && remaining >= lengths[row] { remaining -= lengths[row]; row += 1 }
            var image = anchor.image; image.col = remaining
            group[row].attach(image: image)
        }
    }

    func getLinesToRemove (oldCols: Int, newCols: Int, bufferAbsoluteY: Int, nullChar: CharData) -> [Int]
    {
        // Gather all BufferLines that need to be removed from the Buffer here so that they can be
        // batched up and only committed once
        var toRemove : [Int] = []

        var y = 0
        while y < lines.count-1 {
            defer { y = y + 1}
            // Check if this row is wrapped
            var i = y
            i = i + 1
            var nextLine = lines [i]
            if !nextLine.isWrapped {
                continue
            }

            // Check how many lines it's wrapped for
            var wrappedLines : [BufferLine] = []
            wrappedLines.append (lines [y])
            while i < lines.count && nextLine.isWrapped {
                wrappedLines.append (nextLine)
                i += 1
                nextLine = lines [i]
            }

            // DEC-sized lines have physical row identity; never merge/reflow their halves.
            if wrappedLines.contains(where: { $0.renderMode != .single }) { continue }

            // If these lines contain the cursor don't touch them, the program will handle fixing up wrapped
            // lines with the cursor
            if bufferAbsoluteY >= y && bufferAbsoluteY < i {
                y += wrappedLines.count - 1
                continue
            }

            let imageAnchors = captureReflowImages(wrappedLines, columns: oldCols)
            // Copy buffer data to new locations
            var destLineIndex = 0
            var destCol = getWrappedLineTrimmedLength (wrappedLines, destLineIndex, oldCols)
            var srcLineIndex = 1
            var srcCol = 0
            while srcLineIndex < wrappedLines.count {
                let srcTrimmedTineLength = getWrappedLineTrimmedLength (wrappedLines, srcLineIndex, oldCols)
                let srcRemainingCells = srcTrimmedTineLength - srcCol
                let destRemainingCells = newCols - destCol
                let cellsToCopy = min (srcRemainingCells, destRemainingCells)

                if destLineIndex < wrappedLines.count {
                    wrappedLines [destLineIndex].copyFrom (wrappedLines [srcLineIndex], srcCol: srcCol,
                                                           dstCol: destCol, len: cellsToCopy)
                }

                destCol += cellsToCopy;
                if destCol == newCols {
                    destLineIndex += 1
                    destCol = 0;
                }

                srcCol += cellsToCopy;
                if srcCol == srcTrimmedTineLength {
                    srcLineIndex += 1
                    srcCol = 0;
                }

                // Make sure the last cell isn't wide, if it is copy it to the current dest
                if destCol == 0 && destLineIndex != 0 {
                    if wrappedLines [destLineIndex - 1].getWidth(index: newCols - 1) == 2 {
                        wrappedLines [destLineIndex].copyFrom (wrappedLines [destLineIndex - 1], srcCol: newCols - 1, dstCol: destCol, len: 1)
                        destCol += 1
                        // Null out the end of the last row
                        wrappedLines [destLineIndex - 1].replaceCells (start: newCols - 1, end: newCols, fillData: nullChar)
                    }
                }
            }

            // Clear out remaining cells or fragments could remain;
            wrappedLines [destLineIndex].replaceCells (start: destCol, end: newCols, fillData: nullChar)

            // Work backwards and remove any rows at the end that only contain null cells
            var countToRemove = 0
            var ix = wrappedLines.count-1
            
            while ix > 0 {
                defer { ix = ix - 1 }
                if ix > destLineIndex || wrappedLines [ix].getTrimmedLength () == 0 {
                    countToRemove += 1
                } else {
                    break
                }
            }

            // Image-only tails still own raster strips even when their text is blank.
            if let lastAnchor = imageAnchors.map(\.offset).max() {
                let requiredRows = min(wrappedLines.count, lastAnchor / newCols + 1)
                countToRemove = min(countToRemove, wrappedLines.count-requiredRows)
            }
            let surviving = wrappedLines.count-countToRemove
            let imageLengths = (0..<surviving).map { getWrappedLineTrimmedLength(wrappedLines[$0], $0+1 < surviving ? wrappedLines[$0+1] : nil, newCols) }
            restoreReflowImages(imageAnchors, group: wrappedLines, lengths: imageLengths)
            if countToRemove > 0 {
                toRemove.append (y + wrappedLines.count - countToRemove) // index
                toRemove.append (countToRemove)
            }

            y += wrappedLines.count - 1
        }

        return toRemove
    }
    
    func reflowWider (_ oldCols: Int, _ oldRows: Int, _ newCols: Int, _ newRows: Int)
    {
        let toRemove = getLinesToRemove(oldCols: oldCols, newCols: newCols, bufferAbsoluteY: yBase + y, nullChar: CharData.Null)
        
        //print ("Lines to remove: \(toRemove) \(toRemove.count)")
        if toRemove.count > 0 {
            // Create new layout
            let layout = CircularList<Int> (maxLength: lines.count)
            layout.makeEmpty = { line in 0 }

            // First iterate through the list and get the actual indexes to use for rows
            var nextToRemoveIndex = 0
            var nextToRemoveStart = toRemove [nextToRemoveIndex]
            var countRemovedSoFar = 0

            var i = 0
            while i < lines.count {
                if nextToRemoveStart == i {
                    nextToRemoveIndex += 1
                    let countToRemove = toRemove [nextToRemoveIndex]

                    i += countToRemove - 1
                    countRemovedSoFar += countToRemove

                    nextToRemoveStart = Int.max
                    if nextToRemoveIndex < toRemove.count - 1 {
                        nextToRemoveIndex += 1
                        nextToRemoveStart = toRemove [nextToRemoveIndex]
                    }
                } else {
                    layout.push (i)
                }
                i += 1
            }

            // Apply the new layout
            let newLayoutLines = CircularBufferLineList (maxLength: lines.count)
            newLayoutLines.makeEmpty = { [unowned self] line in getBlankLine(attribute: CharData.defaultAttr, isWrapped: false) }
            for i in 0..<layout.count {
                  newLayoutLines.push (lines [layout [i]])
            }
                  
            // Rearrange the list
            for i in 0..<newLayoutLines.count {
                  lines [i] = newLayoutLines [i]
            }
            lines.count = layout.count
            
            // adjust viewport
            var viewportAdjustments = countRemovedSoFar
            while viewportAdjustments > 0 {
                viewportAdjustments -= 1
                if yBase == 0 {
                    if y > 0 {
                        y -= 1
                    }
    
                    if lines.count < newRows {
                        // Add an extra row at the bottom of the viewport
                        lines.push (BufferLine (cols: newCols, fillData: CharData.Null))
                    }
                } else {
                    if yDisp == yBase {
                        yDisp -= 1
                    }
                    yBase -= 1
                }
            }
            savedY = max (savedY - countRemovedSoFar, 0)
        }
    }
    
    // Gets the new line lengths for a given wrapped line. The purpose of this function it to pre-
    // compute the wrapping points since wide characters may need to be wrapped onto the following line.
    // This function will return an array of numbers of where each line wraps to, the resulting array
    // will only contain the values `newCols` (when the line does not end with a wide character) and
    // `newCols - 1` (when the line does end with a wide character), except for the last value which
    // will contain the remaining items to fill the line.
    // Calling this with a `newCols` value of `1` will lock up.
    func getNewLineLengths (wrappedLines: [BufferLine] , oldCols: Int, newCols: Int) -> [Int]
    {
        var newLineLengths : [Int] = []

        var cellsNeeded = 0
        for i in 0..<wrappedLines.count {
               cellsNeeded += getWrappedLineTrimmedLength (wrappedLines, i, oldCols)
        }

        // Use srcCol and srcLine to find the new wrapping point, use that to get the cellsAvailable and
        // linesNeeded
        var srcCol = 0;
        var srcLine = 0;
        var cellsAvailable = 0;
        while cellsAvailable < cellsNeeded {
               if cellsNeeded - cellsAvailable < newCols {
                       // Add the final line and exit the loop
                       newLineLengths.append (cellsNeeded - cellsAvailable)
                       break;
               }

               srcCol += newCols
               let oldTrimmedLength = getWrappedLineTrimmedLength (wrappedLines, srcLine, oldCols)
               if srcCol > oldTrimmedLength {
                       srcCol -= oldTrimmedLength
                       srcLine += 1
               }

               let endsWithWide = srcLine < wrappedLines.count &&
                                  wrappedLines [srcLine].getWidth(index: srcCol - 1) == 2
               if endsWithWide {
                       srcCol -= 1
               }

               let lineLength = endsWithWide ? newCols - 1 : newCols
               newLineLengths.append (lineLength)
               cellsAvailable += lineLength
        }

        return newLineLengths
    }

    struct InsertionSet {
        var lines: [BufferLine]
        var start: Int
        var isNull: Bool
        public static func Null () -> InsertionSet { InsertionSet (lines: [], start: 0, isNull: true) }
    }
    
    func reflowNarrower (_ oldCols: Int, _ oldRows: Int, _ newCols: Int, _ newRows: Int)
    {
        // Gather all BufferLines that need to be inserted into the Buffer here so that they can be
        // batched up and only committed once
        var toInsert : [InsertionSet] = []
        var countToInsert = 0

        // Go backwards as many lines may be trimmed and this will avoid considering them
        var y = lines.count-1
        while y >= 0 {
            defer { y -= 1 }
            // Check whether this line is a problem or not, if not skip it
            var nextLine = lines [y]
            let lineLength = nextLine.getTrimmedLength ()
            if !nextLine.isWrapped && lineLength <= newCols {
                continue
            }

            // Gather wrapped lines and adjust y to be the starting line
            var wrappedLines : [BufferLine] = []
            wrappedLines.append (nextLine)
            while nextLine.isWrapped && y > 0 {
                y -= 1
                nextLine = lines [y]
                wrappedLines.insert (nextLine, at: 0)
            }

            // DEC-sized lines have physical row identity; never merge/reflow their halves.
            if wrappedLines.contains(where: { $0.renderMode != .single }) { continue }

            // If these lines contain the cursor don't touch them, the program will handle fixing up
            // wrapped lines with the cursor
            let absoluteY = yBase + self.y

            if absoluteY >= y && absoluteY < y + wrappedLines.count {
                continue
            }

            let imageAnchors = captureReflowImages(wrappedLines, columns: oldCols)
            let lastLineLength = wrappedLines [wrappedLines.count - 1].getTrimmedLength ()
            let destLineLengths = getNewLineLengths (wrappedLines: wrappedLines, oldCols: oldCols, newCols: newCols)
            if destLineLengths.count == 0 {
                continue
            }
            let linesToAdd = destLineLengths.count - wrappedLines.count
            if growsHistory { reserveHistory(lines.count + countToInsert + max(0,linesToAdd),screenRows:newRows) }

            var trimmedLines: Int
            if yBase == 0 && self.y != lines.count - 1 {
                // If the top section of the buffer is not yet filled
                trimmedLines = max (0, self.y - lines.maxLength + linesToAdd)
            } else {
                trimmedLines = max (0, lines.count - lines.maxLength + linesToAdd)
            }

            // Add the new lines
            var newLines : [BufferLine] = []
            if linesToAdd > 0 {
                for _ in 0..<linesToAdd {
                    let newLine = getBlankLine (attribute: CharData.defaultAttr, isWrapped: true)
                    newLines.append (newLine)
                }
            }

            if newLines.count > 0 {
                toInsert.append (InsertionSet (lines: newLines, start: y + wrappedLines.count + countToInsert, isNull: false))
                
                countToInsert += newLines.count
            }
            for l in newLines {
                wrappedLines.append (l)
            }

            // Copy buffer data to new locations, this needs to happen backwards to do in-place
            var destLineIndex = destLineLengths.count - 1 // Math.floor(cellsNeeded / newCols)
            var destCol = destLineLengths [destLineIndex] // cellsNeeded % newCols;
            if destCol == 0 {
                destLineIndex -= 1
                destCol = destLineLengths [destLineIndex]
            }

            var srcLineIndex = wrappedLines.count - linesToAdd - 1
            var srcCol = lastLineLength
            // The lengths come from the line contents. Keep each copy inside
            // both lines, and stop when there is no destination line.
            while srcLineIndex >= 0 && destLineIndex >= 0 {
                srcCol = min (srcCol, wrappedLines [srcLineIndex].count)
                destCol = min (destCol, wrappedLines [destLineIndex].count)
                let cellsToCopy = min (srcCol, destCol)
                wrappedLines [destLineIndex].copyFrom (wrappedLines [srcLineIndex], srcCol: srcCol - cellsToCopy, dstCol: destCol - cellsToCopy, len: cellsToCopy)
                destCol -= cellsToCopy
                if destCol == 0 {
                    destLineIndex -= 1
                    if destLineIndex >= 0 {
                        destCol = destLineLengths [destLineIndex]
                    }
                }

                srcCol -= cellsToCopy
                if srcCol == 0 {
                    srcLineIndex -= 1
                    let wrappedLinesIndex = max (srcLineIndex, 0)
                    srcCol = getWrappedLineTrimmedLength (wrappedLines, wrappedLinesIndex, oldCols)
                }
            }

            // Null out the end of the line ends if a wide character wrapped to the following line
            for i in 0..<min (wrappedLines.count, destLineLengths.count) {
                if destLineLengths [i] < newCols && destLineLengths [i] < wrappedLines [i].count {
                    wrappedLines [i] [destLineLengths [i]] = CharData.Null
                }
            }

            restoreReflowImages(imageAnchors, group: wrappedLines, lengths: destLineLengths)
            // Adjust viewport as needed
            var viewportAdjustments = linesToAdd - trimmedLines
            while viewportAdjustments > 0 {
                viewportAdjustments -= 1
                if yBase == 0 {
                    if self.y < newRows - 1 {
                        self.y += 1
                        lines.pop ()
                    } else {
                        yBase += 1
                        yDisp += 1
                    }
                } else {
                    // Ensure ybase does not exceed its maximum value
                    if yBase < min (lines.maxLength, lines.count + countToInsert) - newRows {
                        if yBase == yDisp {
                            yDisp += 1
                        }

                        yBase += 1
                    }
                }
            }

            savedY = min (savedY + linesToAdd, yBase + newRows - 1)
        }

        rearrange (toInsert, countToInsert)
    }

    func rearrange (_ toInsert: [InsertionSet], _ countToInsert: Int)
    {
        // Rearrange lines in the buffer if there are any insertions, this is done at the end rather
        // than earlier so that it's a single O(n) pass through the buffer, instead of O(n^2) from many
        // costly calls to CircularList.splice.
        if toInsert.count > 0 {
            // Record buffer insert events and then play them back backwards so that the indexes are
            // correct
            // let insertEvents : [Int] = []

            // Record original lines so they don't get overridden when we rearrange the list
            let originalLines = CircularBufferLineList (maxLength: lines.maxLength)
            for i in 0..<lines.count {
                originalLines.push (lines [i])
            }

            let originalLinesLength = lines.count

            var originalLineIndex = originalLinesLength - 1
            var nextToInsertIndex = 0
            var nextToInsert = toInsert [nextToInsertIndex]
            lines.count = min (lines.maxLength, lines.count + countToInsert)
        
            var countInsertedSoFar = 0
            var i = min (lines.maxLength - 1, originalLinesLength + countToInsert - 1)
            while i >= 0 {
                defer { i = i-1 }
                if !nextToInsert.isNull && nextToInsert.start > originalLineIndex + countInsertedSoFar {
                        // Insert extra lines here, adjusting i as needed
                    for nexti in (0..<nextToInsert.lines.count).reversed() {
                        if i < 0 {
                            // if we reflow and the content has to be scrolled back past the beginning
                            // of the buffer then we end up loosing those lines
                            break
                        }
                        lines [i] = nextToInsert.lines [nexti]
                        i -= 1
                    }

                    i += 1

                    countInsertedSoFar += nextToInsert.lines.count
                    if nextToInsertIndex < toInsert.count - 1 {
                        nextToInsertIndex += 1
                       nextToInsert = toInsert [nextToInsertIndex]
                    } else {
                        nextToInsert = InsertionSet.Null ()
                    }
                } else {
                    lines [i] = originalLines [originalLineIndex]
                    originalLineIndex -= 1
                }
            }
        }
    }
    
    func reflow (_ newCols: Int, _ newRows: Int)
    {
        if cols == newCols {
            return
        }
        // iterate through rows, ignore the last one as it cannot be wrapped

        if newCols > cols {
            reflowWider (cols, rows, newCols, newRows)
        } else {
            reflowNarrower (cols, rows, newCols, newRows)
        }
        recalculateLinesWithImagesCount()
    }
    
    static var n = 0
    
    func dump ()
    {
        var str = ""
        str += "xDisp=\(xDisp), yDisp=\(yDisp), xBase=\(xBase), yBase=\(yBase)\n"
        str += "scrollTop=\(scrollTop) scrollBottom=\(scrollBottom)\n"
        str += "count=\(lines.count) maxLength=\(lines.maxLength)\n"
        for i in 0..<_lines.getArray().count {
            var txt: String
            if let r = _lines.getArray()[i] {
                txt = r.debugDescription.replacingOccurrences(of: "\u{0}", with: " ")
            } else {
                txt = "<empty>"
            }
            let flag = i >= yDisp ? ">>" : "  "
            let istr = String (format: "%03d", i)
            let cstr = String (format: "%03d", _lines.debugGetCyclicIndex(i))
            str += "[\(istr):\(cstr)]\(flag)\(txt)\n"
        }
        let file = "/Users/miguel/Downloads/Logs/dump-\(Buffer.n)"
        do {
            try str.write(to: URL.init (fileURLWithPath: file), atomically: false, encoding: .utf8)

        } catch {
            print ("Could not log the dump() contents to \(file)")
        }
        Buffer.n += 1
    }
    
    // This variable holds the last location that we poked a Character on.   This is required
    // because combining unicode characters come after the character, so we need to poke back
    // at this location.   We track the buffer (so we can distinguish Alt/Normal), the buffer line
    // that we fetched, and the column.
    var lastBufferStorage: (y: Int, x: Int, cols: Int, rows: Int) = (0, 0, 0, 0)

    /// This context may only be used synchronously, without callbacks or any
    /// intervening cursor/model mutation. Runs never wrap or scroll.
    struct OrdinaryRunContext {
        let line: BufferLine
        let column: Int
        let lineIndex: Int
        let cols: Int
        let rows: Int
        let continuation: Attribute
        var availableColumns: Int { cols-column }
    }

    func ordinaryRunContext() -> OrdinaryRunContext? {
        let column = _x,cols = _cols
        guard !insertMode,!marginMode,column >= 0,column < cols else { return nil }
        let index = _y+_yBase,line = _lines[index]
        guard line.sizedRuns == nil,line.renderMode == .single,line.count >= cols else { return nil }
        return OrdinaryRunContext(line:line,column:column,lineIndex:index,cols:cols,rows:_rows,continuation:curAttr)
    }

    func insertOrdinaryRun(_ scalars: UnsafeBufferPointer<OrdinaryScalar>,columns: Int,
                           lastLeadOffset: Int,attribute: Attribute,context: OrdinaryRunContext) {
        context.line.writeOrdinaryRun(scalars,at:context.column,columns:columns,
                                      attribute:attribute,continuation:context.continuation)
        _x = context.column+columns
        lastBufferStorage = (context.lineIndex,context.column+lastLeadOffset,context.cols,context.rows)
    }

    /// Context and cache are used only synchronously. The row writer cannot
    /// wrap, scroll or call a delegate; cursor/anchor commit follows its borrow.
    func insertOrdinaryUTF8(_ bytes: UnsafeBufferPointer<UInt8>,attribute: Attribute,
                            cache: inout UnicodeScalarPrintCache,context: OrdinaryRunContext) -> OrdinaryUTF8WriteResult {
        let result = context.line.writeOrdinaryUTF8(bytes,at:context.column,maximumColumns:context.availableColumns,
                                                    attribute:attribute,continuation:context.continuation,cache:&cache,
                                                    hasScrollback:hasScrollback)
        if case .written(let written) = result {
            _x = context.column+written.columns
            lastBufferStorage = (context.lineIndex,context.column+written.lastLeadOffset,context.cols,context.rows)
        }
        return result
    }
    
    var currentLineColumns: Int {
        let index = _y + _yBase
        guard index >= 0, index < _lines.count else { return _cols }
        return _lines[index].renderMode == .single ? _cols : max(1, _cols / 2)
    }

    /// CUP has already resolved origin mode and bounded its destination row.
    /// Set both coordinates together so the ordinary property setters do not
    /// repeatedly resolve the same destination row's rendering width.
    func positionCursor(column: Int,row: Int) {
        _y = row
        _x = column == 0 ? 0 : min(currentLineColumns-1,column)
    }

    /// Bulk ordinary text while keeping special modes and wrap transitions on
    /// the existing single-character path (including the last grapheme anchor).
    func insertFittingASCII(_ bytes: ArraySlice<UInt8>,attribute: Attribute) -> Bool {
        let fastX = _x,fastCols = _cols
        if !bytes.isEmpty,!insertMode,!marginMode,fastX >= 0,fastX < fastCols,bytes.count <= fastCols-fastX {
            let y = _y,yBase = _yBase,rows = _rows
            let line = _lines[y+yBase]
            if line.sizedRuns == nil,line.renderMode == .single,line.count >= fastX+bytes.count {
                line.writeASCII(bytes,at:fastX,attribute:attribute)
                lastBufferStorage = (y+yBase,fastX+bytes.count-1,fastCols,rows)
                _x = fastX+bytes.count
                return true
            }
        }
        return false
    }

    /// Keep the ordinary fitting writer's call shape unchanged. This combined
    /// path validates coordinates and obtains its row only once for both edits.
    func insertFittingASCIIAndEraseTail(_ bytes: ArraySlice<UInt8>,attribute: Attribute,eraseAttribute: Attribute,columns: Int) -> Bool {
        let x = _x,y = _y,base = _yBase,cols = _cols,rows = _rows
        guard !bytes.isEmpty,!insertMode,!marginMode,cols == columns,x >= 0,x < cols,
              bytes.count < cols-x,y >= 0,y < rows else { return false }
        let line = _lines[y+base]
        guard line.sizedRuns == nil,line.renderMode == .single,line.count >= cols else { return false }
        let end = x+bytes.count
        if x == 0,line.count == cols { line.replaceWithFittingASCII(bytes,attribute:attribute,blank:eraseAttribute) }
        else {
            line.writeASCII(bytes,at:x,attribute:attribute)
            line.replaceCells(start:end,end:cols,fillData:CharData(attribute:eraseAttribute))
        }
        lastBufferStorage = (y+base,end-1,cols,rows)
        _x = end
        return true
    }

    /// Collect a complete contiguous row before touching its old style/data.
    /// A failed lookahead consumes nothing and mutates no terminal state.
    func coalesceCompletePositionedRow(_ data: ArraySlice<UInt8>,firstCSI: FastCSI,
                                      attribute: Attribute,cache: inout UnicodeScalarPrintCache)
        -> (end: Int,row: Int,lastCSI: FastCSI)? {
        let cols = _cols,rows = _rows,base = _yBase,row = max(1,firstCSI.first)-1
        guard !insertMode,!marginMode,max(1,firstCSI.second) == 1,row < rows else { return nil }
        let line = _lines[row+base]
        guard line.sizedRuns == nil,line.renderMode == .single,line.count == cols else { return nil }
        return withUnsafeTemporaryAllocation(of:OrdinaryScalar.self,capacity:cols) { output in
            data.withUnsafeBufferPointer { bytes in
                var index = firstCSI.end-data.startIndex,columns = 0,count = 0,lastLead = 0
                var lastCSI = firstCSI,writes: UInt64 = 0
                while columns < cols {
                    let start = index,asciiEnd = EscapeSequenceParser.printableASCIIEnd(bytes,from:index)
                    while index < bytes.count,bytes[index] >= 32,bytes[index] != 127,columns < cols {
                        guard let scalar = OrdinaryUTF8Decoder.scalar(bytes,at:index,cache:&cache),
                              Int(scalar.width) <= cols-columns else { return nil }
                        output[count] = OrdinaryScalar(code:scalar.code,width:scalar.width)
                        count += 1;lastLead = columns;columns += Int(scalar.width);index += scalar.bytes
                    }
                    guard index > start else { return nil }
                    writes += 1
                    if asciiEnd > start,index > asciiEnd { writes += 1 }
                    if columns == cols { break }
                    guard index+2 < bytes.count,bytes[index] == 0x1b,
                          let next = EscapeSequenceParser.decodeFastCSI(data,from:data.startIndex+index),next.kind == 72,
                          max(1,next.first)-1 == row,max(1,next.second)-1 == columns else { return nil }
                    lastCSI = next;index = next.end-data.startIndex
                }
                line.replaceCompleteOrdinaryRun(UnsafeBufferPointer(start:output.baseAddress,count:count),
                    columns:cols,attribute:attribute,continuation:curAttr,writes:writes)
                _x = cols;_y = row;lastBufferStorage = (row+base,lastLead,cols,rows)
                return (data.startIndex+index,row,lastCSI)
            }
        }
    }

    /// Complete fitting CUP/text transactions have no scroll or delegate boundary.
    /// A rejected next command remains entirely unconsumed for ordinary parsing.
    func coalescePositionedOrdinaryRuns(_ data: ArraySlice<UInt8>,firstCSI: FastCSI,
                                       attribute: Attribute,cache: inout UnicodeScalarPrintCache)
        -> (end: Int,firstRow: Int,lastRow: Int,lastCSI: FastCSI)? {
        let cols = _cols,rows = _rows,base = _yBase,continuation = curAttr
        guard !insertMode,!marginMode else { return nil }
        var command = firstCSI,lastCSI = firstCSI,end = firstCSI.end,count = 0
        var firstRow = rows,lastRow = 0
        while true {
            let row = max(1,command.first)-1,column = max(1,command.second)-1,start = command.end
            guard row < rows,column < cols,start < data.endIndex else { break }
            let line = _lines[row+base]
            guard line.sizedRuns == nil,line.renderMode == .single,line.count >= cols else { break }
            let asciiEnd = data.withUnsafeBufferPointer {
                data.startIndex+EscapeSequenceParser.printableASCIIEnd($0,from:start-data.startIndex)
            }
            let writtenEnd: Int
            if asciiEnd > start,(asciiEnd == data.endIndex || data[asciiEnd] < 128) {
                guard asciiEnd-start <= cols-column else { break }
                // Leave EL transactions with the existing combined row writer.
                if asciiEnd+2 < data.endIndex,data[asciiEnd] == 0x1b,data[asciiEnd+1] == 0x5b,
                   data[asciiEnd+2] == 0x4b || (data[asciiEnd+2] == 0x30 && asciiEnd+3 < data.endIndex && data[asciiEnd+3] == 0x4b) { break }
                line.writeASCII(data[start..<asciiEnd],at:column,attribute:attribute)
                _x = column+asciiEnd-start
                lastBufferStorage = (row+base,_x-1,cols,rows)
                writtenEnd = asciiEnd
            } else {
                guard data[start] >= 32 else { break }
                let context = OrdinaryRunContext(line:line,column:column,lineIndex:row+base,
                    cols:cols,rows:rows,continuation:continuation)
                let result = data.withUnsafeBufferPointer {
                    insertOrdinaryUTF8(UnsafeBufferPointer(rebasing:$0[(start-data.startIndex)...]),
                        attribute:attribute,cache:&cache,context:context)
                }
                guard case .written(let written) = result else { break }
                writtenEnd = start+written.bytes
                if asciiEnd > start,writtenEnd > asciiEnd { line.recordSkippedASCIIWrites(1) }
            }
            _y = row;count += 1;end = writtenEnd;lastCSI = command
            firstRow = min(firstRow,row);lastRow = max(lastRow,row)
            guard end+2 < data.endIndex,data[end] == 0x1b,
                  let next = EscapeSequenceParser.decodeFastCSI(data,from:end),next.kind == 72 else { break }
            command = next
        }
        return count == 0 ? nil:(end,firstRow,lastRow,lastCSI)
    }

    /// Fitting positioned ASCII shares CUP's row lookup with the write.
    func positionWriteASCII(_ bytes: ArraySlice<UInt8>,column: Int,row: Int,attribute: Attribute) -> Bool {
        let cols = _cols,rows = _rows,base = _yBase
        guard !bytes.isEmpty,!insertMode,!marginMode,column >= 0,column < cols,
              bytes.count <= cols-column,row >= 0,row < rows else { return false }
        let line = _lines[row+base]
        guard line.sizedRuns == nil,line.renderMode == .single,line.count >= cols else { return false }
        line.writeASCII(bytes,at:column,attribute:attribute)
        let end = column+bytes.count
        lastBufferStorage = (row+base,end-1,cols,rows)
        _x = end;_y = row
        return true
    }

    /// A complete ordinary positioned update can validate its target once.
    func positionWriteASCIIAndEraseTail(_ bytes: ArraySlice<UInt8>,column: Int,row: Int,attribute: Attribute,eraseAttribute: Attribute,columns: Int) -> Bool {
        let cols = _cols,rows = _rows,base = _yBase
        guard !bytes.isEmpty,!insertMode,!marginMode,cols == columns,column >= 0,column < cols,
              bytes.count < cols-column,row >= 0,row < rows else { return false }
        let line = _lines[row+base]
        guard line.sizedRuns == nil,line.renderMode == .single,line.count >= cols else { return false }
        let end = column+bytes.count
        if column == 0,line.count == cols { line.replaceWithFittingASCII(bytes,attribute:attribute,blank:eraseAttribute) }
        else {
            line.writeASCII(bytes,at:column,attribute:attribute)
            line.replaceCells(start:end,end:cols,fillData:CharData(attribute:eraseAttribute))
        }
        lastBufferStorage = (row+base,end-1,cols,rows)
        _x = end;_y = row
        return true
    }

    private struct PendingPositionedRow {
        var start = 0,end = 0
        var writes: UInt64 = 0
    }
    private struct PositionedASCIIUpdate {
        let row: Int,start: Int,end: Int,next: Int
    }
    private static func positionedASCIIUpdate(_ bytes: UnsafeBufferPointer<UInt8>,from start: Int,columns: Int,rows: Int) -> PositionedASCIIUpdate? {
        // Even the shortest CUP, printable cell and EL need ten bytes.
        // This also covers lookahead for all three permitted row digits.
        guard start >= 0, bytes.count-start >= 10,
              bytes[start] == 0x1b, bytes[start+1] == 0x5b else { return nil }
        let first = bytes[start+2] &- 48
        guard first <= 9 else { return nil }
        var position = start+3, value = Int(first)
        let second = bytes[position] &- 48
        if second <= 9 {
            value = value*10+Int(second)
            position += 1
            let third = bytes[position] &- 48
            if third <= 9 {
                value = value*10+Int(third)
                position += 1
            }
        }
        guard bytes[position] == 0x3b, bytes[position+1] &- 48 <= 1, bytes[position+2] == 0x48 else { return nil }
        let row = max(1,value)-1,textStart = position+3
        guard row < rows,textStart < bytes.count else { return nil }
        let scanCount = min(columns,bytes.count-textStart)
        let bounded = UnsafeBufferPointer(start:bytes.baseAddress,count:textStart+scanCount)
        let end = EscapeSequenceParser.printableASCIIEnd(bounded,from:textStart)
        guard end > textStart,end-textStart < columns,end+2 < bytes.count,
              bytes[end] == 0x1b,bytes[end+1] == 0x5b else { return nil }
        let next: Int
        if bytes[end+2] == 0x4b { next = end+3 }
        else if bytes[end+2] == 0x30,end+3 < bytes.count,bytes[end+3] == 0x4b { next = end+4 }
        else { return nil }
        return PositionedASCIIUpdate(row:row,start:textStart,end:end,next:next)
    }

    /// Only an uninterrupted run of complete column-zero replacements can
    /// discard intermediate cell values. Controls, queries, modes, partial
    /// input and complex rows end the run before any later command executes.
    func coalescePositionedASCIIRows(_ data: ArraySlice<UInt8>,firstStart: Int,firstTextEnd: Int,firstEnd: Int,firstRow: Int,
                                    attribute: Attribute,eraseAttribute: Attribute,columns: Int) -> (end: Int,first: Int,last: Int)? {
        let cols = _cols,rows = _rows,base = _yBase
        guard !insertMode,!marginMode,!hasAnyImages,cols == columns,rows > 0,rows <= 256,
              firstRow >= 0,firstRow < rows,firstStart >= data.startIndex,firstTextEnd > firstStart,
              firstTextEnd-firstStart < cols,firstEnd <= data.endIndex,data.endIndex-firstEnd >= 512,
              base >= 0,base+rows <= _lines.count else { return nil }
        let firstLine = _lines[base+firstRow]
        guard firstLine.renderMode == .single,firstLine.count == cols else { return nil }
        return data.withUnsafeBufferPointer { bytes in
            let firstNext = firstEnd-data.startIndex
            guard let second = Self.positionedASCIIUpdate(bytes,from:firstNext,columns:cols,rows:rows) else { return nil }
            let secondLine = _lines[base+second.row]
            guard secondLine.renderMode == .single,secondLine.count == cols else { return nil }
            return withUnsafeTemporaryAllocation(of:PendingPositionedRow.self,capacity:rows) { pending in
                pending.baseAddress!.initialize(repeating:PendingPositionedRow(),count:rows)
                defer { pending.baseAddress!.deinitialize(count:rows) }
                pending[firstRow] = PendingPositionedRow(start:firstStart-data.startIndex,end:firstTextEnd-data.startIndex,writes:1)
                var update = second,position = firstNext,lastRow = firstRow,lastLength = firstTextEnd-firstStart
                var low = firstRow,high = firstRow
                while true {
                    let previous = pending[update.row]
                    if previous.writes == 0 {
                        let line = _lines[base+update.row]
                        guard line.sizedRuns == nil,line.renderMode == .single,line.count == cols else { break }
                    }
                    pending[update.row] = PendingPositionedRow(start:update.start,end:update.end,writes:previous.writes &+ 1)
                    lastRow = update.row;lastLength = update.end-update.start;position = update.next
                    low = min(low,update.row);high = max(high,update.row)
                    guard let next = Self.positionedASCIIUpdate(bytes,from:position,columns:cols,rows:rows) else { break }
                    update = next
                }
                for row in 0..<rows {
                    let value = pending[row]
                    if value.writes == 0 { continue }
                    let line = _lines[base+row]
                    line.replaceWithFittingASCII(data[(data.startIndex+value.start)..<(data.startIndex+value.end)],attribute:attribute,blank:eraseAttribute)
                    if value.writes > 1 { line.recordSkippedRowReplacements(value.writes-1) }
                }
                _x = lastLength;_y = lastRow
                lastBufferStorage = (base+lastRow,lastLength-1,cols,rows)
                return (data.startIndex+position,low,high)
            }
        }
    }

    private struct PendingPrefixRow {
        var start = 0,end = 0
        var writes: UInt64 = 0
        var attribute = Attribute.empty
    }
    private struct DecodedPositionedPrefix {
        let start: Int,end: Int
        let attribute: Attribute
        let lastCSI: FastCSI
    }

    /// A later fitting prefix can subsume an earlier prefix on the same row.
    /// Shortening writes, queries, unsupported controls and complex rows end
    /// the transaction before their cursor or attribute changes are consumed.
    func coalesceColoredPositionedPrefixes(_ data: ArraySlice<UInt8>,from start: Int,firstRow: Int,
                                          attribute: Attribute,lastCSI: FastCSI,columns: Int)
        -> (end: Int,first: Int,last: Int,attribute: Attribute,lastCSI: FastCSI)? {
        let cols = _cols,rows = _rows,base = _yBase
        guard !insertMode,!marginMode,!hasAnyImages,cols == columns,rows > 0,rows <= 256,
              firstRow >= 0,firstRow < rows,start >= data.startIndex,data.endIndex-start >= 512,
              base >= 0,base+rows <= _lines.count else { return nil }
        let firstLine = _lines[base+firstRow]
        guard firstLine.renderMode == .single,firstLine.count >= cols else { return nil }
        return data.withUnsafeBufferPointer { bytes in
            func prefix(from start: Int,attribute: Attribute,lastCSI: FastCSI) -> DecodedPositionedPrefix? {
                var position = start,attribute = attribute,metadata = lastCSI,commands = 0
                while position < bytes.count,bytes[position] == 0x1b {
                    guard commands < 8,let command = EscapeSequenceParser.decodeFastCSI(data,from:data.startIndex+position),
                          let nextAttribute = command.applyingColor(to:attribute) else { return nil }
                    attribute = nextAttribute
                    position = command.end-data.startIndex;metadata = command;commands += 1
                }
                guard position < bytes.count else { return nil }
                let bounded = UnsafeBufferPointer(start:bytes.baseAddress,count:position+min(cols,bytes.count-position))
                let end = EscapeSequenceParser.printableASCIIEnd(bounded,from:position)
                guard end > position,end-position < cols else { return nil }
                return DecodedPositionedPrefix(start:position,end:end,attribute:attribute,lastCSI:metadata)
            }
            guard let first = prefix(from:start-data.startIndex,attribute:attribute,lastCSI:lastCSI) else { return nil }
            return withUnsafeTemporaryAllocation(of:PendingPrefixRow.self,capacity:rows) { pending in
                pending.baseAddress!.initialize(repeating:PendingPrefixRow(),count:rows)
                defer { pending.baseAddress!.deinitialize(count:rows) }
                var current = first,row = firstRow,updates = 0,low = row,high = row
                while true {
                    let previous = pending[row]
                    pending[row] = PendingPrefixRow(start:current.start,end:current.end,writes:previous.writes &+ 1,attribute:current.attribute)
                    updates += 1;low = min(low,row);high = max(high,row)
                    var next = current.end,homed = false
                    // A redundant home between repaint passes can be included
                    // only when another complete positioned write follows it.
                    if next+2 < bytes.count,bytes[next] == 0x1b,bytes[next+1] == 0x5b,bytes[next+2] == 0x48 {
                        next += 3;homed = true
                    }
                    guard next < bytes.count,bytes[next] == 0x1b,
                          let cup = EscapeSequenceParser.decodeFastCSI(data,from:data.startIndex+next),cup.kind == 72,
                          max(1,cup.second) == 1 else { break }
                    let nextRow = max(1,cup.first)-1
                    guard nextRow < rows else { break }
                    let old = pending[nextRow]
                    // Writes are deferred until the batch ends, so the row's
                    // geometry cannot change between successive prefixes.
                    if old.writes == 0 {
                        let line = _lines[base+nextRow]
                        guard line.sizedRuns == nil,line.renderMode == .single,line.count >= cols else { break }
                    }
                    guard let candidate = prefix(from:cup.end-data.startIndex,attribute:current.attribute,lastCSI:cup) else { break }
                    guard old.writes == 0 || candidate.end-candidate.start >= old.end-old.start else { break }
                    if homed { low = 0 }
                    current = candidate;row = nextRow
                }
                guard updates >= 2 else { return nil }
                for row in 0..<rows {
                    let value = pending[row]
                    if value.writes == 0 { continue }
                    let line = _lines[base+row]
                    line.writeASCII(data[(data.startIndex+value.start)..<(data.startIndex+value.end)],at:0,attribute:value.attribute)
                    if value.writes > 1 { line.recordSkippedASCIIWrites(value.writes-1) }
                }
                _x = current.end-current.start;_y = row
                lastBufferStorage = (base+row,_x-1,cols,rows)
                return (data.startIndex+current.end,low,high,current.attribute,current.lastCSI)
            }
        }
    }

    func insertASCII(_ bytes: ArraySlice<UInt8>,attribute: Attribute) {
        if insertFittingASCII(bytes,attribute:attribute) { return }
        var position = bytes.startIndex
        while position < bytes.endIndex {
            let line = _lines[_y+_yBase]
            if insertMode || marginMode || _x >= _cols || line.sizedRuns != nil || line.renderMode != .single {
                insertCharacter(CharData(attribute:attribute,code:Int32(bytes[position]),size:1))
                position += 1
                continue
            }
            let count = min(_cols-_x,bytes.endIndex-position)
            line.writeASCII(bytes[position..<position+count],at:_x,attribute:attribute)
            lastBufferStorage = (_y+_yBase,_x+count-1,_cols,_rows)
            _x += count; position += count
        }
    }

    func insertCharacter(_ charData: CharData) {
        let width = Int(charData.width),fastX = _x,fastCols = _cols
        if (width == 1 || width == 2),!insertMode,!marginMode,fastX >= 0,fastX < fastCols,width <= fastCols-fastX {
            let y = _y,yBase = _yBase,rows = _rows
            let line = _lines[y+yBase]
            if line.sizedRuns == nil,line.renderMode == .single,line.count >= fastX+width {
                line.writeCharacter(charData,at:fastX,continuation:width == 2 ? curAttr : nil)
                lastBufferStorage = (y+yBase,fastX,fastCols,rows)
                _x = fastX+width
                return
            }
        }
        var chWidth = Int (charData.width)
        
        var right: Int
        // A lower slice is occupied by the row above. Advance through adjacent
        // blocks iteratively, including when a block reaches the wrap boundary.
        while true {
            right = min(marginMode ? _marginRight : _cols - 1, currentLineColumns - 1)
            if _x + chWidth - 1 > right {
                if wraparound {
                    _x = marginMode ? marginLeft : 0
                    if _y >= _scrollBottom { scroll(true) }
                    else {
                        _y += 1
                        _lines[_y+_yBase].isWrapped = true
                    }
                    right = min(marginMode ? _marginRight : _cols - 1, currentLineColumns - 1)
                } else {
                    if chWidth == 2 { return }
                    _x = right
                }
            }
            guard let runs = _lines[_y+_yBase].sizedRuns else { break }
            let target = _x..<(_x + max(1,chWidth))
            if let lower = runs.first(where:{ $0.row > 0 && $0.columns.overlaps(target) }) {
                if lower.columns.upperBound + chWidth > right+1 && (!wraparound || _y == _scrollBottom && _scrollTop == _scrollBottom) { return }
                _x = lower.columns.upperBound
                continue
            }
            eraseSizedBlocks(row:_y+_yBase,columns:target)
            break
        }
        guard _x + chWidth <= _cols else { return }
        let bufferRow = _lines[_y+_yBase]
        var empty = CharData.Null
        empty.attribute = curAttr
        let wideEmpty = CharData(attribute: curAttr, scalar: UnicodeScalar(0)!, size: 0)
        // insert mode: move characters to right
        if insertMode {
            // right shift cells according to the width
            bufferRow.insertCells (pos: _x, n: chWidth, rightMargin: right, fillData: empty)
            // test last cell - since the last cell has only room for
            // a halfwidth char any fullwidth shifted there is lost
            // and will be set to eraseChar
            let lastCell = bufferRow [cols - 1]
            if lastCell.width == 2 {
                bufferRow [_cols - 1] = empty
            }
        }
        
        // write current char to buffer and advance cursor
        lastBufferStorage = (y + yBase, x, cols, rows)
        if _x > right { _x = right }
        bufferRow[_x] = charData
        _x += 1
        
        // fullwidth char - also set next cell to placeholder stub and advance cursor
        // for graphemes bigger than fullwidth we can simply loop to zero
        // we already made sure above, that buffer.x + chWidth will not overflow right
        if chWidth > 0 {
            chWidth -= 1
            while chWidth != 0 && _x < _cols {
                bufferRow [_x] = wideEmpty
                _x += 1
                chWidth -= 1
            }
        }
        
    }
    
    func dumpConsole ()
    {
        let debugBuffer = self
        for y in 0..<debugBuffer._lines.maxLength {
            let flag = y == debugBuffer.yDisp ? "D" : " "
            let yb   = y == debugBuffer.yBase ? "B" : " "
            let istr = String (format: "%03d", y)
            let cstr = String (format: "%03d", debugBuffer._lines.debugGetCyclicIndex(y))
        
            print ("[\(istr):\(cstr)]\(flag)\(yb) \(debugBuffer._lines.getArray() [y].debugDescription)")
        }
    }    
}

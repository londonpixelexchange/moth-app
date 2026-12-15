// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later

#if canImport(CoreText)
import Foundation
import CoreText

/// CoreText applies the Unicode bidirectional algorithm to a complete terminal
/// row. The buffer stays in logical order; this permutation moves whole cells,
/// including combining sequences and both halves of a wide character.
struct TerminalBidiLayout {
    let logicalToVisual: [Int]
    let visualToLogical: [Int]
    var isIdentity: Bool { logicalToVisual.enumerated().allSatisfy { $0.offset == $0.element } }
    func visual(_ column: Int) -> Int { logicalToVisual.indices.contains(column) ? logicalToVisual[column]:column }
    func logical(_ column: Int) -> Int { visualToLogical.indices.contains(column) ? visualToLogical[column]:column }

    static func needsLayout(_ code: UInt32) -> Bool {
        (0x590...0x8ff).contains(code) || (0xfb1d...0xfdff).contains(code) || (0xfe70...0xfeff).contains(code) ||
        (0x10800...0x10fff).contains(code) || (0x1e800...0x1eeff).contains(code) ||
        (0x202a...0x202e).contains(code) || (0x2066...0x2069).contains(code) || code == 0x200f || code == 0x61c
    }

    init(text: String,columns: [Int],widths: [Int],count: Int) {
        let identity = Array(0..<count)
        guard !text.isEmpty,text.utf16.count == columns.count,columns.count == widths.count else {
            logicalToVisual = identity; visualToLogical = identity; return
        }
        // Terminal coordinates have an LTR base. Embeddings, isolates and RTL
        // runs are resolved by CoreText within that fixed coordinate system.
        var direction = CTWritingDirection.leftToRight
        let paragraph = withUnsafePointer(to:&direction) {
            var setting = CTParagraphStyleSetting(spec:.baseWritingDirection,valueSize:MemoryLayout<CTWritingDirection>.size,value:$0)
            return CTParagraphStyleCreate(&setting,1)
        }
        let attributes: [NSAttributedString.Key:Any] = [NSAttributedString.Key(kCTFontAttributeName as String):CTFontCreateWithName("Menlo" as CFString,12,nil),
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String):paragraph,NSAttributedString.Key(kCTLigatureAttributeName as String):0]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:attributes))
        let runs = (CTLineGetGlyphRuns(line) as? [CTRun] ?? []).filter { CTRunGetGlyphCount($0) > 0 }.sorted { a,b in
            func x(_ run: CTRun) -> CGFloat { var point = CGPoint.zero; CTRunGetPositions(run,CFRange(location:0,length:1),&point); return point.x }
            return x(a) < x(b)
        }
        var order: [Int] = [],seen = Set<Int>(),cellWidths: [Int:Int] = [:]
        for run in runs {
            let range = CTRunGetStringRange(run)
            let start = max(0,range.location),end = min(columns.count,range.location+range.length)
            guard start < end else { continue }
            var cells: [Int] = []
            for source in start..<end {
                let column = columns[source]
                cellWidths[column] = widths[source]
                if cells.last != column { cells.append(column) }
            }
            if CTRunGetStatus(run).contains(.rightToLeft) { cells.reverse() }
            for column in cells where seen.insert(column).inserted { order.append(column) }
        }
        var forward = identity,reverse = identity,next = 0
        for column in order {
            let width = cellWidths[column] ?? 1
            for offset in 0..<width where column+offset < count && next+offset < count {
                forward[column+offset] = next+offset; reverse[next+offset] = column+offset
            }
            next += width
        }
        logicalToVisual = forward; visualToLogical = reverse
    }
}

extension TerminalView {
    func bidiLayout(line: BufferLine,cols: Int) -> TerminalBidiLayout? {
        // Fast rejection leaves ordinary ASCII output on the worker path.
        let reader = line.cellReader()
        // A retained row can precede a viewport resize. Decline that stale
        // width before scanning the immutable cell snapshot.
        guard cols >= 0,cols <= reader.columnCount else { return nil }
        // Byte storage contains only ASCII followed by implicit blanks.
        // Neither portion can introduce a directional run.
        if reader.byteSpanEnd(from:0,limit:cols) != nil { return nil }
        var needs = false,col = 0
        while col < cols {
            let cell = reader[col]
            if TerminalBidiLayout.needsLayout(UInt32(bitPattern:cell.code)) || (!cell.isSimpleRune && terminal.getCharacter(for:cell).unicodeScalars.contains { TerminalBidiLayout.needsLayout($0.value) }) { needs = true; break }
            col += max(1,Int(cell.width))
        }
        guard needs else { return nil }
        var text = "",columns: [Int] = [],widths: [Int] = []; col = 0
        while col < cols {
            let cell = reader[col],width = max(1,Int(cell.width))
            let value = cell.code == 0 ? " ":String(terminal.getCharacter(for:cell))
            text += value; columns.append(contentsOf:repeatElement(col,count:value.utf16.count))
            widths.append(contentsOf:repeatElement(width,count:value.utf16.count)); col += width
        }
        return TerminalBidiLayout(text:text,columns:columns,widths:widths,count:cols)
    }
}
#endif

#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@MainActor @Suite(.serialized)
struct TerminalBidiLayoutTests {
    private func layout(_ text: String) -> TerminalBidiLayout {
        var columns: [Int] = [],widths: [Int] = [],col = 0
        for ch in text {
            let width = max(1,ch.unicodeScalars.map { UnicodeUtil.columnWidth(rune:$0) }.max() ?? 1)
            columns += Array(repeating:col,count:String(ch).utf16.count)
            widths += Array(repeating:width,count:String(ch).utf16.count); col += width
        }
        return TerminalBidiLayout(text:text,columns:columns,widths:widths,count:col)
    }
    @Test func hebrewAndNumbersHaveVisualOrderAndReversibleCoordinates() {
        let text = "abc אבג 123 xyz",map = layout(text)
        let chars = Array(text)
        let visual = String(map.visualToLogical.map { chars[$0] })
        #expect(visual == "abc 123 גבא xyz")
        for col in chars.indices { #expect(map.logical(map.visual(col)) == col) }
        #expect(layout("ordinary ASCII").isIdentity)
    }
    @Test func combiningAndWideCharactersMoveAsCells() {
        let text = "a שָׁלוֹם 界 123",map = layout(text)
        #expect(Set(map.logicalToVisual).count == map.logicalToVisual.count)
        for col in map.logicalToVisual.indices { #expect(map.logical(map.visual(col)) == col) }
        #expect(!map.isIdentity)
    }
    @Test func staleLineWidthsDeclineBidirectionalLayout() {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:800,height:160),font:NSFont(name:"Menlo",size:14))
        let row = BufferLine(cols:2)
        for width in [3,4,80] { #expect(view.bidiLayout(line:row,cols:width) == nil) }
    }
    @Test func styledHebrewBackgroundCaretHitAndCopyStayTogether() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:800,height:240),font:NSFont(name:"Menlo",size:14))
        let model = view.getTerminal(); model.resize(cols:40,rows:4)
        view.feed(text:"abc \u{1b}[41mא\u{1b}[42mב\u{1b}[44mג\u{1b}[0m 123 xyz")
        let row = model.buffer.lines[0],map = try #require(view.bidiLayout(line:row,cols:model.cols))
        let info = view.buildAttributedString(row:0,line:row,cols:model.cols)
        let mapped = info.segments.flatMap { $0.utf16Columns }
        #expect(mapped.contains(map.visual(4)))
        #expect(map.visual(4) > map.visual(6))
        #expect(info.cellBackgrounds.contains { $0.column == map.visual(4) })
        let point = CGPoint(x:(CGFloat(map.visual(4))+0.25)*view.cellDimension.width,y:view.frame.height-view.cellDimension.height*0.25)
        #expect(view.calculateMouseHit(at:point).grid.col == 4)
        // Export remains logical, including when rendering has reordered cells.
        #expect(model.exportPlainText().contains("abc אבג 123 xyz"))
        guard case .fallback = view.captureMetalTextRow(row:0,line:row,cols:model.cols,maximumBytes:1_000_000) else {
            Issue.record("Bidi rows must capture the complete paragraph context"); return
        }
    }
}
#endif

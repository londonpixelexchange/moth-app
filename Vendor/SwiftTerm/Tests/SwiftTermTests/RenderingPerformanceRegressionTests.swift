#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct RenderingPerformanceRegressionTests {
    @Test func successiveSynchronizedFramesFreezeLiveEditsAndWrappedHistory() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:12,rows:3,scrollback:8)
        _ = delegate
        terminal.feed(text:(0..<25).map { "line-\($0)\r\n" }.joined())
        func screen(_ buffer: Buffer) -> [String] {
            (0..<buffer.lines.count).map { buffer.lines[$0].translateToString(characterProvider:terminal.getCharacter) }
        }
        for value in ["first","second","third"] {
            let before = screen(terminal.buffer)
            terminal.feed(text:"\u{1b}[?2026h")
            #expect(screen(terminal.displayBuffer) == before)
            terminal.feed(text:"\u{1b}[H\u{1b}[2K\(value)\u{1b}[3;1Hmore wrapped content\r\n")
            #expect(screen(terminal.displayBuffer) == before)
            terminal.feed(text:"\u{1b}[?2026l")
            #expect(screen(terminal.displayBuffer) == screen(terminal.buffer))
        }
    }

    @Test func rowSnapshotsReuseUnchangedContentAndRemainImmutable() {
        let line = BufferLine(cols:12)
        line[0] = CharData(attribute:.empty,code:65,size:1)
        let first = line.snapshot()
        #expect(first === line.snapshot())
        line[0] = CharData(attribute:.empty,code:66,size:1)
        let second = line.snapshot()
        #expect(first !== second)
        #expect(first[0].code == 65 && second[0].code == 66)
        line.clear(with:.empty)
        #expect(second[0].code == 66 && line.snapshot()[0].code != 66)
    }

    @Test(arguments:["","\u{1b}[?7l","\u{1b}[4h","\u{1b}[?69h\u{1b}[3;18s","\u{1b}#6"])
    func bulkASCIIAgreesWithCharacterInsertion(mode: String) {
        let (fast,fd) = TerminalTestHarness.makeTerminal(cols:24,rows:6,scrollback:30)
        let (slow,sd) = TerminalTestHarness.makeTerminal(cols:24,rows:6,scrollback:30)
        _ = (fd,sd)
        fast.feed(text:mode); slow.feed(text:mode)
        // The UK DEC map changes only '#', which this corpus does not print.
        // It exercises established per-character insertion without a test flag.
        slow.feed(text:"\u{1b}(A")
        let text = (0..<80).map { "\u{1b}[38;2;\($0);60;90mrow \($0) abcdefghijklmnopqrstuvwxyz 界e\u{301}👩‍💻\r\n" }.joined()
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count,offset+1+(offset*17)%93)
            fast.feed(buffer:bytes[offset..<end]); slow.feed(buffer:bytes[offset..<end])
            offset = end
        }
        #expect(fast.exportPlainText() == slow.exportPlainText())
        #expect(fast.buffer.x == slow.buffer.x && fast.buffer.y == slow.buffer.y && fast.buffer.yBase == slow.buffer.yBase)
        #expect(fast.buffer.lines.count == slow.buffer.lines.count)
        for row in 0..<fast.buffer.lines.count {
            for col in 0..<fast.cols {
                let a = fast.buffer.lines[row][col],b = slow.buffer.lines[row][col]
                #expect(fast.getCharacter(for:a) == slow.getCharacter(for:b))
                #expect(a.attribute == b.attribute && a.width == b.width)
            }
        }
    }
    func text(_ view: TerminalView) -> String {
        view.buildAttributedString(row:0,line:view.getTerminal().buffer.lines[0],cols:12).segments.map { $0.attributedString.string }.joined()
    }
    @Test func mixedWidthTextKeepsOneShapingContextAndExactCellMappings() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        view.feed(text:"a界e\u{301}👩‍💻z")
        let info = view.buildAttributedString(row:0,line:view.getTerminal().buffer.lines[0],cols:7)
        #expect(info.segments.count == 1)
        let segment = try #require(info.segments.first)
        #expect(segment.attributedString.string == "a界e\u{301}👩‍💻z")
        #expect(segment.utf16Columns == [0,1,3,3,4,4,4,4,4,6])
        #expect(segment.utf16Widths == [1,2,1,1,2,2,2,2,2,1])
        #expect(segment.columnSpan == 7)
        #expect(segment.runs.allSatisfy { $0.glyphs.count == $0.positions.count && $0.startColumn >= 0 && $0.endColumn <= 7 })
    }
    @Test func cachedTextChangesAfterEditingAndErasing() {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        view.feed(text:"abc def"); #expect(text(view).hasPrefix("abc def"))
        view.feed(text:"\rX\u{1b}[2P"); #expect(text(view).hasPrefix("X def"))
        view.feed(text:"\r\u{1b}[2@YZ"); #expect(text(view).hasPrefix("YZX def"))
        view.feed(text:"\r\u{1b}[2K"); #expect(text(view).trimmingCharacters(in:.whitespaces).isEmpty)
    }
    @Test func cachedRowsFollowPaletteSelectionAndFontChanges() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        view.feed(text:"\u{1b}[31mhello")
        func info() -> ViewLineInfo { view.buildAttributedString(row:0,line:view.getTerminal().buffer.lines[0],cols:5) }
        let original = try #require(info().segments.first?.attributedString.attributes(at:0,effectiveRange:nil)[.foregroundColor] as? NSColor)
        view.feed(text:"\u{1b}]4;1;rgb:00/ff/00\u{7}")
        let recolored = try #require(info().segments.first?.attributedString.attributes(at:0,effectiveRange:nil)[.foregroundColor] as? NSColor)
        #expect(original != recolored)
        view.selection.setSoftStart(bufferPosition:Position(col:0,row:0));view.selection.dragExtend(bufferPosition:Position(col:3,row:0))
        #expect(info().segments.first?.attributedString.attribute(.selectionBackgroundColor,at:0,effectiveRange:nil) != nil)
        view.selectedTextBackgroundColor = .magenta
        #expect(info().segments.first?.attributedString.attribute(.selectionBackgroundColor,at:0,effectiveRange:nil) as? NSColor == .magenta)
        view.font = .monospacedSystemFont(ofSize:22,weight:.regular)
        let font = info().segments.first?.attributedString.attribute(.font,at:0,effectiveRange:nil) as? NSFont
        #expect(font?.pointSize == 22)
    }
}
#endif

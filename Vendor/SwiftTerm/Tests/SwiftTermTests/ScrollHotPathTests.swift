import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct ScrollHotPathTests {
    private func seed(_ buffer: Buffer) {
        for index in 0..<buffer.rows {
            buffer.lines[index].writeASCII(Array(repeating:UInt8(65+index),count:buffer.cols)[...],at:0,attribute:.empty)
        }
    }

    private func firstCodes(_ terminal: Terminal) -> [Int32] {
        let buffer = terminal.buffer
        return (0..<buffer.rows).map { buffer.lines[buffer.yBase+$0][0].code }
    }

    private func expectBlank(_ line: BufferLine,background: Attribute.Color,isWrapped: Bool) {
        #expect(line.isWrapped == isWrapped && line.renderMode == .single && line.images == nil)
        for cell in line.getData() {
            #expect(cell.code == 0 && cell.width == 1 && !cell.hasPayload && cell.unused == 0)
            #expect(cell.attribute.bg == background && cell.attribute.fg == CharData.defaultAttr.fg && cell.attribute.style == CharData.defaultAttr.style)
        }
    }

    @Test func fullAlternateRingRecyclesWithoutPreparingTemplateAndPreservesSnapshots() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:8,rows:3,scrollback:4);_ = delegate
        terminal.feed(text:"\u{1b}[?1049h\u{1b}[48;5;6m")
        // Tiny initial viewports can retain extra resize capacity. Exercise
        // the full no-history ring used after normal viewport setup.
        terminal.altBuffer.changeHistorySize(nil)
        let buffer = terminal.buffer;seed(buffer)
        let first = buffer.lines[0]
        first.renderMode = .doubleWidth;first.isWrapped = true
        var cell = first[0];cell.setPayload(atom:TinyAtom.lookup(value:"https://scroll.example")!);cell.unused = 19;first[0] = cell
        buffer.attachImage(CompactBufferLineTests.Image(),toLineAt:0)
        let snapshot = first.snapshot(),revision = first.renderRevision,template = terminal.blankLine
        terminal.clearUpdateRange();terminal.scroll(isWrapped:true)
        #expect(firstCodes(terminal) == [66,67,0])
        #expect(terminal.blankLine === template && terminal.blankLine.count == 0)
        expectBlank(buffer.lines[2],background:.ansi256(code:6),isWrapped:true)
        #expect(buffer.lines[2].renderRevision > revision && !buffer.hasAnyImages)
        #expect(snapshot[0].code == 65 && snapshot[0].hasPayload && snapshot[0].unused == 19)
        #expect(snapshot.images?.count == 1 && snapshot.isWrapped && snapshot.renderMode == .doubleWidth)
        #expect(terminal.refreshStart == 0 && terminal.refreshEnd == 2)
        #expect(terminal.scrollInvariantRefreshStart == 0 && terminal.scrollInvariantRefreshEnd == 2)
    }

    @Test func growingHistoryCreatesTemplatesLazilyAndFullHistoryUsesCurrentEraseColor() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:8,rows:3,scrollback:2);_ = delegate
        seed(terminal.buffer)
        terminal.feed(text:"\u{1b}[48;5;3m");terminal.scroll(isWrapped:true)
        #expect(terminal.buffer.lines.count == 4 && terminal.buffer.yBase == 1 && terminal.buffer.yDisp == 1)
        expectBlank(terminal.buffer.lines[3],background:.ansi256(code:3),isWrapped:true)
        terminal.feed(text:"\u{1b}[48;5;4m");terminal.scroll()
        #expect(terminal.buffer.lines.count == 5 && terminal.buffer.yBase == 2 && terminal.buffer.yDisp == 2)
        expectBlank(terminal.buffer.lines[4],background:.ansi256(code:4),isWrapped:false)
        let template = terminal.blankLine,linesTop = terminal.buffer.linesTop
        terminal.userScrolling = true;terminal.buffer.yDisp = 1
        terminal.feed(text:"\u{1b}[48;5;5m");terminal.clearUpdateRange();terminal.scroll(isWrapped:true)
        #expect(terminal.blankLine === template && terminal.blankLine[0].attribute.bg == .ansi256(code:4))
        #expect(terminal.buffer.yBase == 2 && terminal.buffer.yDisp == 0 && terminal.buffer.linesTop == linesTop+1)
        expectBlank(terminal.buffer.lines[4],background:.ansi256(code:5),isWrapped:true)
        #expect(terminal.refreshStart == 0 && terminal.refreshEnd == 2)
        #expect(terminal.scrollInvariantRefreshStart == Int.max && terminal.scrollInvariantRefreshEnd == -1)
    }

    @Test(arguments:[0,1])
    func partialHeightRegionsKeepOutsideRowsAndCopiedMetadata(top: Int) {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:8,rows:5);_ = delegate
        terminal.feed(text:"\u{1b}[?1049h\u{1b}[48;5;6m")
        terminal.altBuffer.changeHistorySize(nil)
        let buffer = terminal.buffer;seed(buffer)
        buffer.scrollTop = top;buffer.scrollBottom = 3
        buffer.lines[2].renderMode = .doubleWidth;buffer.lines[2].isWrapped = true
        terminal.scroll()
        #expect(firstCodes(terminal) == (top == 0 ? [66,67,68,0,69] : [65,67,68,0,69]))
        let moved = buffer.lines[1]
        #expect(moved.renderMode == .doubleWidth && moved.isWrapped)
        expectBlank(buffer.lines[3],background:.ansi256(code:6),isWrapped:false)
        #expect(terminal.blankLine.count == 8)
    }

    @Test func partialColumnsSkipTemplateAndKeepOutsideCells() {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:8,rows:5);_ = delegate
        terminal.feed(text:"\u{1b}[?1049h\u{1b}[?69h\u{1b}[3;6s\u{1b}[2;4r\u{1b}[48;5;7m")
        let buffer = terminal.buffer;seed(buffer)
        for index in 1...3 {
            buffer.lines[index].renderMode = .doubleWidth;buffer.lines[index].isWrapped = true
            buffer.attachImage(CompactBufferLineTests.Image(),toLineAt:index)
        }
        terminal.scroll(isWrapped:true)
        #expect(terminal.blankLine.count == 0 && !buffer.hasAnyImages)
        #expect(buffer.lines[0].translateToString() == "AAAAAAAA")
        #expect(buffer.lines[1].translateToString() == "BBCCCCBB")
        #expect(buffer.lines[2].translateToString() == "CCDDDDCC")
        #expect(buffer.lines[4].translateToString() == "EEEEEEEE")
        for index in 1...3 { #expect(buffer.lines[index].renderMode == .single && !buffer.lines[index].isWrapped) }
        for column in 0..<8 {
            let cell = buffer.lines[3][column]
            if (2...5).contains(column) { #expect(cell.code == 0 && cell.attribute.bg == .ansi256(code:7)) }
            else { #expect(cell.code == 68 && cell.attribute == .empty) }
        }
    }

    @Test(arguments:[false,true])
    func rangeUnionMatchesOriginalEndpointOperations(alternate: Bool) {
        let (terminal,delegate) = TerminalTestHarness.makeTerminal(cols:8,rows:5,scrollback:2);_ = delegate
        let (reference,rd) = TerminalTestHarness.makeTerminal(cols:8,rows:5,scrollback:2);_ = rd
        if alternate {
            terminal.feed(text:"\u{1b}[?1049h");reference.feed(text:"\u{1b}[?1049h")
            terminal.altBuffer.changeHistorySize(nil);reference.altBuffer.changeHistorySize(nil)
        }
        for _ in 0..<4 { terminal.scroll();reference.scroll() }
        for initial in [(Int.max,-1,Int.max,-1),(1,2,8,10),(-3,9,-5,14)] {
            terminal.refreshStart = initial.0;terminal.refreshEnd = initial.1
            terminal.scrollInvariantRefreshStart = initial.2;terminal.scrollInvariantRefreshEnd = initial.3
            reference.refreshStart = initial.0;reference.refreshEnd = initial.1
            reference.scrollInvariantRefreshStart = initial.2;reference.scrollInvariantRefreshEnd = initial.3
            terminal.scroll()
            reference.updateRange(reference.buffer.scrollTop,scrolling:true)
            reference.updateRange(reference.buffer.scrollBottom,scrolling:true)
            if !reference.buffer.hasScrollback {
                reference.updateRange(startLine:reference.buffer.scrollTop,endLine:reference.buffer.scrollBottom)
            }
            #expect(terminal.refreshStart == reference.refreshStart && terminal.refreshEnd == reference.refreshEnd)
            #expect(terminal.scrollInvariantRefreshStart == reference.scrollInvariantRefreshStart && terminal.scrollInvariantRefreshEnd == reference.scrollInvariantRefreshEnd)
        }
    }

    @Test func scrollCallbackCanChangeEraseStyleResizeAndScrollAgain() {
        let delegate = ScrollHotPathDelegate()
        let terminal = Terminal(delegate:delegate,options:TerminalOptions(cols:8,rows:3,scrollback:0))
        terminal.feed(text:"\u{1b}[?1049h\u{1b}[48;5;3m")
        delegate.action = { source in
            source.feed(text:"\u{1b}[48;5;7m")
            source.resize(cols:10,rows:4)
            source.scroll(isWrapped:true)
        }
        terminal.scroll()
        #expect(delegate.backgrounds == [.ansi256(code:3),.ansi256(code:7)])
        #expect(terminal.cols == 10 && terminal.rows == 4)
        expectBlank(terminal.buffer.lines[3],background:.ansi256(code:7),isWrapped:true)
    }
}

private final class ScrollHotPathDelegate: TerminalDelegate {
    var action: ((Terminal) -> Void)?
    var backgrounds: [Attribute.Color] = []
    func showCursor(source: Terminal) {}
    func hideCursor(source: Terminal) {}
    func setTerminalTitle(source: Terminal,title: String) {}
    func setTerminalIconTitle(source: Terminal,title: String) {}
    func windowCommand(source: Terminal,command: Terminal.WindowManipulationCommand) -> [UInt8]? { nil }
    func sizeChanged(source: Terminal) {}
    func scrolled(source: Terminal,yDisp: Int) {
        backgrounds.append(source.buffer.lines[source.buffer.yBase+source.buffer.scrollBottom][0].attribute.bg)
        let next = action;action = nil;next?(source)
    }
    func linefeed(source: Terminal) {}
    func bufferActivated(source: Terminal) {}
    func bell(source: Terminal) {}
    func send(source: Terminal,data: ArraySlice<UInt8>) {}
}

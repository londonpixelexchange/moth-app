//
//  HistoryTests.swift
//  SwiftTerm
//
//  Created for testing the dynamic history size change API
//

import Testing
@testable import SwiftTerm

final class HistoryTests {
    
    class TestDelegate: TerminalDelegate {
        func showCursor(source: Terminal) {}
        func hideCursor(source: Terminal) {}
        func setTerminalTitle(source: Terminal, title: String) {}
        func setTerminalIconTitle(source: Terminal, title: String) {}
        func windowCommand(source: Terminal, command: Terminal.WindowManipulationCommand) -> [UInt8]? { return nil }
        func sizeChanged(source: Terminal) {}
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
        func scrolled(source: Terminal, yDisp: Int) {}
        func linefeed(source: Terminal) {}
        func bufferActivated(source: Terminal) {}
        func bell(source: Terminal) {}
    }
    
    private struct Image: TerminalImage {
        var pixelWidth = 10
        var pixelHeight = 10
        var col = 0
    }

    // Observe eviction without passing a row reference to the assertion machinery.
    private final class RowLifetime {
        private weak var row: BufferLine?
        init(_ row: BufferLine) { self.row = row }
        var released: Bool { row == nil }
    }

    @Test func eraseHistoryReleasesRowsAndPreservesScreen() {
        let delegate = TestDelegate()
        let t = Terminal(delegate: delegate, options: TerminalOptions(cols: 20, rows: 4, scrollback: 8))
        for _ in 0..<4 {
            t.feed(text: String(repeating: "row\r\n", count: 17) + "visible")
            let lines = t.buffer.lines
            let discarded = RowLifetime(lines[0])
            let retained = lines[8]
            t.buffer.attachImage(Image(), toLineAt: 0)
            t.buffer.attachImage(Image(), toLineAt: 7)
            t.buffer.attachImage(Image(), toLineAt: 8)
            t.feed(text: "\u{1b}[3J")
            #expect(discarded.released)
            #expect(lines.count == 4)
            #expect(lines[0] === retained)
            #expect(lines.getStartIndex() < lines.maxLength)
            #expect(t.buffer.hasAnyImages)
            t.buffer.clearImagesFromLine(at: 0)
            #expect(!t.buffer.hasAnyImages)
            #expect(t.find("visible").matches.count == 1)
        }
    }

    @Test func shrinkingGrowingHistoryReleasesEvictedImages() {
        let delegate = TestDelegate()
        let t = Terminal(delegate: delegate, options: TerminalOptions(cols: 20, rows: 4, scrollback: 8))
        t.growsHistory = true
        t.feed(text: String(repeating: "row\r\n", count: 512))
        let discarded = RowLifetime(t.buffer.lines[0])
        t.buffer.attachImage(Image(), toLineAt: 0)
        t.growsHistory = false
        t.changeHistorySize(10)
        #expect(discarded.released)
        #expect(!t.buffer.hasAnyImages)
        #expect(t.buffer.lines.count == 14)
    }

    @Test func testChangeHistorySize() {
        let delegate = TestDelegate()
        let options = TerminalOptions(scrollback: 100)
        let terminal = Terminal(delegate: delegate, options: options)
        
        // Test initial scrollback
        #expect(terminal.buffer.scrollback == 100)
        #expect(terminal.buffer.hasScrollback)
        
        // Test increasing history size
        terminal.changeHistorySize(500)
        #expect(terminal.buffer.scrollback == 500)
        #expect(terminal.buffer.hasScrollback)
        #expect(terminal.options.scrollback == 500)
        
        // Test decreasing history size
        terminal.changeHistorySize(50)
        #expect(terminal.buffer.scrollback == 50)
        #expect(terminal.buffer.hasScrollback)
        #expect(terminal.options.scrollback == 50)
        
        // Test disabling scrollback
        terminal.changeHistorySize(nil)
        #expect(terminal.buffer.scrollback == nil)
        #expect(!terminal.buffer.hasScrollback)
        #expect(terminal.options.scrollback == 0)
        
        // Test re-enabling scrollback
        terminal.changeHistorySize(1000)
        #expect(terminal.buffer.scrollback == 1000)
        #expect(terminal.buffer.hasScrollback)
        #expect(terminal.options.scrollback == 1000)
    }
    
    @Test func linksFollowPrintedCellsWhenRowsScrollAndHistoryIsCleared() {
        let delegate = TestDelegate()
        for history in [0, 3] {
            let t = Terminal(delegate: delegate, options: TerminalOptions(cols: 12, rows: 3, scrollback: history))
            t.feed(text: String(repeating: "old\r\n", count: 10))
            t.feed(text: "A\u{1b}]8;;https://example.org\u{7}B\r\nC\u{1b}[3J")
            t.feed(text: "D\u{1b}]8;;\u{7}E")
            let lines = t.buffer.lines
            #expect(!lines[1][0].hasPayload && lines[1][1].hasPayload)
            #expect(!lines[1][2].hasPayload)
            #expect(lines[2][0].hasPayload && lines[2][1].hasPayload && !lines[2][2].hasPayload)
        }
    }

    @Test func cursorMovesDoNotTurnUnrelatedTextIntoLinks() {
        let delegate = TestDelegate()
        let t = Terminal(delegate: delegate, options: TerminalOptions(cols: 20, rows: 4))
        t.feed(text: "123456789\r\u{1b}]8;;https://example.org\u{7}A\u{1b}[6G\u{1b}[32m界\u{1b}]8;;\u{7}")
        let row = t.buffer.lines[0]
        #expect((0..<9).filter { row[$0].hasPayload } == [0, 5, 6])
        t.feed(text: "\u{1b}]8;;https://example.org\u{7}B\u{1b}[?1049h\rALT\u{1b}]8;;\u{7}")
        #expect(!t.buffer.lines[0][0].hasPayload)
        t.feed(text: "\u{1b}[?1049l")
        #expect(t.buffer.lines[0][7].hasPayload)
    }

    @Test func fragmentedLinksKeepParametersAndStopAtEmptyURI() {
        let delegate = TestDelegate()
        let target = "id=test;https://example.org/café"
        let start = "\u{1b}]8;" + target + "\u{1b}\\"
        let end = "\u{1b}]8;id=test;\u{1b}\\"
        let bytes = Array((start + String(repeating: "\u{1b}[32mABC界\r\n", count: 60) + "X" + end + "Y").utf8)
        for chunk in [1, 7, bytes.count] {
            let t = Terminal(delegate: delegate, options: TerminalOptions(cols: 12, rows: 4, scrollback: 4))
            _ = t.beginCoalescingOutputCallbacks()
            for offset in stride(from: 0, to: bytes.count, by: chunk) {
                t.feed(buffer: bytes[offset..<min(bytes.count, offset + chunk)])
            }
            t.endCoalescingOutputCallbacks()
            for index in 0..<8 {
                let row = t.buffer.lines[index]
                let length = index == 7 ? 1 : 5
                #expect((0..<length).allSatisfy { row[$0].getPayload() as? String == target })
                #expect((length..<12).allSatisfy { !row[$0].hasPayload })
            }
        }
    }

    @Test func overwritingLinkedTextAndResettingClearsTargets() {
        let delegate = TestDelegate()
        let t = Terminal(delegate: delegate, options: TerminalOptions(cols: 20, rows: 4))
        let start = "\u{1b}]8;;https://example.org\u{7}"
        t.feed(text: start + "12345678\u{1b}]8;;\u{7}\rplain")
        let row = t.buffer.lines[0]
        #expect((0..<8).filter { row[$0].hasPayload } == [5, 6, 7])
        t.feed(text: start + "A")
        t.resetFromHost()
        t.feed(text: "fresh")
        #expect((0..<5).allSatisfy { !t.buffer.lines[0][$0].hasPayload })
    }

    private func link(_ target: String) -> String {
        "\u{1b}]8;;" + target + "\u{7}X\u{1b}]8;;\u{7}"
    }

    @Test func collectingLinksIsLocalToOneTerminal() {
        let delegate = TestDelegate()
        let first = Terminal(delegate: delegate)
        let second = Terminal(delegate: delegate)
        first.feed(text: link("https://example.org/one"))
        second.feed(text: link("https://example.org/two"))
        let discarded = first.buffer.lines[0][0]
        first.feed(text: "\r-")
        first.garbageCollectPayload()
        #expect(discarded.getPayload() == nil)
        #expect(second.buffer.lines[0][0].getPayload() as? String == ";https://example.org/two")
    }

    @Test func linkLifetimeIncludesHistoryCopies() throws {
        let delegate = TestDelegate()
        var restore: (() -> Terminal)?
        let cell: CharData
        do {
            let t = Terminal(delegate: delegate)
            t.feed(text: link("https://example.org/one"))
            cell = t.buffer.lines[0][0]
            restore = try #require(t.historyCheckpoint())
            t.resetFromHost()
        }
        do {
            let replay = try #require(restore?())
            restore = nil
            #expect(replay.buffer.lines[0][0].getPayload() as? String == ";https://example.org/one")
            replay.resetFromHost()
        }
        #expect(cell.getPayload() == nil)
    }

    @Test func linksReuseOnlyIdenticalUTF8Targets() {
        let delegate = TestDelegate()
        let t = Terminal(delegate: delegate)
        let one = "https://example.org/é"
        let two = "https://example.org/e\u{301}"
        t.feed(text: link(one) + link(one) + link(two))
        let row = t.buffer.lines[0]
        #expect(row[0].payload.code == row[1].payload.code)
        #expect(row[0].payload.code != row[2].payload.code)
        #expect((row[2].getPayload() as? String)?.utf8.elementsEqual((";" + two).utf8) == true)
    }

    @Test func oversizedLinkCannotInheritPreviousTarget() {
        let delegate = TestDelegate()
        let t = Terminal(delegate: delegate)
        t.feed(text: "\u{1b}]8;;https://example.org/old\u{7}A\u{1b}]8;;https://example.org/")
        t.feed(text: String(repeating: "a", count: 16384))
        t.feed(text: "\u{7}B" + link("https://example.org/next"))
        let row = t.buffer.lines[0]
        #expect(row[0].hasPayload && !row[1].hasPayload && row[2].hasPayload)
    }

    @Test func linkBudgetPreservesExistingTargetsAndRecoversAfterCollection() {
        let delegate = TestDelegate()
        let t = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 6))
        for index in 0..<256 {
            let prefix = "https://example.org/\(index)/"
            let suffix = String(repeating: "a", count: Terminal.maximumHyperlinkBytes - 1 - prefix.utf8.count)
            t.feed(text: link(prefix + suffix))
        }
        let first = t.buffer.lines[0][0]
        #expect(first.getPayload() != nil)
        t.feed(text: link("https://example.org/full"))
        #expect(!t.buffer.lines[3][16].hasPayload)
        t.feed(text: "\u{1b}[2J\u{1b}[H")
        t.garbageCollectPayload()
        t.feed(text: link("https://example.org/next"))
        #expect(first.getPayload() == nil)
        #expect(t.buffer.lines[0][0].getPayload() as? String == ";https://example.org/next")
    }

    @Test func collectionKeepsFrozenScreenAndOpenLink() {
        let delegate = TestDelegate()
        let t = Terminal(delegate: delegate)
        t.feed(text: link("https://example.org/frozen") + "\u{1b}[?2026h\r-")
        let frozen = t.displayBuffer.lines[0][0]
        t.feed(text: "\u{1b}]8;;https://example.org/open\u{7}Y\r\u{1b}[2K")
        t.garbageCollectPayload()
        #expect(frozen.getPayload() as? String == ";https://example.org/frozen")
        t.feed(text: "Z\u{1b}]8;;\u{7}\u{1b}[?2026l")
        t.garbageCollectPayload()
        #expect(frozen.getPayload() == nil)
        #expect(t.buffer.lines[0][0].getPayload() as? String == ";https://example.org/open")
    }

    @Test func linkEndsBeforeCursorInScrollback() {
        let delegate = TestDelegate()
        let term = Terminal(delegate: delegate, options: TerminalOptions(cols: 30, rows: 5, scrollback: 50))
        term.feed(text: String(repeating: "line\r\n", count: 10))
        term.feed(text: "\u{1b}]8;;https://example.org\u{7}X\u{1b}]8;;\u{7}")
        let line = term.buffer.lines[term.buffer.yBase + term.buffer.y]
        #expect(line[0].getPayload() as? String == ";https://example.org")
        #expect(!line[1].hasPayload)
    }

    @Test func sixSessionsKeepIndependentHistoryAcrossResizeAndLimitChanges() {
        let delegate = TestDelegate()
        let sessions = (0..<6).map { index in
            let terminal = Terminal(delegate:delegate,options:TerminalOptions(cols:80,rows:24,scrollback:10000))
            terminal.growsHistory = index.isMultiple(of:2)
            terminal.feed(text:"session-\(index)\r\n")
            return terminal
        }
        let block = String(repeating:"0123456789abcdef\r\n",count:1000)
        for _ in 0..<12 {
            for terminal in sessions { terminal.feed(text:block) }
        }
        for (index, terminal) in sessions.enumerated() {
            #expect(terminal.historyRows == (index.isMultiple(of:2) ? 12002 : 10024))
            terminal.resize(cols:44,rows:21)
            if terminal.growsHistory {
                #expect(terminal.buffer.translateBufferLineToString(lineIndex:0,trimRight:true) == "session-\(index)")
            }
            terminal.growsHistory = false
            terminal.changeHistorySize(500)
            #expect(terminal.historyRows == 521)
        }
    }

    @Test func growingHistorySurvivesReflowAndCanBeLimitedAgain() {
        let delegate = TestDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 24, scrollback: 50))
        terminal.growsHistory = true
        terminal.feed(text: "START\r\n" + String(repeating: "1234567890abcdef\r\n", count: 1000))
        #expect(terminal.historyRows == 1002)
        terminal.resize(cols: 10, rows: 12)
        #expect(terminal.historyRows > 2000)
        #expect(terminal.buffer.translateBufferLineToString(lineIndex: 0, trimRight: true) == "START")
        terminal.growsHistory = false
        terminal.changeHistorySize(50)
        #expect(terminal.historyRows == 62)
    }

    @Test func testHistorySizeBufferLength() {
        let delegate = TestDelegate()
        let options = TerminalOptions(cols: 80, rows: 25, scrollback: 100)
        let terminal = Terminal(delegate: delegate, options: options)
        
        let initialMaxLength = terminal.buffer.lines.maxLength
        #expect(initialMaxLength == 125) // 25 rows + 100 scrollback
        
        // Increase history size
        terminal.changeHistorySize(200)
        #expect(terminal.buffer.lines.maxLength == 225) // 25 rows + 200 scrollback
        
        // Decrease history size
        terminal.changeHistorySize(50)
        #expect(terminal.buffer.lines.maxLength == 75) // 25 rows + 50 scrollback
        
        // Disable scrollback
        terminal.changeHistorySize(nil)
        #expect(terminal.buffer.lines.maxLength == 25) // 25 rows only
    }
}

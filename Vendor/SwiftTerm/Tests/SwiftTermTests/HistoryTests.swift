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

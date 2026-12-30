//
//  File.swift
//  
//
//  Created by Miguel de Icaza on 4/29/20.
//

import Foundation
import Testing

@testable import SwiftTerm

final class SelectionTests: TerminalDelegate {
    @Test func touchTokensAcrossRows() {
        for token in ["~/src/界/file.swift", "/var/log/app.log", "../bin/tool", "192.0.2.1:22",
                      "2001:db8::1", "https://example.org/a(b)?x=1&y=2"] {
            let term = Terminal(delegate:self,options:TerminalOptions(cols:12,rows:6))
            term.feed(text:"界 (\(token)),")
            let selection = SelectionService(terminal:term)
            selection.selectDisplayWord(at:Position(col:6,row:0))
            #expect(selection.getSelectedText() == token)
            if token.count > 10 {
                selection.selectDisplayWord(at:Position(col:1,row:1))
                #expect(selection.getSelectedText() == token)
            }
        }
    }

    @Test func quotedPathsPreserveSpacesAndLiteralPunctuation() {
        for quote in ["\"", "'"] {
            let term = Terminal(delegate:self,options:TerminalOptions(cols:12,rows:6))
            let path = "/tmp/My File/界!"
            term.feed(text:"cd \(quote)\(path)\(quote)")
            let selection = SelectionService(terminal:term)
            selection.selectDisplayWord(at:Position(col:2,row:1))
            #expect(selection.getSelectedText() == path)
        }
    }

    @Test func touchCommandBlockRequiresBothPrompts() {
        let term = Terminal(delegate:self,options:TerminalOptions(cols:24,rows:6))
        let prompt = "\u{1b}]133;A\u{7}"
        term.feed(text:"old\r\n\(prompt)$ ls\r\nfile\r\n\(prompt)$ next\r\noutput")
        let selection = SelectionService(terminal:term)
        selection.selectDisplayBlock(at:2)
        #expect(selection.getSelectedText() == "$ ls\nfile")
        selection.selectDisplayBlock(at:4)
        #expect(selection.getSelectedText() == "output")
    }

    @Test func doubleWidthSelectionEndsAtVisibleEdge() {
        let term = Terminal(delegate:self,options:TerminalOptions(cols:12,rows:4))
        term.feed(text:"\u{1b}<\u{1b}#6abcdef")
        let selection = SelectionService(terminal:term)
        selection.selectDisplayRows(from:0,through:0)
        #expect(selection.end.col == 6)
        #expect(selection.getSelectedText() == "abcdef")
    }

    @Test func touchSelectionUsesStoredRowsAndIncludesLastColumn() {
        let term = Terminal(delegate:self,options:TerminalOptions(cols:12,rows:4))
        term.feed(text:"abc.12345678\r\nhello world!\r\nline three\r\nline four\r\nline five")
        let selection = SelectionService(terminal:term)
        selection.selectDisplayRows(from:0,through:0)
        #expect(selection.getSelectedText() == "abc.12345678")
        selection.selectDisplayWord(at:Position(col:3,row:0))
        #expect(selection.getSelectedText() == "abc.12345678")
        selection.selectDisplayWord(at:Position(col:11,row:1))
        #expect(selection.getSelectedText() == "!")
        selection.selectDisplayWord(at:Position(col:2,row:1))
        #expect(selection.getSelectedText() == "hello")
        selection.selectDisplayRows(from:0,through:term.displayBuffer.lines.count-1)
        #expect(selection.getSelectedText() == "abc.12345678\nhello world!\nline three\nline four\nline five")
    }

    func send(source: Terminal, data: ArraySlice<UInt8>) {
        print ("here")
    }
    
    @Test(arguments: [false, true])
    func copyingWrappedTextAfterScrollbackPreservesLogicalLines(reversed: Bool) {
        let terminal = Terminal(delegate: self, options: TerminalOptions(cols: 20, rows: 8))
        terminal.feed(text: String(repeating: "history\r\n", count: 30))
        let base = terminal.buffer.yBase
        #expect(base > 0)
        let historyWraps = (0..<base).map { terminal.buffer.lines[$0].isWrapped }
        let text = "This is one long line that wraps across several terminal rows."
        // Redrawing above the bottom row exercises wrapping into existing screen rows.
        terminal.feed(text: "\u{1b}[1;1H\u{1b}[J"+text+"\r\nnext line")
        let cursor = terminal.getCursorLocation()
        let start = Position(col: 0, row: base)
        let end = Position(col: cursor.x, row: base+cursor.y)
        let selection = SelectionService(terminal: terminal)
        selection.setSoftStart(bufferPosition: reversed ? end : start)
        selection.dragExtend(bufferPosition: reversed ? start : end)
        #expect(selection.getSelectedText() == text+"\nnext line")
        #expect((0..<base).map { terminal.buffer.lines[$0].isWrapped } == historyWraps)
    }

    @Test func testDoesNotCrashWhenSelectingWordOrExpressionOutsideColumnRange() {
        let terminal = Terminal(delegate: self, options: TerminalOptions (cols: 10, rows: 10))
        let selection = SelectionService(terminal: terminal)
        terminal.feed (text: "1234567890")
        
        // depending on the size of terminal view, there might be a space near the margin where the user
        // clicks which might result in a col or row outside the bounds of terminal,
        selection.selectWordOrExpression(at: Position(col: -1, row: 0), in: terminal.buffer)
        selection.selectWordOrExpression(at: Position(col: 11, row: 0), in: terminal.buffer)
    }
    
    @Test func testDoesNotCrashWhenSelectingWordOrExpressionOutsideRowRange() {
        let terminal = Terminal(delegate: self, options: TerminalOptions (cols: 10, rows: 10))
        let selection = SelectionService(terminal: terminal)
        terminal.feed (text: "1234567890")

        // depending on the size of terminal view, there might be a space near the margin where the user
        // clicks which might result in a col or row outside the bounds of terminal,
        selection.selectWordOrExpression(at: Position (col: 0, row: -1), in: terminal.buffer)

    }

    @Test func testSelectWordOrExpressionSelectsWord() {
        let terminal = Terminal(delegate: self, options: TerminalOptions(cols: 20, rows: 1))
        let selection = SelectionService(terminal: terminal)
        terminal.feed(text: "hello world")

        selection.selectWordOrExpression(at: Position(col: 1, row: 0), in: terminal.buffer)

        #expect(selection.getSelectedText() == "hello")
    }

    @Test(arguments: ["1.2.3.4", "192.168.100.200", "host.example.org", "file_name-v2.txt"])
    func doubleClickSelectsWholeTokenAtEveryCharacter(token: String) {
        let terminal = Terminal(delegate: self, options: TerminalOptions(cols: 80, rows: 2))
        let selection = SelectionService(terminal: terminal)
        let prefix = "before "
        terminal.feed(text: prefix+token+" after")
        for column in prefix.count..<(prefix.count+token.count) {
            selection.selectWordOrExpression(at: Position(col: column,row: 0),in: terminal.buffer)
            #expect(selection.getSelectedText() == token, "Clicked column \(column)")
            #expect(selection.start.col == prefix.count)
            #expect(selection.end.col == prefix.count+token.count)
        }
    }

    @Test func wordDragExtendsThroughAnAddressSeparator() {
        let terminal = Terminal(delegate: self, options: TerminalOptions(cols: 30, rows: 2))
        let selection = SelectionService(terminal: terminal)
        terminal.feed(text: "1.2.3.4 5.6.7.8")
        selection.selectWordOrExpression(at: Position(col: 0,row: 0),in: terminal.buffer)
        selection.dragExtend(bufferPosition: Position(col: 9,row: 0))
        #expect(selection.getSelectedText() == "1.2.3.4 5.6.7.8")
    }

    @Test func testSelectWordOrExpressionSelectsBalancedParens() {
        let terminal = Terminal(delegate: self, options: TerminalOptions(cols: 20, rows: 1))
        let selection = SelectionService(terminal: terminal)
        terminal.feed(text: "(abc) def")

        selection.selectWordOrExpression(at: Position(col: 0, row: 0), in: terminal.buffer)
        #expect(selection.getSelectedText() == "(abc)")

        selection.selectWordOrExpression(at: Position(col: 4, row: 0), in: terminal.buffer)
        #expect(selection.getSelectedText() == "(abc)")
    }

#if os(macOS)
    // Test only on macOS due to differences in how frames are handled on mac and iOS
    @Test func testMouseHitCorrectWhenScrolled() {
        let view = TerminalView(frame: CGRect(origin: .zero, size: .init(width: 10, height: 10)))

        for _ in 0..<100 {
            view.terminal.feed (text: "12345")
        }

        // Scroll all the way down, check the bottom-left corner
        view.scrollTo(row: 100)
        #expect(view.calculateMouseHit(at: CGPoint(x: 0, y: 0)).grid.row == 100)

        // Scroll all the way back up, check the top-left corner
        view.scrollTo(row: 1)
        #expect(view.calculateMouseHit(at: CGPoint(x: 0, y: 10)).grid.row == 1)
    }
#endif
}

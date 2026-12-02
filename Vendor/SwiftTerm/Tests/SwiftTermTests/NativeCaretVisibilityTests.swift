#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct NativeCaretVisibilityTests {
    @Test func redrawVisibilityChangesAreDeferredWithinTheOutputBatch() {
        let view = TerminalView(frame:NSRect(x:0,y:0,width:800,height:480))
        view.coalesceOutputCallbacks = true
        let terminal = view.getTerminal(),caret = view.caretView!
        view.updateCursorPosition()
        for _ in 0..<100 {
            view.startDisplayUpdates()
            terminal.hideCursor()
            #expect(terminal.cursorHidden && caret.superview === view)
            terminal.showCursor()
            #expect(!terminal.cursorHidden && caret.superview === view)
            view.suspendDisplayUpdates();view.updateCursorPosition()
        }
        view.feed(text:"\u{1b}[?25l");view.updateCursorPosition()
        #expect(terminal.cursorHidden && caret.superview == nil)
        terminal.showCursor()
        #expect(caret.superview === view)
        terminal.hideCursor()
        #expect(caret.superview == nil)
        terminal.showCursor();view.updateCursorPosition()
        #expect(view.subviews.filter { $0 === caret }.count == 1)
        #expect(caret.hitTest(.zero) == nil)
    }
    @Test func hiddenOutputRestoresTheSameVisibleGeometryAndGlyph() {
        let view = TerminalView(frame:NSRect(x:0,y:0,width:800,height:480))
        let reference = TerminalView(frame:NSRect(x:0,y:0,width:800,height:480))
        view.resize(cols:40,rows:10);reference.resize(cols:40,rows:10)
        view.getTerminal().hideCursor()
        let text = "\u{1b}[3;6Hλ界\u{1b}[3;6H"
        view.feed(text:text);reference.feed(text:text)
        view.updateCursorPosition();reference.updateCursorPosition()
        view.getTerminal().showCursor()
        // Showing after hidden output must restore geometry before a paint.
        #expect(view.caretView.frame == reference.caretView.frame)
        view.updateCursorPosition()
        #expect(!view.caretView.isHidden && view.caretView.superview === view)
        #expect(view.caretView.frame == reference.caretView.frame)
        #expect(view.caretView.ctline != nil && reference.caretView.ctline != nil)
    }
    @Test func historyScrollingHidesAndRestoresTheAttachedCaret() {
        let view = TerminalView(frame:NSRect(x:0,y:0,width:800,height:480))
        view.resize(cols:40,rows:10)
        let terminal = view.getTerminal();terminal.changeHistorySize(1000)
        view.feed(text:String(repeating:"history line\r\n",count:100))
        view.updateCursorPosition();let expected = view.caretView.frame
        #expect(terminal.buffer.yBase > 0)
        terminal.buffer.yDisp = 0;view.updateCursorPosition()
        #expect(view.caretView.superview == nil)
        terminal.buffer.yDisp = terminal.buffer.yBase;view.updateCursorPosition()
        #expect(!view.caretView.isHidden && view.caretView.frame == expected)
    }
}
#endif

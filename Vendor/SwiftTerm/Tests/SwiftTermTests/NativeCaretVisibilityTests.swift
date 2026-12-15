#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct NativeCaretVisibilityTests {
    @Test func unchangedCursorReportsReuseTheVisibleGlyph() {
        let view = TerminalView(frame:NSRect(x:0,y:0,width:800,height:480))
        let terminal = view.getTerminal(),caret = view.caretView!
        view.coalesceOutputCallbacks = true
        view.feed(text:"X\r")
        view.updateDisplay()
        let glyph = caret.ctline,position = caret.frame
        #expect(glyph != nil && caret.superview === view)
        for _ in 0..<3 {
            view.feed(text:"\u{1b}[1;1H\u{1b}[6n")
            #expect(terminal.getUpdateRange() == nil)
            view.updateDisplay()
            #expect(caret.ctline === glyph && caret.frame == position)
        }
        view.feed(text:"λ\u{1b}[6n\r")
        view.updateDisplay()
        #expect(caret.ctline !== glyph && caret.frame == position)
    }

    @Test func caretReuseRequiresUnchangedTextAndPresentation() {
        let view = TerminalView(frame:NSRect(x:0,y:0,width:800,height:480))
        let terminal = view.getTerminal(),caret = view.caretView!
        view.feed(text:"X\r")
        view.updateDisplay()
        func checkRefresh(_ change: () -> Void) {
            let previous = caret.ctline
            change()
            terminal.clearUpdateRange()
            view.updateCursorPosition()
            #expect(caret.ctline != nil && caret.ctline !== previous)
        }
        checkRefresh { view.feed(text:"\u{1b}[1mX\r") }
        checkRefresh { view.feed(text:"界\r") }
        checkRefresh { view.feed(text:"\u{1b}[1;5Hא\r") }
        checkRefresh { view.resetCaches() }
        checkRefresh { view.font = NSFont.monospacedSystemFont(ofSize:view.font.pointSize+2,weight:.regular) }
        checkRefresh { view.nativeForegroundColor = .systemOrange }
        checkRefresh { view.caretColor = .systemGreen }
        checkRefresh { view.caretTextColor = .systemBlue }
        checkRefresh { caret.style = .steadyUnderline }
        checkRefresh { terminal.hideCursor(); terminal.showCursor() }
        checkRefresh { view.isComposing = true }
        checkRefresh { view.isComposing = false }
    }

    @Test func hiddenCaretDefersShapingUntilShown() {
        let view = TerminalView(frame:NSRect(x:0,y:0,width:800,height:480))
        let terminal = view.getTerminal()
        view.feed(text:"X\r")
        view.updateCursorPosition()
        let glyph = view.caretView.ctline
        #expect(glyph != nil)
        terminal.hideCursor()
        view.feed(text:"\u{1b}[2;5Hλ\u{1b}[2;5H")
        view.updateCursorPosition()
        let position = view.caretView.frame
        #expect(view.caretView.ctline === glyph)
        terminal.showCursor()
        #expect(view.caretView.superview === view)
        #expect(view.caretView.frame == position)
        #expect(view.caretView.ctline != nil && view.caretView.ctline !== glyph)
    }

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

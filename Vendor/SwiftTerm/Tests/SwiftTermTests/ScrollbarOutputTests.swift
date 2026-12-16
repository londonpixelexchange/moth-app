#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@Suite(.serialized)
@MainActor
struct ScrollbarOutputTests {
    @Test func growingWindowPastHistoryResumesFollowingOutput() throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 200))
        let terminal = view.getTerminal()
        let scrollbar = try scroller(view)
        view.feed(text: String(repeating: "row\r\n", count: terminal.rows + 3))
        view.scroll(toPosition: 0)
        #expect(terminal.buffer.yDisp < terminal.buffer.yBase)
        view.resize(cols: terminal.cols, rows: terminal.rows + 6)
        #expect(terminal.buffer.yBase == 0)
        #expect(!scrollbar.isEnabled)
        view.feed(text: String(repeating: "new\r\n", count: 15))
        #expect(terminal.buffer.yDisp == terminal.buffer.yBase)
        #expect(scrollbar.doubleValue == 1)
    }

    @Test(arguments: [false, true])
    func fullResetDiscardsBothScreensAndHomesCursor(fromHost: Bool) throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 200))
        view.coalesceOutputCallbacks = true
        view.notifyScrollChanges = false
        let terminal = view.getTerminal()
        let scrollbar = try scroller(view)
        view.feed(text: String(repeating: "shell\r\n", count: 60))
        view.feed(text: "\u{1b}c")
        #expect(!scrollbar.isEnabled)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        view.feed(text: "\u{1b}[?1049h\u{1b}[4;5HOLD")
        if fromHost {
            terminal.resetFromHost()
            view.feed(text: "")
        } else {
            view.feed(text: "\u{1b}c")
        }
        #expect(!terminal.isCurrentBufferAlternate)
        #expect(terminal.buffer.x == 0 && terminal.buffer.y == 0)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        view.feed(text: "\u{1b}[?1049h")
        #expect(terminal.find("OLD").matches.isEmpty)
    }

    @Test func shrinkingHistoryPreservesSavedCursorAndUpdatesScroller() throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 200))
        let terminal = view.getTerminal()
        let scrollbar = try scroller(view)
        view.feed(text: String(repeating: "row\r\n", count: 60))
        view.feed(text: "\u{1b}[4;5H\u{1b}7\u{1b}[H")
        terminal.changeHistorySize(3)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        view.feed(text: "\u{1b}8")
        #expect(terminal.buffer.y == 3 && terminal.buffer.x == 4)
        view.scroll(toPosition: 0)
        terminal.changeHistorySize(0)
        #expect(!scrollbar.isEnabled)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        terminal.changeHistorySize(100)
        view.feed(text: String(repeating: "more\r\n", count: 60))
        #expect(terminal.buffer.yDisp == terminal.buffer.yBase)
    }

    @Test func disablingAlternateHistoryWhileReadingResumesLiveOutput() throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 200))
        let terminal = view.getTerminal()
        let scrollbar = try scroller(view)
        terminal.setAlternateScreenScrollback(true)
        let output = String(repeating: "row\r\n", count: 60)
        view.feed(text: "\u{1b}[?1049h" + output)
        view.scroll(toPosition: 0.5)
        terminal.setAlternateScreenScrollback(false)
        #expect(!scrollbar.isEnabled)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        #expect(scrollbar.doubleValue == view.scrollPosition)
        terminal.setAlternateScreenScrollback(true)
        view.feed(text: output)
        #expect(terminal.buffer.yDisp == terminal.buffer.yBase)
    }

    @Test(arguments: [false, true])
    func eraseScrollbackRefreshesScrollerImmediately(coalesce: Bool) throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 200))
        view.coalesceOutputCallbacks = coalesce
        view.notifyScrollChanges = false
        let terminal = view.getTerminal()
        let scrollbar = try scroller(view)
        let freshProportion = view.scrollThumbsize
        let output = (1...60).map { "row \($0)\r\n" }.joined()
        view.feed(text: output)
        let visible = (0..<terminal.rows).map { terminal.getLine(row: $0)?.translateToString() }
        #expect(scrollbar.knobProportion < freshProportion)

        view.feed(text: "\u{1b}[3J")
        #expect(terminal.buffer.lines.count == terminal.rows)
        #expect(visible == (0..<terminal.rows).map { terminal.getLine(row: $0)?.translateToString() })
        #expect(scrollbar.knobProportion == freshProportion)
        #expect(scrollbar.doubleValue == view.scrollPosition)
        #expect(scrollbar.isEnabled == view.canScroll)
    }

    @Test(arguments: [false, true])
    func eraseDisplayKeepsHistoryUntilExplicitClear(coalesce: Bool) throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 200))
        view.coalesceOutputCallbacks = coalesce
        let terminal = view.getTerminal()
        let scrollbar = try scroller(view)
        let freshProportion = view.scrollThumbsize
        let output = String(repeating: "row\r\n", count: 90)
        view.feed(text: output)
        let count = terminal.buffer.lines.count
        #expect(count > terminal.rows)
        view.feed(text: "\u{1b}[2J")
        #expect(terminal.buffer.lines.count == count)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)

        view.scroll(toPosition: 0.5)
        let delegate = ScrollbarDelegate()
        view.terminalDelegate = delegate
        view.feed(text: "\u{1b}[3J\u{1b}[2J\u{1b}[H")
        #expect(scrollbar.knobProportion == freshProportion)
        #expect(scrollbar.doubleValue == view.scrollPosition)
        #expect(delegate.scrollEvents == 1)
        view.feed(text: "hello")
        view.feed(text: "\u{1b}[3J")
        #expect(delegate.scrollEvents == 1)
        view.feed(text: output)
        #expect(terminal.buffer.yDisp == terminal.buffer.yBase)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
    }

    @Test func optInOutputCallbacksCoalesceWithoutChangingRepliesOrUserScrolling() throws {
        let view = CoalescingObserverView(frame:CGRect(x:0,y:0,width:600,height:200))
        let delegate = ScrollbarDelegate()
        view.terminalDelegate = delegate;view.coalesceOutputCallbacks = true
        let bytes = (0..<200).map { "row \($0)\r\n" }.joined()+"\u{1b}[3;7H\u{1b}[6n"
        view.feed(text:bytes)
        #expect(delegate.scrollEvents == 1 && view.lineFeeds == 1)
        #expect(delegate.replies == Array("\u{1b}[3;7R".utf8))
        let scrollbar = try scroller(view)
        #expect(scrollbar.doubleValue == view.scrollPosition)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        let model = view.getTerminal()
        let (reference,sink) = TerminalTestHarness.makeTerminal(cols:model.cols,rows:model.rows,scrollback:model.buffer.scrollback ?? 0)
        withExtendedLifetime(sink) {
            reference.feed(text:bytes)
            #expect(model.exportPlainText() == reference.exportPlainText())
            #expect(model.buffer.x == reference.buffer.x && model.buffer.y == reference.buffer.y)
        }
        view.scroll(toPosition:0.5)
        #expect(delegate.scrollEvents == 2)
        #expect(scrollbar.doubleValue == view.scrollPosition)
    }

    @Test func optInCallbacksWaitForOutermostChunkAndKeepFrozenSyncGeometry() throws {
        let view = CoalescingObserverView(frame:CGRect(x:0,y:0,width:600,height:200))
        let delegate = ScrollbarDelegate(),scrollbar = try scroller(view)
        view.terminalDelegate = delegate;view.coalesceOutputCallbacks = true
        view.startDisplayUpdates()
        view.feed(text:String(repeating:"row\r\n",count:100))
        #expect(delegate.scrollEvents == 0 && view.lineFeeds == 0)
        view.suspendDisplayUpdates()
        #expect(delegate.scrollEvents == 1 && view.lineFeeds == 1)
        let proportion = scrollbar.knobProportion
        view.feed(text:"\u{1b}[?2026h"+String(repeating:"new\r\n",count:150))
        #expect(scrollbar.knobProportion == proportion)
        view.feed(text:"\u{1b}[?2026l")
        #expect(scrollbar.knobProportion < proportion)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
    }

    func scroller(_ view: TerminalView) throws -> NSScroller {
        try #require(view.subviews.compactMap { $0 as? NSScroller }.first)
    }

    @Test func outputChunkCommitsOneFinalScrollbarGeometry() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        let scrollbar = try scroller(view)
        var changes = 0
        let observation = scrollbar.observe(\.knobProportion,options:[.new]) { _,_ in changes += 1 }
        view.feed(text:(0..<400).map { "row \($0)\r\n" }.joined())
        #expect(changes == 1)
        #expect(scrollbar.isEnabled == view.canScroll)
        #expect(scrollbar.doubleValue == view.scrollPosition)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        withExtendedLifetime(observation) {}
    }

    @Test func outputBatchDoesNotDelayScrollDelegateEventsOrReplies() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        let scrollbar = try scroller(view),initialProportion = scrollbar.knobProportion
        let delegate = ScrollbarDelegate()
        view.terminalDelegate = delegate
        delegate.onScroll = { source,position in
            #expect(position == source.scrollPosition)
            // The host still gets each event synchronously. Only the AppKit
            // control waits for the completed chunk.
            #expect(scrollbar.knobProportion == initialProportion)
        }
        view.feed(text:(0..<100).map { "row \($0)\r\n" }.joined()+"\u{1b}[3;7H\u{1b}[6n")
        #expect(delegate.scrollEvents > 1)
        #expect(delegate.replies == Array("\u{1b}[3;7R".utf8))
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
    }

    @Test func outputScrollNotificationOptOutKeepsModelRepliesAndUserScrolling() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        #expect(view.notifyScrollChanges)
        view.notifyScrollChanges = false
        let delegate = ScrollbarDelegate(),scrollbar = try scroller(view)
        view.terminalDelegate = delegate
        view.feed(text:(0..<100).map { "row \($0)\r\n" }.joined()+"\u{1b}[3;7H\u{1b}[6n")
        #expect(delegate.scrollEvents == 0)
        #expect(delegate.replies == Array("\u{1b}[3;7R".utf8))
        #expect(view.canScroll && scrollbar.isEnabled)
        #expect(scrollbar.doubleValue == view.scrollPosition)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        view.scroll(toPosition:0.5)
        #expect(view.scrollPosition > 0 && view.scrollPosition < 1)
        #expect(scrollbar.doubleValue == view.scrollPosition)
        #expect(delegate.scrollEvents == 1)
    }

    @Test func readerScrollsImmediatelyAfterOutputAndStaysAnchored() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        view.feed(text:(0..<100).map { "row \($0)\r\n" }.joined())
        let scrollbar = try scroller(view)
        view.scroll(toPosition:0.5)
        let row = view.getTerminal().displayBuffer.yDisp
        #expect(scrollbar.doubleValue == view.scrollPosition)
        #expect(scrollbar.doubleValue > 0 && scrollbar.doubleValue < 1)
        view.feed(text:"more\r\noutput\r\n")
        #expect(view.getTerminal().displayBuffer.yDisp == row)
        #expect(scrollbar.doubleValue == view.scrollPosition)
    }

    @Test func synchronizedOutputUsesFrozenScrollbarUntilRelease() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        view.feed(text:(0..<100).map { "row \($0)\r\n" }.joined())
        let scrollbar = try scroller(view),proportion = scrollbar.knobProportion,position = scrollbar.doubleValue
        view.feed(text:"\u{1b}[?2026h"+(0..<150).map { "new \($0)\r\n" }.joined())
        #expect(scrollbar.knobProportion == proportion)
        #expect(scrollbar.doubleValue == position)
        view.feed(text:"\u{1b}[?2026l")
        #expect(scrollbar.knobProportion < proportion)
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        #expect(scrollbar.doubleValue == view.scrollPosition)
    }

    @Test func nestedOutputBatchFlushesOnlyAtItsOutermostEnd() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        let scrollbar = try scroller(view),initialProportion = scrollbar.knobProportion
        view.startDisplayUpdates()
        view.feed(text:(0..<100).map { "row \($0)\r\n" }.joined())
        #expect(scrollbar.knobProportion == initialProportion)
        view.suspendDisplayUpdates()
        #expect(scrollbar.knobProportion == view.scrollThumbsize)
        #expect(scrollbar.knobProportion != initialProportion)
    }
}

private final class CoalescingObserverView: TerminalView {
    var lineFeeds = 0
    override func linefeed(source: Terminal) { lineFeeds += 1;super.linefeed(source:source) }
}

private final class ScrollbarDelegate: TerminalViewDelegate {
    var scrollEvents = 0
    var replies: [UInt8] = []
    var onScroll: ((TerminalView,Double)->Void)?
    func sizeChanged(source: TerminalView,newCols: Int,newRows: Int) {}
    func setTerminalTitle(source: TerminalView,title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView,directory: String?) {}
    func send(source: TerminalView,data: ArraySlice<UInt8>) { replies += data }
    func scrolled(source: TerminalView,position: Double) { scrollEvents += 1; onScroll?(source,position) }
    func requestOpenLink(source: TerminalView,link: String,params: [String:String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView,content: Data) {}
    func iTermContent(source: TerminalView,content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView,startY: Int,endY: Int) {}
}
#endif

#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@Suite(.serialized)
@MainActor
struct ScrollbarOutputTests {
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

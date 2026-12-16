#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@MainActor
struct OutputDisplaySchedulingTests {
    private func mainQueueTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void,Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func refreshIntervalsFollowTheDisplayRate() {
        #expect(TerminalView.outputDisplayInterval(maximumFramesPerSecond:60) == 16_666_666)
        #expect(TerminalView.outputDisplayInterval(maximumFramesPerSecond:120) == 8_333_333)
        #expect(TerminalView.outputDisplayInterval(maximumFramesPerSecond:144) == 6_944_444)
        #expect(TerminalView.outputDisplayInterval(maximumFramesPerSecond:0) == 16_666_666)
        #expect(TerminalView.outputDisplayInterval(maximumFramesPerSecond:-1) == 16_666_666)
    }

    @Test func timerJitterDoesNotAccumulateOrTriggerCatchUpFrames() {
        let interval = TerminalView.outputDisplayInterval(maximumFramesPerSecond:120)
        var last: UInt64 = 0
        for frame in 1...120 {
            let target = last + interval
            let now = target + 1_000_000
            last = TerminalView.outputRefreshTime(now:now, target:target, interval:interval)
            #expect(last == UInt64(frame)*interval)
            #expect(last + interval > now)
        }
        let target = last + interval, delayed = target + interval/4 + 1
        #expect(TerminalView.outputRefreshTime(now:delayed, target:target, interval:interval) == delayed)
        #expect(TerminalView.outputRefreshTime(now:last, target:target, interval:interval) == last)
        #expect(TerminalView.outputRefreshTime(now:delayed, target:nil, interval:interval) == delayed)
    }

    @Test func keyboardSendArmsOneShortLivedEchoOnlyWhenIdle() throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        view.coalesceOutputCallbacks = true
        view.updateDisplay()
        view.lastDisplayUpdateNanoseconds = 0
        view.send(txt:"a")
        #expect(view.keyboardInputTime == nil)
        let key = try #require(NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:.control,
            timestamp:0, windowNumber:0, context:nil, characters:"a", charactersIgnoringModifiers:"a",
            isARepeat:false, keyCode:0))
        view.keyDown(with:key)
        let input = try #require(view.keyboardInputTime)
        #expect(view.consumeKeyboardEcho(now:input+1_000_000))
        #expect(!view.consumeKeyboardEcho(now:input+2_000_000))
        view.keyDown(with:key)
        let second = try #require(view.keyboardInputTime)
        #expect(!view.consumeKeyboardEcho(now:second+50_000_001))
        view.feed(text:"output")
        view.keyDown(with:key)
        #expect(view.keyboardInputTime == nil)
    }

    @Test func keyboardEchoLeavesBulkOutputOverlaysAndSynchronizedFramesToAppKit() {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        view.coalesceOutputCallbacks = true
        view.keyboardInputTime = 100
        view.queuePendingDisplay(bulkOutput:true)
        #expect(view.keyboardInputTime == nil)
        view.commandActive = true
        view.keyboardInputTime = 100
        #expect(!view.consumeKeyboardEcho(now:200))
        view.commandActive = false
        view.selection.active = true
        view.keyboardInputTime = 100
        #expect(!view.consumeKeyboardEcho(now:200))
        view.selection.active = false
        view.feed(text:"\u{1b}[?2026hbuffered")
        view.keyboardInputTime = 100
        #expect(!view.consumeKeyboardEcho(now:200))
        view.feed(text:"\u{1b}[?2026l")
        view.keyboardInputTime = 100
        #expect(view.consumeKeyboardEcho(now:200))
        #expect(!view.submitKeyboardEcho())
        #expect(view.metalRenderController == nil)
        view.keyboardInputTime = 100
        view.invalidateRendererVisibility()
        #expect(view.keyboardInputTime == nil)
    }

    @Test func keyboardEchoSubmitsOnceAndFallsBackWhenDeclined() {
        let view = EchoAdmissionView(frame:CGRect(x:0,y:0,width:600,height:200))
        view.coalesceOutputCallbacks = true
        view.updateDisplay()
        let observer = DisplayObserver()
        view.terminalDelegate = observer
        view.notifyUpdateChanges = true
        for accept in [true,false] {
            view.accept = accept
            view.lastDisplayUpdateNanoseconds = 0
            view.feed(text:"x")
            view.keyboardInputTime = DispatchTime.now().uptimeNanoseconds
            view.updateDisplay()
            #expect(view.invalidationsAfterAdmission == (accept ? 0 : 1))
            #expect(!view.pendingDisplay && view.keyboardInputTime == nil)
            #expect(view.getTerminal().getUpdateRange() == nil)
        }
        #expect(view.submissions == 2)
        #expect(observer.updates == 2)
        #expect(observer.contents.last?.hasPrefix("xx") == true)
    }

    @Test func fastDisplayDoesNotWaitForASixtyHzInterval() async {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        await mainQueueTurn()
        let delegate = DisplayObserver()
        view.terminalDelegate = delegate;view.notifyUpdateChanges = true
        view.outputDisplayIntervalNanoseconds = TerminalView.outputDisplayInterval(maximumFramesPerSecond:120)
        view.lastDisplayUpdateNanoseconds = DispatchTime.now().uptimeNanoseconds-10_000_000
        view.feed(text:"fast")
        await mainQueueTurn()
        #expect(delegate.updates == 1)
        #expect(!view.pendingDisplay)
    }

    @Test func idleOutputIsReadyNextTurnAndSameTurnChunksCoalesce() async throws {
        let view = TerminalView(frame:CGRect(x:0,y:0,width:600,height:200))
        let delegate = DisplayObserver()
        await mainQueueTurn()
        // A busy main queue can delay the initial display until just before
        // this test resumes. Establish idle time from the last frame directly.
        view.lastDisplayUpdateNanoseconds = 0
        view.terminalDelegate = delegate;view.notifyUpdateChanges = true
        view.feed(text:"a");view.feed(text:"b")
        #expect(delegate.updates == 0)
        await mainQueueTurn()
        #expect(delegate.updates == 1)
        #expect(!view.pendingDisplay)
        #expect(delegate.contents.last?.hasPrefix("ab") == true)

        try await Task.sleep(nanoseconds:25_000_000)
        view.feed(text:"c");view.feed(text:"d")
        await mainQueueTurn()
        #expect(delegate.updates == 2)
        #expect(delegate.contents.last?.hasPrefix("abcd") == true)
    }
}

private final class EchoAdmissionView: TerminalView {
    var accept = false
    var submissions = 0
    var invalidationsAfterAdmission = 0
    override func submitKeyboardEcho() -> Bool {
        submissions += 1
        invalidationsAfterAdmission = 0
        return accept
    }
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        invalidationsAfterAdmission += 1
        super.setNeedsDisplay(invalidRect)
    }
}

private final class DisplayObserver: TerminalViewDelegate {
    var updates = 0
    var contents: [String] = []
    func sizeChanged(source: TerminalView,newCols: Int,newRows: Int) {}
    func setTerminalTitle(source: TerminalView,title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView,directory: String?) {}
    func send(source: TerminalView,data: ArraySlice<UInt8>) {}
    func scrolled(source: TerminalView,position: Double) {}
    func requestOpenLink(source: TerminalView,link: String,params: [String:String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView,content: Data) {}
    func iTermContent(source: TerminalView,content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView,startY: Int,endY: Int) {
        updates += 1
        let terminal = source.getTerminal()
        contents.append(terminal.buffer.lines[terminal.buffer.yBase].translateToString())
    }
}
#endif

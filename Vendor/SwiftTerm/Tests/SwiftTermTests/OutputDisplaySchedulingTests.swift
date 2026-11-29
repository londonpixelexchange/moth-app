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
        try await Task.sleep(nanoseconds:25_000_000)
        await mainQueueTurn()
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

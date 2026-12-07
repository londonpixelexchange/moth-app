#if os(macOS)
import AppKit
import Dispatch
import Metal
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct ScrollRenderQueueTests {
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func scrollingRejectsActiveAndPendingFramesFromPreviousViewport() throws {
        let worker = DispatchQueue(label:"test.renderer.scroll-viewport")
        let controller = try #require(MetalRenderController(worker:worker))
        let view = TerminalView(frame:CGRect(x:0,y:0,width:640,height:240),font:NSFont(name:"Menlo",size:14))
        view.metalRenderController = controller
        view.feed(text:(0..<100).map { "scrollback row \($0)\r\n" }.joined())
        let bottom = view.getTerminal().displayBuffer.yDisp
        try #require(bottom > 0)

        // Hold the worker before either old viewport can acquire a drawable.
        // This makes the race deterministic without timing or global input.
        let entered = DispatchSemaphore(value:0),release = DispatchSemaphore(value:0)
        worker.async { entered.signal();release.wait() }
        defer { release.signal();controller.close();worker.sync {} }
        try #require(entered.wait(timeout:.now()+3) == .success)
        #expect(controller.render(view,waitForCompletion:false,offscreen:false))
        #expect(controller.render(view,waitForCompletion:false,offscreen:false))
        #expect(controller.queueStatistics.activeCount == 1)
        #expect(controller.queueStatistics.pendingCount == 1)

        view.scrollUp(lines:3)
        #expect(view.getTerminal().displayBuffer.yDisp == bottom-3)
        #expect(controller.queueStatistics.pendingCount == 0)
        release.signal()
        // Retirement is enqueued after the execution closure unwinds.
        worker.sync {};worker.sync {}
        let stats = controller.queueStatistics
        #expect(stats.activeCount == 0 && stats.pendingCount == 0)
        #expect(stats.discardedNormalFrames == 2)
        #expect(stats.committedNormalFrames == 0)
        #expect(stats.failedNormalFrames == 0)
        // A fresh viewport still renders, and scrolling to the same position
        // must not discard legitimate work waiting for the display pass.
        #expect(controller.render(view,waitForCompletion:false,offscreen:false))
        #expect(controller.render(view,waitForCompletion:false,offscreen:false))
        let discarded = controller.queueStatistics.discardedNormalFrames
        view.scrollUp(lines:0)
        #expect(controller.queueStatistics.discardedNormalFrames == discarded)
        #expect(controller.render(view,waitForCompletion:true,offscreen:true))
    }
}
#endif

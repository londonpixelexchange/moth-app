#if os(macOS)
import Foundation
import Dispatch
import Testing
@testable import SwiftTerm

// These tests use held completions as a fake GPU fence. They exercise the
// controller's public scheduling contract without Metal, AppKit or frame timing.
@Suite(.serialized)
struct RendererQueueContractTests {
    @Test func busyRendererKeepsOnlyNewestPendingAndReleasesReplacedPayload() throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:11))
        let first = try #require(rig.recorder.waitForJob(1))

        var replaced: RendererContractFrame? = RendererContractFrame(2)
        weak var replacedReference = replaced
        #expect(rig.frames.submitLatest(replaced!,byteCount:12))
        replaced = nil
        #expect(replacedReference != nil)
        #expect(rig.frames.submitLatest(RendererContractFrame(3),byteCount:13))
        rig.worker.sync {}
        #expect(replacedReference == nil)
        #expect(rig.recorder.startedIDs == [1])
        #expect(rig.frames.pendingCount == 1)
        #expect(rig.frames.retainedByteCount == 24)

        #expect(first.delivery.commit {})
        #expect(!first.delivery.commit {})
        first.complete(true)
        let latest = try #require(rig.recorder.waitForJob(3))
        #expect(rig.recorder.startedIDs == [1,3])
        #expect(rig.frames.pendingCount == 0)
        #expect(rig.frames.retainedByteCount == 13)
        #expect(!rig.recorder.anyExecutionOnMain)
        #expect(latest.delivery.commit {})
        latest.complete(true)
        rig.worker.sync {}
        #expect(rig.frames.retainedByteCount == 0)
    }

    @Test func generationChangeRejectsOldCommitAndAcceptsFreshFrame() throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        let originalGeneration = rig.frames.generation
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:10))
        let old = try #require(rig.recorder.waitForJob(1))
        #expect(old.delivery.generation == originalGeneration)
        #expect(rig.frames.submitLatest(RendererContractFrame(2),byteCount:20))
        let newGeneration = rig.frames.invalidate()
        #expect(newGeneration != originalGeneration)
        #expect(rig.frames.pendingCount == 0)
        #expect(rig.frames.retainedByteCount == 10)
        var committed = false
        #expect(!old.delivery.commit { committed = true })
        #expect(!committed)
        #expect(rig.frames.submitLatest(RendererContractFrame(3),byteCount:30))
        rig.worker.sync {}
        #expect(rig.recorder.startedIDs == [1])
        #expect(rig.frames.pendingCount == 1)
        #expect(rig.frames.retainedByteCount == 40)
        old.complete(true)
        let fresh = try #require(rig.recorder.waitForJob(3))
        #expect(fresh.delivery.generation == newGeneration)
        #expect(rig.recorder.startedIDs == [1,3])
        #expect(fresh.delivery.commit {})
        fresh.complete(true)
        rig.worker.sync {}
        #expect(rig.frames.retainedByteCount == 0)
    }

    @Test func closeDropsPendingAndSuppressesLateCommitAndFailure() throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:10))
        let active = try #require(rig.recorder.waitForJob(1))
        var pending: RendererContractFrame? = RendererContractFrame(2)
        weak var pendingReference = pending
        #expect(rig.frames.submitLatest(pending!,byteCount:20))
        pending = nil
        rig.frames.close()
        #expect(rig.frames.pendingCount == 0)
        #expect(rig.frames.retainedByteCount == 10)
        #expect(pendingReference == nil)
        #expect(!rig.frames.submitLatest(RendererContractFrame(3),byteCount:30))
        #expect(!rig.frames.performBarrier(RendererContractFrame(4),byteCount:40))
        var committed = false
        #expect(!active.delivery.commit { committed = true })
        #expect(!committed)
        active.complete(false)
        rig.worker.sync {}
        #expect(rig.recorder.startedIDs == [1])
        #expect(rig.recorder.failureGenerations.isEmpty)
        #expect(rig.frames.retainedByteCount == 0)
    }

    @Test func duplicateCompletionCannotRetireTheFollowingFrame() throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:10))
        let first = try #require(rig.recorder.waitForJob(1))
        #expect(rig.frames.submitLatest(RendererContractFrame(2),byteCount:20))
        first.complete(true)
        let second = try #require(rig.recorder.waitForJob(2))
        first.complete(false)
        rig.worker.sync {}
        #expect(rig.frames.retainedByteCount == 20)
        #expect(!first.delivery.commit {})
        #expect(rig.frames.submitLatest(RendererContractFrame(3),byteCount:30))
        rig.worker.sync {}
        #expect(rig.recorder.startedIDs == [1,2])
        #expect(rig.frames.pendingCount == 1)
        #expect(second.delivery.commit {})
        second.complete(true)
        let third = try #require(rig.recorder.waitForJob(3))
        #expect(third.delivery.commit {})
        third.complete(true)
        rig.worker.sync {}
        #expect(rig.frames.retainedByteCount == 0)
        #expect(rig.recorder.failureGenerations.isEmpty)
    }

    @Test func frameSizeValidationAndTwoSlotAccountingAreBounded() throws {
        let rig = RendererContractRig(maximumFrameBytes:8)
        defer { rig.shutdown() }
        #expect(!rig.frames.submitLatest(RendererContractFrame(1),byteCount:-1))
        #expect(!rig.frames.submitLatest(RendererContractFrame(2),byteCount:9))
        #expect(!rig.frames.performBarrier(RendererContractFrame(3),byteCount:9))
        #expect(rig.recorder.startedIDs.isEmpty)
        #expect(rig.frames.retainedByteCount == 0)
        #expect(rig.frames.submitLatest(RendererContractFrame(4),byteCount:8))
        let first = try #require(rig.recorder.waitForJob(4))
        #expect(rig.frames.submitLatest(RendererContractFrame(5),byteCount:8))
        #expect(rig.frames.retainedByteCount == 16)
        #expect(rig.frames.pendingCount == 1)
        #expect(!rig.frames.submitLatest(RendererContractFrame(6),byteCount:9))
        #expect(rig.frames.retainedByteCount == 16)
        first.complete(true)
        let second = try #require(rig.recorder.waitForJob(5))
        second.complete(true)
        rig.worker.sync {}
        #expect(rig.frames.retainedByteCount == 0)
    }

    @Test func failedFrameNotifiesOnceAndDoesNotWedgeNewWork() throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:10))
        let failed = try #require(rig.recorder.waitForJob(1))
        let generation = failed.delivery.generation
        failed.complete(false)
        rig.worker.sync {}
        #expect(rig.recorder.failureGenerations == [generation])
        #expect(rig.frames.retainedByteCount == 0)
        failed.complete(false)
        #expect(rig.frames.submitLatest(RendererContractFrame(2),byteCount:20))
        let next = try #require(rig.recorder.waitForJob(2))
        #expect(next.delivery.commit {})
        next.complete(true)
        rig.worker.sync {}
        #expect(rig.recorder.failureGenerations == [generation])
        #expect(rig.frames.retainedByteCount == 0)
    }

    @Test func exactBarrierSupersedesPendingAndCannotBeReplaced() throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:10))
        let first = try #require(rig.recorder.waitForJob(1))
        #expect(rig.frames.submitLatest(RendererContractFrame(2),byteCount:20))
        let result = RendererBarrierResult()
        let caller = DispatchQueue(label:"test.renderer.barrier-caller")
        caller.async {
            result.finish(rig.frames.performBarrier(RendererContractFrame(99),byteCount:99))
        }
        // The barrier caller waits for a held active frame. Observe the actual
        // locked state instead of assuming an arbitrary scheduling delay.
        try #require(rendererContractEventually { rig.frames.retainedByteCount == 109 })
        #expect(rig.frames.pendingCount == 1)
        #expect(!rig.frames.submitLatest(RendererContractFrame(3),byteCount:30))
        #expect(!result.hasFinished)
        first.complete(true)
        let exact = try #require(rig.recorder.waitForJob(99))
        #expect(exact.delivery.isBarrier)
        #expect(rig.recorder.startedIDs == [1,99])
        #expect(!result.hasFinished)
        #expect(exact.delivery.commit {})
        exact.complete(true)
        try #require(result.wait())
        #expect(result.value == true)
        #expect(rig.frames.retainedByteCount == 0)
    }

    @Test func synchronousExecutorCanFinishExactBarrierWithoutMainCallbacks() {
        let worker = DispatchQueue(label:"test.renderer.synchronous-executor")
        let seen = RendererSynchronousResult()
        let frames = MetalRenderFrameQueue<RendererContractFrame>(queue:worker,maximumFrameBytes:128,execute:{ delivery,complete in
            seen.record(id:delivery.payload.id,isMain:Thread.isMainThread,isBarrier:delivery.isBarrier)
            complete(delivery.commit {})
        })
        defer { frames.close() }
        #expect(frames.performBarrier(RendererContractFrame(7),byteCount:7))
        #expect(seen.snapshot == [7,0,1])
        #expect(frames.retainedByteCount == 0)
        #expect(frames.pendingCount == 0)
    }

    @Test func completionDoesNotReleasePayloadBeforeExecutorReturns() throws {
        let worker = DispatchQueue(label:"test.renderer.completion-before-return")
        let completionCalled = DispatchSemaphore(value:0),allowReturn = DispatchSemaphore(value:0)
        let frames = MetalRenderFrameQueue<RendererContractFrame>(queue:worker,maximumFrameBytes:128,execute:{ delivery,complete in
            if delivery.payload.id == 1 {
                complete(true)
                completionCalled.signal()
                // The CPU executor still owns its delivery after reporting the
                // fake GPU fence. Its reservation must survive until return.
                allowReturn.wait()
            } else { complete(delivery.commit {}) }
        })
        defer { allowReturn.signal();frames.close();worker.sync {} }
        #expect(frames.submitLatest(RendererContractFrame(1),byteCount:10))
        try #require(completionCalled.wait(timeout:.now()+3) == .success)
        #expect(frames.retainedByteCount == 10)
        #expect(frames.activeCount == 1)
        var middle: RendererContractFrame? = RendererContractFrame(2)
        weak var middleReference = middle
        #expect(frames.submitLatest(middle!,byteCount:20))
        middle = nil
        #expect(frames.submitLatest(RendererContractFrame(3),byteCount:30))
        #expect(middleReference == nil)
        #expect(frames.retainedByteCount == 40)
        #expect(frames.pendingCount == 1)
        _ = frames.invalidate()
        #expect(frames.retainedByteCount == 10)
        allowReturn.signal()
        worker.sync {}
        #expect(frames.retainedByteCount == 0)
    }

    @Test func retiredPayloadIsReleasedBeforeCallingFailureObserver() throws {
        let worker = DispatchQueue(label:"test.renderer.failure-observer-ownership")
        let observerEntered = DispatchSemaphore(value:0),allowObserverReturn = DispatchSemaphore(value:0)
        let frames = MetalRenderFrameQueue<RendererContractFrame>(queue:worker,maximumFrameBytes:128,execute:{ _,complete in
            complete(false)
        },didFail:{ _ in
            observerEntered.signal()
            allowObserverReturn.wait()
        })
        defer { allowObserverReturn.signal();frames.close();worker.sync {} }
        var payload: RendererContractFrame? = RendererContractFrame(1)
        weak var retired = payload
        #expect(frames.submitLatest(payload!,byteCount:10))
        payload = nil
        try #require(observerEntered.wait(timeout:.now()+3) == .success)
        // If an observer is slow, it must not silently own a third frame behind
        // the new active and pending reservations visible to the producer.
        #expect(retired == nil)
        #expect(frames.retainedByteCount == 0)
        #expect(frames.submitLatest(RendererContractFrame(2),byteCount:20))
        #expect(frames.submitLatest(RendererContractFrame(3),byteCount:30))
        #expect(frames.retainedByteCount == 50)
        frames.close()
        allowObserverReturn.signal()
        try #require(rendererContractEventually { frames.retainedByteCount == 0 })
    }

    @Test func latestNormalProgressUsesSuccessfulFenceAndOriginalCaptureIdentity() throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        let capturedAt = DispatchTime.now().uptimeNanoseconds
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:10,capturedAt:capturedAt))
        let first = try #require(rig.recorder.waitForJob(1))
        let firstAccepted = rig.frames.statistics
        #expect(firstAccepted.acceptedNormalFrames == 1)
        #expect(firstAccepted.lastAcceptedNormalIdentifier != 0)
        #expect(firstAccepted.lastAcceptedNormalCapturedAtNanoseconds == capturedAt)
        #expect(firstAccepted.lastCompletedNormalIdentifier == 0)
        #expect(firstAccepted.lastCompletionAgeNanoseconds == 0)

        #expect(rig.frames.submitLatest(RendererContractFrame(2),byteCount:20,capturedAt:capturedAt+1))
        let middleID = rig.frames.statistics.lastAcceptedNormalIdentifier
        #expect(rig.frames.submitLatest(RendererContractFrame(3),byteCount:30,capturedAt:capturedAt+2))
        let newest = rig.frames.statistics
        #expect(newest.acceptedNormalFrames == 3 && newest.coalescedNormalFrames == 1)
        #expect(newest.lastAcceptedNormalIdentifier > middleID)
        #expect(newest.lastAcceptedNormalCapturedAtNanoseconds == capturedAt+2)
        #expect(newest.lastCompletedNormalIdentifier == 0)

        #expect(first.delivery.commit {})
        #expect(rig.frames.statistics.committedNormalFrames == 1)
        #expect(rig.frames.statistics.completedNormalFrames == 0)
        let beforeCompletion = DispatchTime.now().uptimeNanoseconds
        first.complete(true)
        let latest = try #require(rig.recorder.waitForJob(3))
        let afterCompletion = DispatchTime.now().uptimeNanoseconds
        let completed = rig.frames.statistics
        #expect(completed.completedNormalFrames == 1)
        #expect(completed.lastCompletedNormalIdentifier == firstAccepted.lastAcceptedNormalIdentifier)
        #expect(completed.lastCompletedNormalCapturedAtNanoseconds == capturedAt)
        #expect(completed.lastAcceptedNormalIdentifier == newest.lastAcceptedNormalIdentifier)
        #expect(completed.lastCompletionAgeNanoseconds >= beforeCompletion-capturedAt)
        #expect(completed.lastCompletionAgeNanoseconds <= afterCompletion-capturedAt)
        #expect(completed.maximumCompletionAgeNanoseconds == completed.lastCompletionAgeNanoseconds)
        #expect(rig.recorder.startedIDs == [1,3])

        // A submitted command that fails its GPU fence must not advance the
        // completed identity/age used by the application freshness check.
        #expect(latest.delivery.commit {})
        latest.complete(false)
        rig.worker.sync {}
        let failed = rig.frames.statistics
        #expect(failed.committedNormalFrames == 2 && failed.failedNormalFrames == 1)
        #expect(failed.completedNormalFrames == 1)
        #expect(failed.lastCompletedNormalIdentifier == completed.lastCompletedNormalIdentifier)
        #expect(failed.lastCompletedNormalCapturedAtNanoseconds == completed.lastCompletedNormalCapturedAtNanoseconds)
        #expect(failed.lastCompletionAgeNanoseconds == completed.lastCompletionAgeNanoseconds)
    }

    @Test func exactBarrierDoesNotAdvanceNormalFreshnessCountersOrIdentity() throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        let capturedAt = DispatchTime.now().uptimeNanoseconds
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:10,capturedAt:capturedAt))
        let normal = try #require(rig.recorder.waitForJob(1))
        #expect(normal.delivery.commit {})
        normal.complete(true)
        rig.worker.sync {}
        let before = rig.frames.statistics
        let result = RendererBarrierResult()
        let caller = DispatchQueue(label:"test.renderer.barrier-normal-counter-isolation")
        caller.async {
            result.finish(rig.frames.performBarrier(RendererContractFrame(99),byteCount:99,capturedAt:capturedAt+1))
        }
        let exact = try #require(rig.recorder.waitForJob(99))
        #expect(exact.delivery.isBarrier)
        #expect(normalFreshness(rig.frames.statistics) == normalFreshness(before))
        #expect(exact.delivery.commit {})
        #expect(normalFreshness(rig.frames.statistics) == normalFreshness(before))
        exact.complete(true)
        try #require(result.wait())
        #expect(result.value == true)
        let after = rig.frames.statistics
        #expect(after.acceptedBarriers == before.acceptedBarriers+1)
        #expect(after.completedBarriers == before.completedBarriers+1)
        #expect(normalFreshness(after) == normalFreshness(before))
    }

    @Test func exactPreCaptureDiscardCountsSupersessionWithoutNormalCoalescing() throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:10))
        let active = try #require(rig.recorder.waitForJob(1))
        #expect(rig.frames.submitLatest(RendererContractFrame(2),byteCount:20))
        let before = rig.frames.statistics
        #expect(rig.frames.discardPendingLatest(forBarrier:true))
        let after = rig.frames.statistics
        #expect(after.supersededByBarrierFrames == before.supersededByBarrierFrames+1)
        #expect(after.coalescedNormalFrames == before.coalescedNormalFrames)
        #expect(normalFreshness(after) == normalFreshness(before))
        #expect(after.pendingCount == 0 && after.retainedByteCount == 10)
        #expect(active.delivery.commit {})
        active.complete(true)
        rig.worker.sync {}
    }

    private func normalFreshness(_ stats: MetalRenderQueueStatistics) -> [UInt64] {
        [stats.acceptedNormalFrames,stats.committedNormalFrames,stats.completedNormalFrames,
         stats.lastAcceptedNormalIdentifier,stats.lastAcceptedNormalCapturedAtNanoseconds,
         stats.lastCompletedNormalIdentifier,stats.lastCompletedNormalCapturedAtNanoseconds,
         stats.lastCompletionAgeNanoseconds,stats.maximumCompletionAgeNanoseconds]
    }

    @Test(arguments:[false,true])
    func invalidationOrCloseUnblocksPendingExactBarrier(close: Bool) throws {
        let rig = RendererContractRig()
        defer { rig.shutdown() }
        #expect(rig.frames.submitLatest(RendererContractFrame(1),byteCount:10))
        let active = try #require(rig.recorder.waitForJob(1))
        let result = RendererBarrierResult()
        let caller = DispatchQueue(label:"test.renderer.canceled-barrier")
        caller.async {
            result.finish(rig.frames.performBarrier(RendererContractFrame(99),byteCount:99))
        }
        try #require(rendererContractEventually { rig.frames.retainedByteCount == 109 })
        if close { rig.frames.close() } else { _ = rig.frames.invalidate() }
        try #require(result.wait())
        #expect(result.value == false)
        #expect(rig.frames.pendingCount == 0)
        #expect(rig.frames.retainedByteCount == 10)
        #expect(!active.delivery.commit {})
        active.complete(true)
        rig.worker.sync {}
        #expect(rig.recorder.startedIDs == [1])
        #expect(rig.recorder.failureGenerations.isEmpty)
        #expect(rig.frames.retainedByteCount == 0)
    }
}

private final class RendererContractFrame: @unchecked Sendable {
    let id: Int
    init(_ id: Int) { self.id = id }
}

private typealias RendererContractQueue = MetalRenderFrameQueue<RendererContractFrame>

private struct RendererContractJob {
    let delivery: RendererContractQueue.Delivery
    let complete: (Bool)->Void
}

private final class RendererContractRecorder: @unchecked Sendable {
    private let condition = NSCondition()
    private var jobs: [Int:RendererContractJob] = [:]
    private var ids: [Int] = []
    private var failures: [UInt64] = []
    private var mainExecution = false
    func execute(_ delivery: RendererContractQueue.Delivery,_ complete: @escaping (Bool)->Void) {
        condition.lock()
        jobs[delivery.payload.id] = RendererContractJob(delivery:delivery,complete:complete)
        ids.append(delivery.payload.id)
        mainExecution = mainExecution || Thread.isMainThread
        condition.broadcast(); condition.unlock()
    }
    func didFail(_ generation: UInt64) {
        condition.lock(); failures.append(generation); condition.broadcast(); condition.unlock()
    }
    var startedIDs: [Int] { condition.lock(); defer { condition.unlock() }; return ids }
    var failureGenerations: [UInt64] { condition.lock(); defer { condition.unlock() }; return failures }
    var anyExecutionOnMain: Bool { condition.lock(); defer { condition.unlock() }; return mainExecution }
    func waitForJob(_ id: Int) -> RendererContractJob? {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(3)
        while jobs[id] == nil { if !condition.wait(until:deadline) { return jobs[id] } }
        return jobs[id]
    }
    func finishAll() {
        condition.lock(); let current = Array(jobs.values); jobs.removeAll(); condition.unlock()
        for job in current { job.complete(false) }
    }
}

private struct RendererContractRig: @unchecked Sendable {
    let worker: DispatchQueue
    let recorder: RendererContractRecorder
    let frames: RendererContractQueue
    init(maximumFrameBytes: Int = 128) {
        worker = DispatchQueue(label:"test.renderer.contract-"+UUID().uuidString)
        let recorder = RendererContractRecorder(); self.recorder = recorder
        frames = RendererContractQueue(queue:worker,maximumFrameBytes:maximumFrameBytes,
                                       execute:recorder.execute,didFail:recorder.didFail)
    }
    func shutdown() {
        frames.close(); recorder.finishAll(); worker.sync {}; recorder.finishAll()
        #expect(rendererContractEventually { frames.retainedByteCount == 0 })
    }
}

private final class RendererBarrierResult: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: Bool?
    func finish(_ value: Bool) { condition.lock(); result = value; condition.broadcast(); condition.unlock() }
    var hasFinished: Bool { condition.lock(); defer { condition.unlock() }; return result != nil }
    var value: Bool? { condition.lock(); defer { condition.unlock() }; return result }
    func wait() -> Bool {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(3)
        while result == nil { if !condition.wait(until:deadline) { return result != nil } }
        return true
    }
}

private final class RendererSynchronousResult: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []
    func record(id: Int,isMain: Bool,isBarrier: Bool) {
        lock.lock(); values = [id,isMain ? 1:0,isBarrier ? 1:0]; lock.unlock()
    }
    var snapshot: [Int] { lock.lock(); defer { lock.unlock() }; return values }
}

private func rendererContractEventually(_ predicate: ()->Bool) -> Bool {
    let deadline = Date().addingTimeInterval(3)
    while !predicate() {
        if Date() >= deadline { return predicate() }
        Thread.sleep(forTimeInterval:0.001)
    }
    return true
}
#endif

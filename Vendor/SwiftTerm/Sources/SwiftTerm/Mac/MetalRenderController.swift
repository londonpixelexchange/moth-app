#if os(macOS) || os(iOS)
#if os(macOS)
import AppKit
#else
import UIKit
import CoreText
#endif
import Metal
import QuartzCore

struct MetalRenderQueueStatistics {
    var acceptedNormalFrames: UInt64 = 0
    var committedNormalFrames: UInt64 = 0
    var completedNormalFrames: UInt64 = 0
    var coalescedNormalFrames: UInt64 = 0
    var discardedNormalFrames: UInt64 = 0
    var supersededByBarrierFrames: UInt64 = 0
    var failedNormalFrames: UInt64 = 0
    var acceptedBarriers: UInt64 = 0
    var completedBarriers: UInt64 = 0
    var activeCount = 0
    var pendingCount = 0
    var maximumActiveCount = 0
    var maximumPendingCount = 0
    var retainedByteCount = 0
    var maximumRetainedByteCount = 0
    var lastCompletionAgeNanoseconds: UInt64 = 0
    var maximumCompletionAgeNanoseconds: UInt64 = 0
    var lastAcceptedNormalIdentifier: UInt64 = 0
    var lastAcceptedNormalCapturedAtNanoseconds: UInt64 = 0
    var lastCompletedNormalIdentifier: UInt64 = 0
    var lastCompletedNormalCapturedAtNanoseconds: UInt64 = 0
}

/// One active delivery (including its GPU fence) and one replaceable latest
/// normal delivery. Exact barriers use the pending slot without replacement.
/// No queued closure is created for a pending/replaced normal frame.
final class MetalRenderFrameQueue<Payload> {
    final class Delivery {
        let payload: Payload
        let generation: UInt64
        let isBarrier: Bool
        private let identifier: UInt64
        private weak var owner: MetalRenderFrameQueue?
        fileprivate init(_ item: Item,payload: Payload,owner: MetalRenderFrameQueue) {
            self.payload = payload; generation = item.generation; isBarrier = item.isBarrier
            identifier = item.identifier; self.owner = owner
        }
        /// The body must only present/commit a prepared command. It must not
        /// reenter the scheduler or synchronously invoke its completion.
        func commit(_ body: () -> Void) -> Bool { owner?.commit(identifier,body) ?? false }
        var isCurrent: Bool { owner?.isCurrent(identifier) ?? false }
    }
    fileprivate final class Item {
        var payload: Payload?
        let identifier: UInt64
        let generation: UInt64
        let bytes: Int
        let capturedAt: UInt64
        let semaphore: DispatchSemaphore?
        var committed = false
        var result: Bool?
        var isBarrier: Bool { semaphore != nil }
        init(_ payload: Payload,identifier: UInt64,generation: UInt64,bytes: Int,capturedAt: UInt64,barrier: Bool) {
            self.payload = payload; self.identifier = identifier; self.generation = generation
            self.bytes = bytes; self.capturedAt = capturedAt
            semaphore = barrier ? DispatchSemaphore(value:0) : nil
        }
    }
    private let lock = NSLock()
    private let barrierEntry = NSLock()
    private let queue: DispatchQueue
    private let maximumFrameBytes: Int
    private let execute: (Delivery,@escaping (Bool) -> Void) -> Void
    private let didFail: ((UInt64) -> Void)?
    private var currentGeneration: UInt64 = 1
    private var nextIdentifier: UInt64 = 0
    private var active: Item?
    private var pending: Item?
    private var closed = false
    private var counters = MetalRenderQueueStatistics()

    init(queue: DispatchQueue,maximumFrameBytes: Int,
         execute: @escaping (Delivery,@escaping (Bool) -> Void) -> Void,
         didFail: ((UInt64) -> Void)? = nil) {
        self.queue = queue; self.maximumFrameBytes = max(0,maximumFrameBytes)
        self.execute = execute; self.didFail = didFail
    }
    var generation: UInt64 { lock.lock(); defer { lock.unlock() }; return currentGeneration }
    var retainedByteCount: Int { statistics.retainedByteCount }
    var pendingCount: Int { statistics.pendingCount }
    var activeCount: Int { statistics.activeCount }
    var statistics: MetalRenderQueueStatistics { lock.lock(); defer { lock.unlock() }; return counters }

    private func updateBounds() {
        counters.activeCount = active == nil ? 0 : 1; counters.pendingCount = pending == nil ? 0 : 1
        let (bytes,overflow) = (active?.bytes ?? 0).addingReportingOverflow(pending?.bytes ?? 0)
        precondition(!overflow)
        counters.retainedByteCount = bytes
        counters.maximumActiveCount = max(counters.maximumActiveCount,counters.activeCount)
        counters.maximumPendingCount = max(counters.maximumPendingCount,counters.pendingCount)
        counters.maximumRetainedByteCount = max(counters.maximumRetainedByteCount,bytes)
    }
    private func makeItem(_ payload: Payload,bytes: Int,capturedAt: UInt64?,barrier: Bool) -> Item {
        precondition(nextIdentifier < UInt64.max); nextIdentifier += 1
        return Item(payload,identifier:nextIdentifier,generation:currentGeneration,bytes:bytes,
                    capturedAt:capturedAt ?? DispatchTime.now().uptimeNanoseconds,barrier:barrier)
    }
    @discardableResult func submitLatest(_ payload: Payload,byteCount: Int,capturedAt: UInt64? = nil) -> Bool {
        lock.lock()
        guard !closed,byteCount >= 0,byteCount <= maximumFrameBytes,pending?.isBarrier != true else { lock.unlock(); return false }
        let (_,overflow) = (active?.bytes ?? 0).addingReportingOverflow(byteCount)
        guard !overflow else { lock.unlock(); return false }
        let item = makeItem(payload,bytes:byteCount,capturedAt:capturedAt,barrier:false)
        counters.acceptedNormalFrames &+= 1
        counters.lastAcceptedNormalIdentifier = item.identifier
        counters.lastAcceptedNormalCapturedAtNanoseconds = item.capturedAt
        let start = active == nil
        if start { active = item }
        else {
            if pending != nil { counters.coalescedNormalFrames &+= 1 }
            pending = item
        }
        updateBounds(); lock.unlock()
        if start { startItem(item) }
        return true
    }
    /// Release an obsolete pending snapshot before main captures its replacement.
    /// This bounds capture peak ownership to active + new, rather than three frames.
    @discardableResult func discardPendingLatest(forBarrier: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pending?.isBarrier != true else { return false }
        if pending != nil {
            pending = nil
            if forBarrier { counters.supersededByBarrierFrames &+= 1 }
            else { counters.coalescedNormalFrames &+= 1 }
            updateBounds()
        }
        return !closed
    }
    func performBarrier(_ payload: Payload,byteCount: Int,capturedAt: UInt64? = nil) -> Bool {
        // Synchronous main callers cannot overlap, but also bound admission for
        // diagnostic callers arriving from other queues. No worker needs main.
        barrierEntry.lock(); defer { barrierEntry.unlock() }
        lock.lock()
        guard !closed,byteCount >= 0,byteCount <= maximumFrameBytes else { lock.unlock(); return false }
        let (_,overflow) = (active?.bytes ?? 0).addingReportingOverflow(byteCount)
        guard !overflow else { lock.unlock(); return false }
        let item = makeItem(payload,bytes:byteCount,capturedAt:capturedAt,barrier:true)
        if pending != nil { counters.supersededByBarrierFrames &+= 1 }
        pending = nil
        counters.acceptedBarriers &+= 1
        let start = active == nil
        if start { active = item } else { pending = item }
        updateBounds(); lock.unlock()
        if start { startItem(item) }
        item.semaphore!.wait()
        lock.lock(); defer { lock.unlock() }
        return item.result ?? false
    }
    private func startItem(_ item: Item) {
        queue.async { [self] in
            lock.lock()
            let identifier = item.identifier
            let valid = active?.identifier == identifier && !closed && currentGeneration == item.generation
            lock.unlock()
            guard valid,let payload = item.payload else {
                queue.async { [self] in finish(identifier,success:false) }; return
            }
            let delivery = Delivery(item,payload:payload,owner:self)
            execute(delivery) { [self] success in
                // Retire only after the serial execute closure has unwound.
                // The completion itself never retains the payload/Item.
                queue.async { [self] in finish(identifier,success:success) }
            }
        }
    }
    private func commit(_ identifier: UInt64,_ body: () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed,let item = active,item.identifier == identifier,item.result == nil,
              item.generation == currentGeneration,!item.committed else { return false }
        item.committed = true
        if !item.isBarrier { counters.committedNormalFrames &+= 1 }
        body()
        return true
    }
    private func isCurrent(_ identifier: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed,let item = active else { return false }
        return item.identifier == identifier && item.result == nil &&
            item.generation == currentGeneration && !item.committed
    }
    private func finish(_ identifier: UInt64,success: Bool) {
        lock.lock()
        guard let item = active,item.identifier == identifier,item.result == nil else { lock.unlock(); return }
        let current = !closed && item.generation == currentGeneration
        item.result = success && current
        if item.isBarrier { counters.completedBarriers &+= 1 }
        else if item.committed && success {
            counters.completedNormalFrames &+= 1
            counters.lastCompletedNormalIdentifier = item.identifier
            counters.lastCompletedNormalCapturedAtNanoseconds = item.capturedAt
            let now = DispatchTime.now().uptimeNanoseconds,age = now >= item.capturedAt ? now-item.capturedAt : 0
            counters.lastCompletionAgeNanoseconds = age
            counters.maximumCompletionAgeNanoseconds = max(counters.maximumCompletionAgeNanoseconds,age)
        } else if !current { counters.discardedNormalFrames &+= 1 }
        if !success && current && !item.isBarrier { counters.failedNormalFrames &+= 1 }
        let failed = !success && current && !item.isBarrier
        // The local Item and barrier waiter retain metadata only after this
        // point. No retired frame survives while the next active is published.
        item.payload = nil
        active = nil
        let next = pending; pending = nil
        if let next { active = next }
        updateBounds(); lock.unlock()
        item.semaphore?.signal()
        if failed { didFail?(item.generation) }
        if let next { startItem(next) }
    }
    @discardableResult func invalidate() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        precondition(currentGeneration < UInt64.max); currentGeneration += 1
        if let dropped = pending {
            pending = nil; dropped.result = false; dropped.payload = nil
            if !dropped.isBarrier { counters.discardedNormalFrames &+= 1 }
            dropped.semaphore?.signal()
        }
        updateBounds(); return currentGeneration
    }
    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true; precondition(currentGeneration < UInt64.max); currentGeneration += 1
        if let dropped = pending {
            pending = nil; dropped.result = false; dropped.payload = nil
            if !dropped.isBarrier { counters.discardedNormalFrames &+= 1 }
            dropped.semaphore?.signal()
        }
        updateBounds()
    }
}

/// Main owns capture and the layer hierarchy; the serial worker exclusively
/// owns shaping, atlas/cache state, command encoding and completion readback.
/// No worker operation needs the main queue, including synchronous barriers.
final class MetalRenderController {
    private struct Request {
        let frame: MetalRenderFrame
        let capture: Bool
        let offscreen: Bool
    }
    // Exact capture/wait/offscreen work still uses nonreplaceable barriers.
    private static let asynchronousDisplayEnabled = true
    let layer: CAMetalLayer
    private let worker: DispatchQueue
    private let engine: MetalTerminalRenderer
    private let capture = MetalRenderFrameCapture()
    private let resultLock = NSLock()
    private var publishedStatistics = MetalRenderStatistics()
    private var capturedImage: CGImage?
    // The caret has its own layer. A cursor move need not present another
    // drawable when every input to the text layer is still on screen.
    // Retain just the keys, never another frame or its texture payloads.
    private struct DisplayRow: Equatable {
        let identity: UInt64
        let revision: UInt64
        let source: Int
        let selection: Range<Int>?
        let blink: Bool
        let baseline: CGFloat
    }
    private var submittedRows: [DisplayRow] = []
    private var submittedVersion: UInt64?
    private var currentGeometry: MetalRenderGeometry?
    private var currentEpoch: UInt64?
    private var closed = false
    var didFail: (() -> Void)? // Set/read on main only.

    private lazy var frames: MetalRenderFrameQueue<Request> = MetalRenderFrameQueue<Request>(
        queue:worker,maximumFrameBytes:MetalRenderFrame.maximumEstimatedBytes,
        execute:{ [weak self] delivery,completion in
            guard let self else { completion(false);return }
            autoreleasepool { self.execute(delivery,completion:completion) }
        },didFail:{ [weak self] generation in
            // This notification is optional UI recovery, never a completion
            // dependency of a worker or a main-thread exact barrier.
            DispatchQueue.main.async { [weak self] in
                guard let self,!self.closed,self.frames.generation == generation else { return }
                self.didFail?()
            }
        })

    init?(worker: DispatchQueue = DispatchQueue(label:"SwiftTerm.MetalRenderer",qos:.userInitiated)) {
        precondition(Thread.isMainThread)
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let layer = CAMetalLayer()
        layer.device = device;layer.pixelFormat = .bgra8Unorm;layer.isOpaque = false
        layer.framebufferOnly = false;layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true
        layer.colorspace = CGColorSpace(name:CGColorSpace.sRGB)
        // A completed drawable may outlive its viewport during asynchronous
        // resize rendering. Clip it at its original size instead of stretching.
        layer.contentsGravity = .topLeft
        layer.masksToBounds = true
        layer.actions = ["bounds":NSNull(),"position":NSNull(),"contents":NSNull(),"hidden":NSNull()]
        guard let engine = worker.sync(execute:{ MetalTerminalRenderer(device:device,layer:layer) }) else { return nil }
        self.layer = layer;self.worker = worker;self.engine = engine
        // Materialize the queue on main before a GPU completion can use it.
        _ = frames
    }

    var statistics: MetalRenderStatistics {
        resultLock.lock();defer { resultLock.unlock() };return publishedStatistics
    }
    var queueStatistics: MetalRenderQueueStatistics { frames.statistics }

    /// A scroll changes presentation eligibility without invalidating reusable
    /// row drafts, glyphs or the completed image retained until its replacement.
    func invalidateViewport() {
        precondition(Thread.isMainThread)
        submittedVersion = nil
        frames.invalidate()
    }

    func invalidate() {
        precondition(Thread.isMainThread)
        capture.invalidate();frames.invalidate()
        currentEpoch = nil
    }
    func close() {
        precondition(Thread.isMainThread)
        guard !closed else { return }
        closed = true;frames.close();capture.invalidate();didFail = nil
    }

    #if os(iOS)
    @MainActor
    #endif
    private func request(_ view: TerminalView,captureImage: Bool,offscreen: Bool,wait: Bool) -> Bool {
        precondition(Thread.isMainThread)
        let exact = wait || captureImage || offscreen || !Self.asynchronousDisplayEnabled
        guard !closed,frames.discardPendingLatest(forBarrier:exact) else { return false }
        let previousVersion = submittedVersion
        submittedVersion = nil
        // Drop the old pending before allocating this replacement: even the
        // capture peak owns only active + new, each bounded by its frame cap.
        guard let frame = capture.capture(view) else { return false }
        let changed = frame.geometry != currentGeometry || frame.cacheEpoch != currentEpoch
        if changed {
            frames.invalidate()
            currentGeometry = frame.geometry;currentEpoch = frame.cacheEpoch
        }
        #if os(macOS)
        let reuse = frame.effect == nil
        #else
        let reuse = true
        #endif
        if !exact, reuse, frame.linkUnderlines.isEmpty,
           frame.rows.allSatisfy({ $0.graphicsVersion == 0 }) {
            let version = view.terminal.searchContentVersion
            let keys = frame.rows.map {
                DisplayRow(identity:$0.identity, revision:$0.revision, source:$0.sourceRow,
                           selection:$0.selection, blink:$0.blinkVisible, baseline:$0.baseline)
            }
            // Only suppress output-driven refreshes. Expose, capture, style,
            // viewport and recovery requests must still redraw. A pending,
            // failed or discarded submission cannot stand in for a presentation.
            if !changed, let previousVersion, previousVersion != version,
               !layer.isHidden, keys == submittedRows {
                let state = frames.statistics
                if state.activeCount == 0, state.pendingCount == 0,
                   state.lastCompletedNormalIdentifier == state.lastAcceptedNormalIdentifier {
                    submittedVersion = version
                    return true
                }
            }
            submittedRows = keys
            submittedVersion = version
        }
        let geometry = frame.geometry
        let size = CGSize(width:geometry.surfaceWidth,height:geometry.surfaceHeight)
        #if os(iOS)
        let surface = view.bounds
        #else
        let surface = geometry.surface
        #endif
        if layer.frame != surface || layer.contentsScale != geometry.scale || layer.drawableSize != size {
            CATransaction.begin();CATransaction.setDisableActions(true)
            layer.frame = surface
            layer.contentsScale = geometry.scale
            layer.drawableSize = size
            CATransaction.commit()
        }
        let request = Request(frame:frame,capture:captureImage,offscreen:offscreen)
        if captureImage {
            resultLock.lock();capturedImage = nil;resultLock.unlock()
        }
        if exact {
            return frames.performBarrier(request,byteCount:frame.estimatedBytes,capturedAt:frame.capturedAtNanoseconds)
        }
        let accepted = frames.submitLatest(request,byteCount:frame.estimatedBytes,capturedAt:frame.capturedAtNanoseconds)
        if !accepted { submittedVersion = nil }
        return accepted
    }
    #if os(iOS)
    @MainActor
    #endif
    func render(_ view: TerminalView,waitForCompletion: Bool,offscreen: Bool) -> Bool {
        request(view,captureImage:false,offscreen:offscreen,wait:waitForCompletion)
    }
    #if os(iOS)
    @MainActor
    #endif
    func image(_ view: TerminalView,offscreen: Bool) -> CGImage? {
        guard request(view,captureImage:true,offscreen:offscreen,wait:true) else { return nil }
        resultLock.lock();defer { resultLock.unlock() };return capturedImage
    }

    private func execute(_ delivery: MetalRenderFrameQueue<Request>.Delivery,completion: @escaping (Bool) -> Void) {
        let capturing = delivery.payload.capture
        let submission = engine.submit(delivery.payload.frame,capture:capturing,offscreen:delivery.payload.offscreen,
                                       isCurrent:{ delivery.isCurrent },commit:{ delivery.commit($0) })
        let data = submission.completion
        // Even rejected work can contain already committed atlas-growth blits.
        // Its last same-queue fence owns the active reservation until completion.
        guard let fence = submission.fence else {
            publish(success:false,image:nil,capturing:capturing);completion(false);return
        }
        // The engine may return an already committed maintenance fence after
        // rejecting a stale frame. Metal forbids adding completion handlers
        // after commit. Only this private worker waits: main can still replace
        // its one pending frame, and no later renderer job may run before this
        // GPU ownership reservation ends in either case.
        fence.waitUntilCompleted()
        let (success,image) = engine.complete(data,command:fence)
        publish(success:success,image:image,capturing:capturing)
        completion(success)
    }
    private func publish(success: Bool,image: CGImage?,capturing: Bool) {
        let snapshot = engine.statistics
        resultLock.lock()
        publishedStatistics = snapshot
        if capturing { capturedImage = success ? image : nil }
        resultLock.unlock()
    }
}
#endif

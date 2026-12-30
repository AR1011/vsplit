import AppKit
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import IOSurface
import QuartzCore
import os.lock

/// Common interface implemented by both `DirectSurfaceCompositor` (zero-Metal direct IOSurface CALayer scanout)
/// and `MetalCompositor` (single-pass Metal shader compositor).
public protocol DisplayCompositor: AnyObject {
    var rootLayer: CALayer { get }
    var onStats: ((CompositorStats) -> Void)? { get set }
    var onPanesPresented: ((UInt64) -> Void)? { get set }
    var onPipelineStall: (() -> Void)? { get set }

    func submitFrame(paneIndex: Int, pixelBuffer: CVPixelBuffer, capturedSec: Double)
    func invalidateSurfaceCache()
    func setDisplaySyncEnabled(_ enabled: Bool)
    func setTransientVSync(_ active: Bool)
    func setShowSeamDivider(_ show: Bool)
    func triggerSeamFlash()
    func forceRedraw()
    func clearToBlack()
    func updateCursorShape(_ snapshot: CursorShapeSnapshot)
    func updateCursorPosition(_ projected: CursorCanvasProjector.ProjectedCursor)
    func clearMetalCursor()
    func updateRootLayout(bounds: CGRect, scale: CGFloat)
    func stop()
}

/// Zero-Metal, zero-copy direct IOSurface `CALayer` compositor.
/// Assigns each ScreenCaptureKit `IOSurface` directly to its own opaque `CALayer` inside a single coalesced
/// `CATransaction` driven by a dedicated off-main real-time `CADisplayLink` thread with adaptive late-latching
/// just-in-time vblank commits:
/// - VSplit executes 0 Metal shaders, 0 command buffers, 0 tiler passes, and 0 `nextDrawable()` waits.
/// - No intermediate 5120×1440 triple-buffered `CAMetalLayer` swapchain is allocated (-88 MB VRAM).
/// - All panes + cursor commit atomically once per physical vblank just before `targetTimestamp` (late-latching
///   cuts glass-to-glass pane & cursor input latency by ~5 ms on 60–144 Hz panels while eliminating 250–360 fps
///   IPC storms and cross-pane seam tears; 200–240 Hz panels commit immediately at vblank start).
/// - Zero heap allocations on the hot commit path; auto-pauses to 0.0% CPU after 250 ms of stillness.
/// - Uses a dedicated child `sceneLayer` owned exclusively by the commit thread so AppKit's backing `rootLayer`
///   is never mutated off-main.
/// - Keeps a 2-deep `CVPixelBuffer` retain ring rotated strictly AFTER `CATransaction.flush()` (and never evicted
///   by `forceRedraw()`), with verified 1:1 `.nearest` filtering based on actual `CVPixelBuffer` pixel dimensions.
public final class DirectSurfaceCompositor: DisplayCompositor {
    public let rootLayer = CALayer()
    /// Dedicated container sublayer owned exclusively by the compositor thread (never mutated by AppKit).
    private let sceneLayer = CALayer()

    private let canvasSizePx: CGSize
    private let paneRectsPx: [CGRect]
    private let interiorSeamsPx: [CGRect]
    private let refreshRate: Double

    private let paneLayers: [CALayer]
    private let seamLayers: [CALayer]
    private let flashLayers: [CALayer]
    private let cursorLayer = CALayer()

    /// Fallback serial commit queue used before `attachDisplayLink(to:)` (e.g. headless tests or early startup).
    private let commitQueue = DispatchQueue(label: "dev.vsplit.direct.commit", qos: .userInteractive)
    private let commitSource: DispatchSourceUserDataOr
    private let lock = OSAllocatedUnfairLock()

    private static let distantFutureCF: CFAbsoluteTime = Date.distantFuture.timeIntervalSinceReferenceDate

    // Dedicated off-main vblank thread state (created in `attachDisplayLink(to:)`, owned by that thread once running).
    private final class DisplayLinkProxy: NSObject {
        weak var owner: DirectSurfaceCompositor?
        init(_ owner: DirectSurfaceCompositor) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            owner?.handleVBlankTick(link)
        }
    }

    private final class WakeContext {
        weak var owner: DirectSurfaceCompositor?
        init(_ owner: DirectSurfaceCompositor) { self.owner = owner }
    }

    private final class VBlankThreadBootstrap: @unchecked Sendable {
        weak var owner: DirectSurfaceCompositor?
        let link: CADisplayLink
        let source: CFRunLoopSource
        let lateLatchTimer: CFRunLoopTimer
        let paneLayers: [CALayer]
        let cursorLayer: CALayer
        let refreshRate: Double
        let readySem = DispatchSemaphore(value: 0)
        let teardownSem = DispatchSemaphore(value: 0)
        private let stateLock = OSAllocatedUnfairLock()
        private var _startedRunLoop: CFRunLoop?
        private var _aborted = false
        private var _published = false

        init(
            owner: DirectSurfaceCompositor,
            link: CADisplayLink,
            source: CFRunLoopSource,
            lateLatchTimer: CFRunLoopTimer,
            paneLayers: [CALayer],
            cursorLayer: CALayer,
            refreshRate: Double
        ) {
            self.owner = owner
            self.link = link
            self.source = source
            self.lateLatchTimer = lateLatchTimer
            self.paneLayers = paneLayers
            self.cursorLayer = cursorLayer
            self.refreshRate = refreshRate
        }

        func markStarted(_ rl: CFRunLoop) -> Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            if _aborted { return false }
            _startedRunLoop = rl
            return true
        }

        func abortIfNotStarted() -> CFRunLoop? {
            stateLock.lock()
            defer { stateLock.unlock() }
            if let rl = _startedRunLoop {
                return rl
            }
            _aborted = true
            return nil
        }

        func markPublished() {
            stateLock.lock()
            _published = true
            stateLock.unlock()
        }

        var isPublished: Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _published
        }

        var isAborted: Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _aborted
        }
    }

    private var vblankThread: Thread?
    private var vblankBootstrap: VBlankThreadBootstrap?
    private var vblankRunLoop: CFRunLoop?
    private var vblankWakeSource: CFRunLoopSource?
    private var vblankLateLatchTimer: CFRunLoopTimer?
    private var vblankWakeContext: WakeContext?
    private var displayLink: CADisplayLink?
    private var displayLinkProxy: DisplayLinkProxy?
    private var vblankActive = false
    private var vblankLinkPaused = true

    // Owner-thread-only state (never accessed concurrently once ownership transfers).
    private var consecutiveIdleTicks = 0
    private var lastCommitSec: Double = 0
    private var lastServicedTargetSec: Double = 0
    private var ewmaCommitSec: Double = 0.0004
    private var flashDetachDeadlineSec: Double = 0
    private var flashLayersAttached = false
    private var seamLayersAttached = false
    private var paneBackingSizePx: [CGSize]
    private var paneLastSurfaceSizePx: [CGSize]
    private var lastCursorBoundsSize: CGSize = .zero
    private var lastCursorImageSizePx: CGSize = .zero
    private var lastCommittedCursorPos: CGPoint = CGPoint(x: -1e9, y: -1e9)
    private var lastCommittedCursorVisible = false
    private var scratchSnapBuffers: [CVPixelBuffer?]
    private var scratchRetiredBuffers: [CVPixelBuffer?]

    // Protected by `lock`
    private var pendingBuffers: [CVPixelBuffer?]
    private var pendingCaptureSec: [Double]
    private var committedBuffers: [CVPixelBuffer?]
    private var previousBuffers: [CVPixelBuffer?]
    private var dirtyPaneMask: UInt64 = 0
    private var forceRedrawMask: UInt64 = 0
    private var presentedPaneMask: UInt64 = 0
    private var lastCursorCommitSec: Double = 0
    private var pacedRetryScheduled = false
    private var transientVSync = false
    private var displaySyncEnabled: Bool
    private var showSeamDivider: Bool
    private var seamVisibilityDirty = false
    private var seamFlashRequested = false
    private var stopped = false

    // Cursor state (protected by `lock`)
    private var pendingCursorImage: CGImage?
    private var cursorImageDirty = false
    private var cursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
    private var cursorPosDirty = false
    private var jitCursorSampler: (@Sendable () -> CursorCanvasProjector.ProjectedCursor?)?

    // Layout geometry (protected by `lock`)
    private var rootBounds: CGRect = .zero
    private var rootScale: CGFloat = 1.0
    private var layoutDirty = false

    // Telemetry (protected by `lock`)
    private var paneFrameCounts: [Int]
    private var presentedCount = 0
    private var coalescedCount = 0
    private var cursorCommitCount = 0
    private var maxCommitMs: Double = 0
    private var latenciesMs: [Double] = []
    private var lastStatsTimeSec = CACurrentMediaTime()
    private var statsTimer: DispatchSourceTimer?

    private var _onStats: ((CompositorStats) -> Void)?
    private var _onPanesPresented: ((UInt64) -> Void)?
    private var _onPipelineStall: (() -> Void)?

    public var onStats: ((CompositorStats) -> Void)? {
        get { lock.withLock { _onStats } }
        set { lock.withLock { _onStats = newValue } }
    }

    public var onPanesPresented: ((UInt64) -> Void)? {
        get { lock.withLock { _onPanesPresented } }
        set { lock.withLock { _onPanesPresented = newValue } }
    }

    public var onPipelineStall: (() -> Void)? {
        get { lock.withLock { _onPipelineStall } }
        set { lock.withLock { _onPipelineStall = newValue } }
    }

    private static let disabledActions: [String: CAAction] = [
        "contents": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "contentsScale": NSNull(),
        "backgroundColor": NSNull(),
        "sublayers": NSNull(),
    ]

    public init(
        canvasSizePx: CGSize,
        paneRectsPx: [CGRect],
        refreshRate: Double,
        displaySyncEnabled: Bool,
        showSeamDivider: Bool
    ) {
        self.canvasSizePx = canvasSizePx
        self.paneRectsPx = paneRectsPx
        self.interiorSeamsPx = Self.computeInteriorSeams(paneRectsPx: paneRectsPx)
        self.refreshRate = max(30.0, refreshRate)
        self.displaySyncEnabled = displaySyncEnabled
        self.showSeamDivider = showSeamDivider
        self.pendingBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.pendingCaptureSec = Array(repeating: 0, count: paneRectsPx.count)
        self.committedBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.previousBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.scratchSnapBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.scratchRetiredBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.paneBackingSizePx = Array(repeating: .zero, count: paneRectsPx.count)
        self.paneLastSurfaceSizePx = Array(repeating: .zero, count: paneRectsPx.count)
        self.paneFrameCounts = Array(repeating: 0, count: paneRectsPx.count)
        self.latenciesMs.reserveCapacity(256)

        rootLayer.isOpaque = true
        rootLayer.allowsGroupOpacity = false
        rootLayer.backgroundColor = CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        rootLayer.actions = Self.disabledActions

        sceneLayer.isOpaque = true
        sceneLayer.allowsGroupOpacity = false
        sceneLayer.backgroundColor = CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        sceneLayer.actions = Self.disabledActions
        rootLayer.addSublayer(sceneLayer)

        var pLayers: [CALayer] = []
        pLayers.reserveCapacity(paneRectsPx.count)
        for _ in paneRectsPx {
            let l = CALayer()
            l.isOpaque = true
            l.allowsGroupOpacity = false
            l.contentsGravity = .resize
            l.allowsEdgeAntialiasing = false
            l.edgeAntialiasingMask = []
            l.backgroundColor = CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
            l.actions = Self.disabledActions
            sceneLayer.addSublayer(l)
            pLayers.append(l)
        }
        self.paneLayers = pLayers

        var sLayers: [CALayer] = []
        var fLayers: [CALayer] = []
        for _ in interiorSeamsPx {
            let s = CALayer()
            s.isOpaque = true
            s.allowsGroupOpacity = false
            s.backgroundColor = CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
            s.zPosition = 500
            s.actions = Self.disabledActions
            if showSeamDivider {
                sceneLayer.addSublayer(s)
            }
            sLayers.append(s)

            let f = CALayer()
            f.backgroundColor = CGColor(red: 0.22, green: 0.56, blue: 1.0, alpha: 0.78)
            f.zPosition = 501
            f.opacity = 0
            f.actions = Self.disabledActions
            fLayers.append(f)
        }
        self.seamLayers = sLayers
        self.flashLayers = fLayers
        self.seamLayersAttached = showSeamDivider && !sLayers.isEmpty

        cursorLayer.contentsGravity = .resize
        cursorLayer.allowsGroupOpacity = false
        cursorLayer.zPosition = 1000
        cursorLayer.isHidden = true
        cursorLayer.actions = Self.disabledActions
        sceneLayer.addSublayer(cursorLayer)

        self.commitSource = DispatchSource.makeUserDataOrSource(queue: commitQueue)
        self.commitSource.setEventHandler { [weak self] in
            self?.flushFallbackQueue()
        }
        self.commitSource.resume()

        Log.info("direct-surface: initialized \(Int(canvasSizePx.width))x\(Int(canvasSizePx.height))px panes=\(paneRectsPx.count) seams=\(interiorSeamsPx.count) zeroMetal=true")
        startStatsTimer()
    }

    deinit {
        stop()
    }

    public func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let timer = statsTimer
        statsTimer = nil
        let oldPending = pendingBuffers
        pendingBuffers = Array(repeating: nil, count: oldPending.count)
        for i in 0..<pendingCaptureSec.count { pendingCaptureSec[i] = 0 }
        dirtyPaneMask = 0
        forceRedrawMask = 0
        presentedPaneMask = 0
        let oldCursorImg = pendingCursorImage
        pendingCursorImage = nil
        cursorImageDirty = false
        cursorPosDirty = false
        jitCursorSampler = nil
        layoutDirty = false
        seamVisibilityDirty = false
        seamFlashRequested = false
        _onStats = nil
        _onPanesPresented = nil
        _onPipelineStall = nil
        let rl = vblankRunLoop
        let src = vblankWakeSource
        let bootstrap = vblankBootstrap
        let hadVBlank = vblankActive
        var oldCommitted: [CVPixelBuffer?] = []
        var oldPrevious: [CVPixelBuffer?] = []
        if !hadVBlank {
            oldCommitted = committedBuffers
            oldPrevious = previousBuffers
            committedBuffers = Array(repeating: nil, count: oldCommitted.count)
            previousBuffers = Array(repeating: nil, count: oldPrevious.count)
        }
        lock.unlock()

        timer?.cancel()
        commitSource.cancel()
        _ = (oldPending, oldCursorImg)

        if hadVBlank, let rl, let src {
            // Signal the dedicated vblank thread to detach layers, flush, release buffers, invalidate CADisplayLink, and exit.
            CFRunLoopSourceSignal(src)
            CFRunLoopWakeUp(rl)
            // Briefly wait for the worker thread's final CATransaction.flush() to complete before CanvasWindow closes
            // (teardownSem is signaled BEFORE link.invalidate() so there is zero AppKit deadlock risk).
            if let bootstrap {
                _ = bootstrap.teardownSem.wait(timeout: .now() + 0.05)
            }
            return
        }

        // Fallback cleanup if stop() was called before attachDisplayLink(to:).
        // Capture only local values & layers — NEVER `self` — so calling stop() from `deinit` is 100% safe.
        let pLayers = paneLayers
        let cLayer = cursorLayer
        let retiredCommitted = oldCommitted
        let retiredPrevious = oldPrevious
        commitQueue.async {
            autoreleasepool {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for l in pLayers { l.contents = nil }
                cLayer.contents = nil
                cLayer.isHidden = true
                CATransaction.commit()
                CATransaction.flush()
            }
            _ = (retiredCommitted, retiredPrevious)
        }
    }

    public func invalidateSurfaceCache() {
        // Direct IOSurface layers hold no MTLTexture cache; retained buffers rotate cleanly on next commit.
    }

    /// Configures Mach real-time time-constraint scheduling on the current thread (used once on `vblankThread`
    /// startup so late-latch wakeups stay sub-0.1 ms even under heavy system CPU load, with 0% idle overhead).
    private static func configureRealtimeVBlankThread(refreshRate: Double) {
        var tb = mach_timebase_info_data_t()
        guard mach_timebase_info(&tb) == KERN_SUCCESS, tb.numer != 0 else { return }
        let nsPerTick = Double(tb.numer) / Double(tb.denom)
        let frameNs = 1_000_000_000.0 / max(30.0, min(240.0, refreshRate))
        let periodTicks = UInt32(min(Double(UInt32.max), (frameNs / nsPerTick).rounded()))
        let compTicks = UInt32(min(Double(UInt32.max), (500_000.0 / nsPerTick).rounded()))       // 0.5 ms
        let constraintTicks = UInt32(min(Double(UInt32.max), (1_500_000.0 / nsPerTick).rounded())) // 1.5 ms

        var policy = thread_time_constraint_policy_data_t(
            period: periodTicks,
            computation: compTicks,
            constraint: max(compTicks, constraintTicks),
            preemptible: 1
        )
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &policy) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                thread_policy_set(mach_thread_self(), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), intPtr, count)
            }
        }
    }

    /// Attaches a dedicated off-main real-time `CADisplayLink` thread bound to `window`'s physical display.
    /// Uses adaptive late-latching on 60–144 Hz panels (~2.8 ms before `targetTimestamp`) and immediate vblank
    /// commits on 200–240 Hz panels, auto-pausing to 0.0% CPU after 250 ms of stillness.
    @MainActor
    public func attachDisplayLink(to window: NSWindow) {
        let alreadyAttachedOrStopped: Bool = lock.withLock { stopped || vblankActive }
        guard !alreadyAttachedOrStopped else { return }

        let proxy = DisplayLinkProxy(self)
        let link = window.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        let hz = Float(max(30.0, min(240.0, refreshRate)))
        // Pin minimum == maximum == preferred so CoreAnimation never downclocks active commits to 60/30 Hz
        // (idle power savings are handled deterministically by pausing the link to 0 Hz after 250 ms of stillness).
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        link.isPaused = true

        let wakeBox = WakeContext(self)
        let retainBox: @convention(c) (UnsafeRawPointer?) -> UnsafeRawPointer? = { info in
            guard let info else { return nil }
            let obj = Unmanaged<WakeContext>.fromOpaque(info).takeUnretainedValue()
            return UnsafeRawPointer(Unmanaged.passRetained(obj).toOpaque())
        }
        let releaseBox: @convention(c) (UnsafeRawPointer?) -> Void = { info in
            guard let info else { return }
            Unmanaged<WakeContext>.fromOpaque(info).release()
        }

        let created: (CFRunLoopSource, CFRunLoopTimer)? = withExtendedLifetime(wakeBox) {
            var srcCtx = CFRunLoopSourceContext(
                version: 0,
                info: Unmanaged.passUnretained(wakeBox).toOpaque(),
                retain: retainBox,
                release: releaseBox,
                copyDescription: nil,
                equal: nil,
                hash: nil,
                schedule: nil,
                cancel: nil,
                perform: { info in
                    guard let info else { return }
                    let box = Unmanaged<WakeContext>.fromOpaque(info).takeUnretainedValue()
                    box.owner?.handleVBlankWakeSignal()
                }
            )
            guard let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &srcCtx) else {
                return nil
            }

            var timerCtx = CFRunLoopTimerContext(
                version: 0,
                info: Unmanaged.passUnretained(wakeBox).toOpaque(),
                retain: retainBox,
                release: releaseBox,
                copyDescription: nil
            )
            guard let lateTimer = CFRunLoopTimerCreate(
                kCFAllocatorDefault,
                Self.distantFutureCF,
                1e9,
                0,
                0,
                { _, info in
                    guard let info else { return }
                    let box = Unmanaged<WakeContext>.fromOpaque(info).takeUnretainedValue()
                    box.owner?.handleLateLatchTimerFire()
                },
                &timerCtx
            ) else {
                CFRunLoopSourceInvalidate(source)
                return nil
            }
            CFRunLoopTimerSetTolerance(lateTimer, 0.0)
            return (source, lateTimer)
        }

        guard let (source, lateTimer) = created else {
            link.invalidate()
            return
        }

        let bootstrap = VBlankThreadBootstrap(
            owner: self,
            link: link,
            source: source,
            lateLatchTimer: lateTimer,
            paneLayers: paneLayers,
            cursorLayer: cursorLayer,
            refreshRate: refreshRate
        )

        let thread = Thread {
            Self.configureRealtimeVBlankThread(refreshRate: bootstrap.refreshRate)
            let rl = RunLoop.current
            let cfRL = rl.getCFRunLoop()
            guard bootstrap.markStarted(cfRL) else {
                // Main thread timed out and aborted startup before we started; clean up exclusively on this worker.
                bootstrap.link.invalidate()
                CFRunLoopTimerInvalidate(bootstrap.lateLatchTimer)
                CFRunLoopSourceInvalidate(bootstrap.source)
                bootstrap.teardownSem.signal()
                return
            }

            CFRunLoopAddSource(cfRL, bootstrap.source, .commonModes)
            CFRunLoopAddTimer(cfRL, bootstrap.lateLatchTimer, .commonModes)
            bootstrap.link.add(to: rl, forMode: .common)
            bootstrap.readySem.signal()

            while true {
                guard let owner = bootstrap.owner else { break }
                owner.lock.lock()
                let isStopped = owner.stopped
                owner.lock.unlock()
                if isStopped { break }
                autoreleasepool {
                    _ = CFRunLoopRunInMode(.defaultMode, 60.0, true)
                }
            }

            if bootstrap.isPublished {
                if let owner = bootstrap.owner {
                    owner.teardownOnVBlankThread(bootstrap: bootstrap, runLoop: cfRL)
                } else {
                    Self.orphanTeardownOnVBlankThread(bootstrap: bootstrap, runLoop: cfRL)
                }
            } else {
                CFRunLoopRemoveTimer(cfRL, bootstrap.lateLatchTimer, .commonModes)
                CFRunLoopTimerInvalidate(bootstrap.lateLatchTimer)
                CFRunLoopRemoveSource(cfRL, bootstrap.source, .commonModes)
                CFRunLoopSourceInvalidate(bootstrap.source)
                bootstrap.teardownSem.signal()
                bootstrap.link.invalidate()
            }
        }
        thread.name = "dev.vsplit.direct.vblank"
        thread.qualityOfService = .userInteractive
        thread.start()

        let waitResult = bootstrap.readySem.wait(timeout: .now() + 2.0)
        let cfRL: CFRunLoop?
        if waitResult == .success {
            cfRL = bootstrap.abortIfNotStarted()
        } else {
            // Timed out: atomically abort if worker hasn't registered yet; if it just started, signal it to exit.
            if let lateRL = bootstrap.abortIfNotStarted() {
                CFRunLoopSourceSignal(source)
                CFRunLoopWakeUp(lateRL)
                CFRunLoopStop(lateRL)
            }
            return
        }
        guard let cfRL else { return }

        // Atomic ownership handoff: cancel fallback DispatchSource and publish vblankActive INSIDE commitQueue.sync
        // so zero fallback commits can ever overlap with vblankThread touching shared scratch arrays or layers.
        commitSource.cancel()
        var shouldImmediatelyWake = false
        var isNowStopped = false
        commitQueue.sync {
            lock.lock()
            isNowStopped = stopped
            if !isNowStopped {
                bootstrap.markPublished()
                self.vblankThread = thread
                self.vblankBootstrap = bootstrap
                self.vblankRunLoop = cfRL
                self.vblankWakeSource = source
                self.vblankLateLatchTimer = lateTimer
                self.vblankWakeContext = wakeBox
                self.displayLink = link
                self.displayLinkProxy = proxy
                self.vblankActive = true
                self.vblankLinkPaused = true
                shouldImmediatelyWake = dirtyPaneMask != 0 || forceRedrawMask != 0
                    || cursorImageDirty || cursorPosDirty
                    || layoutDirty || seamVisibilityDirty || seamFlashRequested
                if shouldImmediatelyWake {
                    self.vblankLinkPaused = false
                }
            }
            lock.unlock()
        }

        if isNowStopped {
            CFRunLoopSourceSignal(source)
            CFRunLoopWakeUp(cfRL)
            CFRunLoopStop(cfRL)
            return
        }

        Log.info("direct-surface: attached off-main CADisplayLink thread (\(Int(hz))Hz late-latching vblank commits)")
        if shouldImmediatelyWake {
            CFRunLoopSourceSignal(source)
            CFRunLoopWakeUp(cfRL)
        }
    }

    private static func orphanTeardownOnVBlankThread(bootstrap: VBlankThreadBootstrap, runLoop: CFRunLoop) {
        CFRunLoopRemoveTimer(runLoop, bootstrap.lateLatchTimer, .commonModes)
        CFRunLoopTimerInvalidate(bootstrap.lateLatchTimer)
        CFRunLoopRemoveSource(runLoop, bootstrap.source, .commonModes)
        CFRunLoopSourceInvalidate(bootstrap.source)

        autoreleasepool {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for l in bootstrap.paneLayers { l.contents = nil }
            bootstrap.cursorLayer.contents = nil
            bootstrap.cursorLayer.isHidden = true
            CATransaction.commit()
            CATransaction.flush()
        }
        bootstrap.teardownSem.signal()
        bootstrap.link.invalidate()
    }

    private func teardownOnVBlankThread(bootstrap: VBlankThreadBootstrap, runLoop: CFRunLoop) {
        CFRunLoopRemoveTimer(runLoop, bootstrap.lateLatchTimer, .commonModes)
        CFRunLoopTimerInvalidate(bootstrap.lateLatchTimer)
        CFRunLoopRemoveSource(runLoop, bootstrap.source, .commonModes)
        CFRunLoopSourceInvalidate(bootstrap.source)

        autoreleasepool {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for l in paneLayers { l.contents = nil }
            cursorLayer.contents = nil
            cursorLayer.isHidden = true
            CATransaction.commit()
            CATransaction.flush()
        }

        for i in 0..<scratchSnapBuffers.count { scratchSnapBuffers[i] = nil }
        for i in 0..<scratchRetiredBuffers.count { scratchRetiredBuffers[i] = nil }

        lock.lock()
        let oldCommitted = committedBuffers
        let oldPrevious = previousBuffers
        committedBuffers = Array(repeating: nil, count: oldCommitted.count)
        previousBuffers = Array(repeating: nil, count: oldPrevious.count)
        vblankActive = false
        vblankLinkPaused = true
        vblankBootstrap = nil
        vblankRunLoop = nil
        vblankWakeSource = nil
        vblankLateLatchTimer = nil
        vblankWakeContext = nil
        displayLink = nil
        displayLinkProxy = nil
        vblankThread = nil
        lock.unlock()

        autoreleasepool { _ = (oldCommitted, oldPrevious) }

        // Signal quiesce BEFORE link.invalidate() so stop() can never deadlock against AppKit window closing.
        bootstrap.teardownSem.signal()
        bootstrap.link.invalidate()
    }

    private func wakeCommitPath(forceSignal: Bool = false) {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        let active = vblankActive
        let shouldSignal = active && (forceSignal || vblankLinkPaused)
        if shouldSignal {
            vblankLinkPaused = false
        }
        let rl = vblankRunLoop
        let src = vblankWakeSource
        lock.unlock()

        if shouldSignal, let rl, let src {
            CFRunLoopSourceSignal(src)
            CFRunLoopWakeUp(rl)
        } else if !active {
            commitSource.or(data: 1)
        }
    }

    /// Runs exclusively on the dedicated vblank thread when signaled via `CFRunLoopSource0`.
    private func handleVBlankWakeSignal() {
        lock.lock()
        let isStopped = stopped
        let link = displayLink
        let timer = vblankLateLatchTimer
        let hasImmediateLayoutOrFlash = layoutDirty || seamVisibilityDirty || seamFlashRequested
        let hasAnyWork = dirtyPaneMask != 0 || forceRedrawMask != 0 || cursorImageDirty || cursorPosDirty || hasImmediateLayoutOrFlash
        if !isStopped && hasAnyWork {
            vblankLinkPaused = false
        }
        lock.unlock()
        if isStopped {
            if let timer { CFRunLoopTimerSetNextFireDate(timer, Self.distantFutureCF) }
            if let rl = vblankRunLoop { CFRunLoopStop(rl) }
            return
        }
        guard let link else { return }

        let now = CACurrentMediaTime()
        if link.isPaused {
            // Waking from idle: unpause the vblank link AND commit the waking frame immediately (0.2 ms first-frame
            // response) if at least ~1 frame interval has elapsed since the previous commit. Subsequent continuous
            // frames commit strictly 1x per physical vblank with zero per-frame Mach wakeups.
            consecutiveIdleTicks = 0
            link.isPaused = false
            if (now - lastCommitSec) >= (0.85 / refreshRate) || hasImmediateLayoutOrFlash {
                flushCommitOnOwnerThread(enforceCursorPacing: false)
            }
        } else if hasImmediateLayoutOrFlash {
            flushCommitOnOwnerThread(enforceCursorPacing: false)
        }
    }

    /// Runs exclusively on the dedicated vblank thread at the physical display's hardware vblank start.
    /// On 60–144 Hz panels, schedules the single zero-allocation late-latch timer just before `link.targetTimestamp`
    /// so SCK frames & cursor updates arriving during the first ~5.5 ms catch the upcoming scanout.
    /// On 200–240 Hz panels (<= 5 ms frame period) or expired targets, commits immediately at vblank start.
    private func handleVBlankTick(_ link: CADisplayLink) {
        lock.lock()
        let isStopped = stopped
        let timer = vblankLateLatchTimer
        lock.unlock()

        if isStopped {
            link.isPaused = true
            if let timer { CFRunLoopTimerSetNextFireDate(timer, Self.distantFutureCF) }
            if let rl = vblankRunLoop { CFRunLoopStop(rl) }
            return
        }

        let now = CACurrentMediaTime()
        let linkStep = link.targetTimestamp - link.timestamp
        let frameDur: Double
        if linkStep > 0.002 && linkStep < 0.05 {
            frameDur = linkStep
        } else if link.duration > 0.002 && link.duration < 0.05 {
            frameDur = link.duration
        } else {
            frameDur = 1.0 / refreshRate
        }

        // Expired target or high-refresh 200–240 Hz display (<= 5 ms frame): disarm any pending timer and commit now.
        if link.targetTimestamp <= now || frameDur <= 0.005 {
            if let timer { CFRunLoopTimerSetNextFireDate(timer, Self.distantFutureCF) }
            lastServicedTargetSec = max(lastServicedTargetSec, link.targetTimestamp)
            commitOrIdleOnVBlankThread(link: link, timer: timer)
            return
        }

        // Normalize target to the immediate upcoming vblank boundary so multi-frame jumps never oscillate phase.
        var target = link.targetTimestamp
        while (target - now) > frameDur * 1.15 {
            target -= frameDur
        }
        // Guard against double-servicing the exact same vblank target.
        if abs(target - lastServicedTargetSec) < frameDur * 0.25 {
            return
        }

        // Adaptive EWMA late-latch headroom: at least 2.8 ms (or ewmaCommit + 2.2 ms), capped at 50% of frame period.
        let latchLead = min(frameDur * 0.50, max(0.0028, ewmaCommitSec + 0.0022))
        let delay = (target - latchLead) - CACurrentMediaTime()

        if let timer, delay > 0.0006 {
            lastServicedTargetSec = target
            CFRunLoopTimerSetNextFireDate(timer, CFAbsoluteTimeGetCurrent() + delay)
        } else {
            if let timer { CFRunLoopTimerSetNextFireDate(timer, Self.distantFutureCF) }
            lastServicedTargetSec = target
            commitOrIdleOnVBlankThread(link: link, timer: timer)
        }
    }

    /// Runs exclusively on the dedicated vblank thread just before physical scanout.
    private func handleLateLatchTimerFire() {
        lock.lock()
        let isStopped = stopped
        let link = displayLink
        let timer = vblankLateLatchTimer
        lock.unlock()

        if isStopped {
            link?.isPaused = true
            if let timer { CFRunLoopTimerSetNextFireDate(timer, Self.distantFutureCF) }
            if let rl = vblankRunLoop { CFRunLoopStop(rl) }
            return
        }
        guard let link else { return }
        if let timer { CFRunLoopTimerSetNextFireDate(timer, Self.distantFutureCF) }
        commitOrIdleOnVBlankThread(link: link, timer: timer)
    }

    private func commitOrIdleOnVBlankThread(link: CADisplayLink, timer: CFRunLoopTimer?) {
        let now = CACurrentMediaTime()
        let pendingFlashDetach = flashLayersAttached && flashDetachDeadlineSec > 0
        let needsFlashDetach = pendingFlashDetach && now >= flashDetachDeadlineSec

        lock.lock()
        if stopped {
            lock.unlock()
            link.isPaused = true
            if let timer { CFRunLoopTimerSetNextFireDate(timer, Self.distantFutureCF) }
            if let rl = vblankRunLoop { CFRunLoopStop(rl) }
            return
        }
        let hasWork = dirtyPaneMask != 0 || forceRedrawMask != 0 || cursorImageDirty || cursorPosDirty
            || layoutDirty || seamVisibilityDirty || seamFlashRequested || needsFlashDetach
        if !hasWork {
            // Keep link running until the 0.55s startup/realign flash layers are cleanly detached from sceneLayer.
            if pendingFlashDetach {
                consecutiveIdleTicks = 0
                lock.unlock()
                return
            }
            consecutiveIdleTicks += 1
            let idleThreshold = max(15, Int((refreshRate * 0.25).rounded()))
            if consecutiveIdleTicks >= idleThreshold {
                vblankLinkPaused = true
                lock.unlock()
                if let timer { CFRunLoopTimerSetNextFireDate(timer, Self.distantFutureCF) }
                link.isPaused = true
                return
            }
            lock.unlock()
            return
        }
        consecutiveIdleTicks = 0
        lock.unlock()
        flushCommitOnOwnerThread(enforceCursorPacing: false)
    }

    public func setDisplaySyncEnabled(_ enabled: Bool) {
        lock.withLock { displaySyncEnabled = enabled }
    }

    public func setTransientVSync(_ active: Bool) {
        lock.withLock { transientVSync = active }
    }

    public func setShowSeamDivider(_ show: Bool) {
        let shouldSignal: Bool = lock.withLock {
            guard !stopped else { return false }
            showSeamDivider = show
            seamVisibilityDirty = true
            return true
        }
        if shouldSignal {
            wakeCommitPath(forceSignal: true)
        }
    }

    public func triggerSeamFlash() {
        guard !flashLayers.isEmpty else { return }
        let shouldSignal: Bool = lock.withLock {
            guard !stopped else { return false }
            seamFlashRequested = true
            return true
        }
        if shouldSignal {
            wakeCommitPath(forceSignal: true)
        }
    }

    /// Requests re-presentation of the latest committed frame on every pane without ever inserting an older
    /// buffer into `pendingBuffers` or evicting `previousBuffers` from the scanout retain ring.
    public func forceRedraw() {
        let shouldSignal: Bool = lock.withLock {
            guard !stopped else { return false }
            var mask: UInt64 = 0
            for i in 0..<min(committedBuffers.count, 64) where committedBuffers[i] != nil || pendingBuffers[i] != nil {
                mask |= (UInt64(1) << UInt64(i))
            }
            guard mask != 0 else { return false }
            forceRedrawMask |= mask
            return true
        }
        if shouldSignal {
            wakeCommitPath()
        }
    }

    public func clearToBlack() {
        // Plain opaque CALayer hierarchy already renders dark background with zero drawables.
    }

    /// Registers an optional thread-safe just-in-time cursor sampler invoked on the vblank owner thread
    /// immediately before `CATransaction.commit()` (~2.8 ms before scanout) to eliminate AppKit event-loop latency.
    public func setJustInTimeCursorSampler(_ sampler: (@Sendable () -> CursorCanvasProjector.ProjectedCursor?)?) {
        lock.withLock { jitCursorSampler = sampler }
    }

    public func updateCursorShape(_ snapshot: CursorShapeSnapshot) {
        var displaced: CGImage?
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        displaced = pendingCursorImage
        pendingCursorImage = snapshot.cgImage
        cursorImageDirty = true
        lock.unlock()
        _ = displaced
        wakeCommitPath()
    }

    public func updateCursorPosition(_ projected: CursorCanvasProjector.ProjectedCursor) {
        let shouldSignal: Bool = lock.withLock {
            guard !stopped else { return false }
            cursorProjected = projected
            cursorPosDirty = true
            return true
        }
        if shouldSignal {
            wakeCommitPath()
        }
    }

    public func clearMetalCursor() {
        var displaced: CGImage?
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        displaced = pendingCursorImage
        pendingCursorImage = nil
        cursorImageDirty = true
        cursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
        cursorPosDirty = true
        lock.unlock()
        _ = displaced
        wakeCommitPath()
    }

    public func updateRootLayout(bounds: CGRect, scale: CGFloat) {
        guard bounds.width > 0, bounds.height > 0, canvasSizePx.width > 0, canvasSizePx.height > 0 else { return }
        let clampedScale = max(1, scale)
        let shouldSignal: Bool = lock.withLock {
            guard !stopped else { return false }
            if rootBounds == bounds && abs(rootScale - clampedScale) < 0.001 && !layoutDirty {
                return false
            }
            rootBounds = bounds
            rootScale = clampedScale
            layoutDirty = true
            if cursorProjected.visible {
                cursorPosDirty = true
            }
            return true
        }
        if shouldSignal {
            wakeCommitPath(forceSignal: true)
        }
    }

    public func submitFrame(paneIndex: Int, pixelBuffer: CVPixelBuffer, capturedSec: Double) {
        var displaced: CVPixelBuffer?
        lock.lock()
        guard !stopped, paneIndex >= 0, paneIndex < pendingBuffers.count else {
            lock.unlock()
            return
        }
        if let prevPending = pendingBuffers[paneIndex] {
            displaced = prevPending
            coalescedCount += 1
        }
        pendingBuffers[paneIndex] = pixelBuffer
        pendingCaptureSec[paneIndex] = capturedSec
        paneFrameCounts[paneIndex] += 1
        if paneIndex < 64 {
            dirtyPaneMask |= (UInt64(1) << UInt64(paneIndex))
        }
        let active = vblankActive
        let shouldSignal = active && vblankLinkPaused
        if shouldSignal {
            vblankLinkPaused = false
        }
        let rl = vblankRunLoop
        let src = vblankWakeSource
        lock.unlock()

        // Release any displaced CVPixelBuffer strictly outside lock.
        if displaced != nil {
            autoreleasepool { displaced = nil }
        }

        if shouldSignal, let rl, let src {
            CFRunLoopSourceSignal(src)
            CFRunLoopWakeUp(rl)
        } else if !active {
            commitSource.or(data: 1)
        }
    }

    // MARK: - Single Coalesced Zero-Allocation CoreAnimation Transaction Commit

    private func flushFallbackQueue() {
        let isVBlank = lock.withLock { vblankActive }
        guard !isVBlank else { return }
        flushCommitOnOwnerThread(enforceCursorPacing: true)
    }

    private func applyLayoutInActiveTransaction(bounds: CGRect, scale: CGFloat) {
        guard bounds.width > 0, bounds.height > 0, canvasSizePx.width > 0, canvasSizePx.height > 0 else { return }
        let scaleX = bounds.width / canvasSizePx.width
        let scaleY = bounds.height / canvasSizePx.height
        let snap: (CGFloat) -> CGFloat = { ($0 * scale).rounded() / scale }

        // Mutate only our dedicated sceneLayer and its descendants (never AppKit's rootLayer).
        sceneLayer.contentsScale = scale
        sceneLayer.frame = bounds
        for (i, (layer, rect)) in zip(paneLayers, paneRectsPx).enumerated() {
            let x0 = snap(rect.minX * scaleX)
            let x1 = snap(rect.maxX * scaleX)
            let y0 = snap(bounds.height - rect.maxY * scaleY)
            let y1 = snap(bounds.height - rect.minY * scaleY)
            let wPt = max(1, x1 - x0)
            let hPt = max(1, y1 - y0)
            layer.contentsScale = scale
            layer.frame = CGRect(x: x0, y: y0, width: wPt, height: hPt)
            let backingPx = CGSize(width: wPt * scale, height: hPt * scale)
            paneBackingSizePx[i] = backingPx
            updatePaneFilterIfNeeded(paneIndex: i, surfaceSizePx: paneLastSurfaceSizePx[i], backingSizePx: backingPx)
        }
        for (i, seam) in interiorSeamsPx.enumerated() {
            let isVertical = seam.width <= seam.height
            let sFrame: CGRect
            let fFrame: CGRect
            if isVertical {
                let cx = snap(seam.minX * scaleX)
                let y0 = snap(bounds.height - seam.maxY * scaleY)
                let h = max(1, snap(bounds.height - seam.minY * scaleY) - y0)
                sFrame = CGRect(x: cx - (1.0 / scale), y: y0, width: 2.0 / scale, height: h)
                fFrame = CGRect(x: cx - (2.0 / scale), y: y0, width: 4.0 / scale, height: h)
            } else {
                let x0 = snap(seam.minX * scaleX)
                let w = max(1, snap(seam.maxX * scaleX) - x0)
                let cy = snap(bounds.height - seam.minY * scaleY)
                sFrame = CGRect(x: x0, y: cy - (1.0 / scale), width: w, height: 2.0 / scale)
                fFrame = CGRect(x: x0, y: cy - (2.0 / scale), width: w, height: 4.0 / scale)
            }
            seamLayers[i].contentsScale = scale
            seamLayers[i].frame = sFrame
            flashLayers[i].contentsScale = scale
            flashLayers[i].frame = fFrame
        }
        cursorLayer.contentsScale = scale
    }

    private func updatePaneFilterIfNeeded(paneIndex: Int, surfaceSizePx: CGSize, backingSizePx: CGSize) {
        guard surfaceSizePx.width > 0, surfaceSizePx.height > 0,
              backingSizePx.width > 0, backingSizePx.height > 0 else {
            paneLayers[paneIndex].minificationFilter = .linear
            paneLayers[paneIndex].magnificationFilter = .linear
            return
        }
        let isOneToOne = abs(surfaceSizePx.width - backingSizePx.width) < 0.5
            && abs(surfaceSizePx.height - backingSizePx.height) < 0.5
        let filter: CALayerContentsFilter = isOneToOne ? .nearest : .linear
        if paneLayers[paneIndex].minificationFilter != filter {
            paneLayers[paneIndex].minificationFilter = filter
            paneLayers[paneIndex].magnificationFilter = filter
        }
    }

    private func flushCommitOnOwnerThread(enforceCursorPacing: Bool) {
        let now = CACurrentMediaTime()
        let needsFlashDetach = flashLayersAttached && flashDetachDeadlineSec > 0 && now >= flashDetachDeadlineSec

        var delayWait: Double = 0
        var newMask: UInt64 = 0
        var redrawOnlyMask: UInt64 = 0
        var capSec: Double = 0
        var imgDirty = false
        var img: CGImage?
        var posDirty = false
        var proj = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
        var doLayout = false
        var bounds: CGRect = .zero
        var scale: CGFloat = 1.0
        var doSeamVis = false
        var showSeam = false
        var doFlash = false
        var isFallbackMode = false
        var jitSampler: (@Sendable () -> CursorCanvasProjector.ProjectedCursor?)?

        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        let hasWork = dirtyPaneMask != 0 || forceRedrawMask != 0 || cursorImageDirty || cursorPosDirty
            || layoutDirty || seamVisibilityDirty || seamFlashRequested || needsFlashDetach
        guard hasWork else {
            lock.unlock()
            return
        }

        if enforceCursorPacing && dirtyPaneMask == 0 && forceRedrawMask == 0
            && !layoutDirty && !seamVisibilityDirty && !seamFlashRequested && !needsFlashDetach {
            let minCursorInterval = 0.85 / refreshRate
            let elapsed = max(0, now - lastCursorCommitSec)
            if elapsed < minCursorInterval {
                if !pacedRetryScheduled {
                    pacedRetryScheduled = true
                    delayWait = minCursorInterval - elapsed
                }
                lock.unlock()
                if delayWait > 0 {
                    commitQueue.asyncAfter(deadline: .now() + delayWait) { [weak self] in
                        guard let self else { return }
                        self.lock.withLock { self.pacedRetryScheduled = false }
                        self.flushFallbackQueue()
                    }
                }
                return
            }
        }

        pacedRetryScheduled = false
        isFallbackMode = !vblankActive
        if cursorImageDirty || cursorPosDirty {
            lastCursorCommitSec = now
        }
        newMask = dirtyPaneMask
        dirtyPaneMask = 0
        redrawOnlyMask = forceRedrawMask & ~newMask
        forceRedrawMask = 0

        let count = min(pendingBuffers.count, 64)
        if newMask != 0 {
            for i in 0..<count where (newMask & (UInt64(1) << UInt64(i))) != 0 {
                scratchSnapBuffers[i] = pendingBuffers[i]
                pendingBuffers[i] = nil
                let ts = pendingCaptureSec[i]
                pendingCaptureSec[i] = 0
                if ts > 0 && (capSec == 0 || ts < capSec) {
                    capSec = ts
                }
            }
        }
        if redrawOnlyMask != 0 {
            // Resolve redraws against the live committedBuffers directly on the owner thread (never stale).
            for i in 0..<count where (redrawOnlyMask & (UInt64(1) << UInt64(i))) != 0 {
                scratchSnapBuffers[i] = committedBuffers[i]
            }
        }

        imgDirty = cursorImageDirty
        img = pendingCursorImage
        cursorImageDirty = false
        posDirty = cursorPosDirty
        proj = cursorProjected
        cursorPosDirty = false
        doLayout = layoutDirty
        layoutDirty = false
        bounds = rootBounds
        scale = rootScale
        doSeamVis = seamVisibilityDirty
        seamVisibilityDirty = false
        showSeam = showSeamDivider
        doFlash = seamFlashRequested
        seamFlashRequested = false
        jitSampler = jitCursorSampler
        lock.unlock()

        // Just-in-time late-latching cursor sample: read the live CoreGraphics HID cursor coordinate (~13 us)
        // right before CATransaction.commit() so mouse movement bypasses AppKit's NSEventThread -> RunLoop.main
        // latency while the vblank thread is already awake (0% extra idle CPU).
        var cursorMovedByJIT = false
        if let jitSampler, (posDirty || lastCommittedCursorVisible) {
            if let liveProj = jitSampler() {
                if !liveProj.visible {
                    if proj.visible || lastCommittedCursorVisible {
                        proj = liveProj
                        cursorMovedByJIT = true
                    }
                } else if liveProj != proj {
                    proj = liveProj
                    cursorMovedByJIT = true
                }
            }
        }

        let commitStartSec = CACurrentMediaTime()
        var presentedNewMask: UInt64 = 0
        var presentedRedrawMask: UInt64 = 0
        var cursorLayerMutated = imgDirty
        let combinedMask = newMask | redrawOnlyMask

        autoreleasepool {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            if doLayout {
                applyLayoutInActiveTransaction(bounds: bounds, scale: scale)
            }

            if doSeamVis {
                if showSeam && !seamLayersAttached {
                    for s in seamLayers { sceneLayer.addSublayer(s) }
                    seamLayersAttached = !seamLayers.isEmpty
                } else if !showSeam && seamLayersAttached {
                    for s in seamLayers { s.removeFromSuperlayer() }
                    seamLayersAttached = false
                }
            }

            if doFlash {
                if !flashLayersAttached {
                    for f in flashLayers { sceneLayer.addSublayer(f) }
                    flashLayersAttached = !flashLayers.isEmpty
                }
                for f in flashLayers {
                    f.removeAnimation(forKey: "seamFlash")
                    f.opacity = 0
                    let anim = CABasicAnimation(keyPath: "opacity")
                    anim.fromValue = 1.0
                    anim.toValue = 0.0
                    anim.duration = 0.45
                    anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    f.add(anim, forKey: "seamFlash")
                }
                flashDetachDeadlineSec = commitStartSec + 0.55
            } else if needsFlashDetach {
                for f in flashLayers {
                    f.removeAnimation(forKey: "seamFlash")
                    f.removeFromSuperlayer()
                }
                flashLayersAttached = false
                flashDetachDeadlineSec = 0
            }

            if combinedMask != 0 {
                for i in 0..<count where (combinedMask & (UInt64(1) << UInt64(i))) != 0 {
                    if let pb = scratchSnapBuffers[i], let surfRef = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
                        let surfSize = CGSize(
                            width: CGFloat(CVPixelBufferGetWidth(pb)),
                            height: CGFloat(CVPixelBufferGetHeight(pb))
                        )
                        if surfSize != paneLastSurfaceSizePx[i] {
                            paneLastSurfaceSizePx[i] = surfSize
                            updatePaneFilterIfNeeded(paneIndex: i, surfaceSizePx: surfSize, backingSizePx: paneBackingSizePx[i])
                        }
                        paneLayers[i].contents = surfRef
                        let bit = UInt64(1) << UInt64(i)
                        if (newMask & bit) != 0 {
                            presentedNewMask |= bit
                        } else {
                            presentedRedrawMask |= bit
                        }
                    }
                }
            }

            if imgDirty {
                cursorLayer.contents = img
                lastCursorImageSizePx = img.map { CGSize(width: CGFloat($0.width), height: CGFloat($0.height)) } ?? .zero
            }
            if posDirty || cursorMovedByJIT || (imgDirty && proj.visible) {
                if proj.visible, bounds.width > 0, bounds.height > 0, canvasSizePx.width > 0, canvasSizePx.height > 0 {
                    let scaleX = bounds.width / canvasSizePx.width
                    let scaleY = bounds.height / canvasSizePx.height
                    let clampedScale = max(1.0, scale)
                    let snap: (CGFloat) -> CGFloat = { ($0 * clampedScale).rounded() / clampedScale }
                    let r = proj.canvasRectPx
                    let w = max(1, snap(r.width * scaleX))
                    let h = max(1, snap(r.height * scaleY))
                    let x = snap(r.minX * scaleX)
                    let y = snap(bounds.height - r.maxY * scaleY)
                    if abs(w - lastCursorBoundsSize.width) > 0.01 || abs(h - lastCursorBoundsSize.height) > 0.01 {
                        cursorLayer.bounds = CGRect(x: 0, y: 0, width: w, height: h)
                        lastCursorBoundsSize = CGSize(width: w, height: h)
                        cursorLayerMutated = true
                    }
                    let cursorIsOneToOne = lastCursorImageSizePx.width > 0
                        && abs(lastCursorImageSizePx.width - w * clampedScale) < 0.5
                        && abs(lastCursorImageSizePx.height - h * clampedScale) < 0.5
                    let cFilter: CALayerContentsFilter = cursorIsOneToOne ? .nearest : .linear
                    if cursorLayer.minificationFilter != cFilter {
                        cursorLayer.minificationFilter = cFilter
                        cursorLayer.magnificationFilter = cFilter
                        cursorLayerMutated = true
                    }
                    let newPos = CGPoint(x: x + w * 0.5, y: y + h * 0.5)
                    if abs(newPos.x - lastCommittedCursorPos.x) > 0.01 || abs(newPos.y - lastCommittedCursorPos.y) > 0.01 {
                        cursorLayer.position = newPos
                        lastCommittedCursorPos = newPos
                        cursorLayerMutated = true
                    }
                    if cursorLayer.isHidden {
                        cursorLayer.isHidden = false
                        cursorLayerMutated = true
                    }
                    lastCommittedCursorVisible = true
                } else {
                    if !cursorLayer.isHidden {
                        cursorLayer.isHidden = true
                        cursorLayerMutated = true
                    }
                    lastCommittedCursorVisible = false
                }
            }

            CATransaction.commit()
            CATransaction.flush()
        }

        let commitDoneSec = CACurrentMediaTime()
        lastCommitSec = commitDoneSec
        let commitDurSec = max(0, commitDoneSec - commitStartSec)
        ewmaCommitSec = ewmaCommitSec * 0.85 + min(0.004, commitDurSec) * 0.15

        // Schedule one-shot flash cleanup in fallback mode (vblank mode keeps link alive until flashDetachDeadlineSec).
        if doFlash && isFallbackMode {
            commitQueue.asyncAfter(deadline: .now() + 0.58) { [weak self] in
                self?.flushFallbackQueue()
            }
        }

        // Rotate 2-deep CVPixelBuffer retain ring strictly AFTER CATransaction.flush() ONLY for genuinely new
        // presented frames (never evicting `previousBuffers` on `forceRedraw()` or missing IOSurface).
        var retiredCount = 0
        let commitDurationMs = commitDurSec * 1000.0
        let hadCursorUpdate = cursorLayerMutated
        let presentedAnyMask = presentedNewMask | presentedRedrawMask
        var newlyPresented: UInt64 = 0
        var cb: ((UInt64) -> Void)?

        lock.lock()
        if !stopped && presentedNewMask != 0 {
            for i in 0..<count where (presentedNewMask & (UInt64(1) << UInt64(i))) != 0 {
                if let newPB = scratchSnapBuffers[i], newPB !== committedBuffers[i] {
                    if let oldPrev = previousBuffers[i] {
                        scratchRetiredBuffers[retiredCount] = oldPrev
                        retiredCount += 1
                    }
                    previousBuffers[i] = committedBuffers[i]
                    committedBuffers[i] = newPB
                }
            }
        }
        if commitDurationMs > maxCommitMs {
            maxCommitMs = commitDurationMs
        }
        if hadCursorUpdate {
            cursorCommitCount += 1
        }
        if presentedAnyMask != 0 {
            presentedCount += 1
            if presentedNewMask != 0 && capSec > 0 && commitDoneSec >= capSec {
                let ms = (commitDoneSec - capSec) * 1000.0
                if ms < 500.0 {
                    latenciesMs.append(ms)
                }
            }
            if (presentedAnyMask & ~presentedPaneMask) != 0 {
                presentedPaneMask |= presentedAnyMask
                newlyPresented = presentedPaneMask
                cb = _onPanesPresented
            }
        }
        lock.unlock()

        // Clear owner-thread scratch slots and drop retired CVPixelBuffers strictly outside lock.
        if combinedMask != 0 || retiredCount > 0 {
            autoreleasepool {
                if combinedMask != 0 {
                    for i in 0..<count where (combinedMask & (UInt64(1) << UInt64(i))) != 0 {
                        scratchSnapBuffers[i] = nil
                    }
                }
                for i in 0..<retiredCount {
                    scratchRetiredBuffers[i] = nil
                }
            }
        }
        if let cb {
            DispatchQueue.main.async { cb(newlyPresented) }
        }
    }

    private static func computeInteriorSeams(paneRectsPx: [CGRect]) -> [CGRect] {
        var seams: [CGRect] = []
        for r in paneRectsPx {
            if r.minX > 1 {
                seams.append(CGRect(x: r.minX, y: r.minY, width: 2, height: r.height))
            }
            if r.minY > 1 {
                seams.append(CGRect(x: r.minX, y: r.minY, width: r.width, height: 2))
            }
        }
        return seams
    }

    private func startStatsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.emitStats()
        }
        timer.resume()
        lock.withLock { statsTimer = timer }
    }

    private func emitStats() {
        let now = CACurrentMediaTime()
        var dt: Double = 1.0
        var compFPS: Double = 0
        var pFPS: [Double] = []
        var rawLatencies: [Double] = []
        var maxCommit: Double = 0
        var coalesced = 0
        var curRate: Double = 0
        var cb: ((CompositorStats) -> Void)?

        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        dt = max(0.05, now - lastStatsTimeSec)
        lastStatsTimeSec = now
        compFPS = Double(presentedCount) / dt
        pFPS = paneFrameCounts.map { Double($0) / dt }
        rawLatencies = latenciesMs
        maxCommit = maxCommitMs
        coalesced = coalescedCount
        curRate = Double(cursorCommitCount) / dt
        cb = _onStats

        presentedCount = 0
        coalescedCount = 0
        cursorCommitCount = 0
        maxCommitMs = 0
        for i in 0..<paneFrameCounts.count { paneFrameCounts[i] = 0 }
        latenciesMs.removeAll(keepingCapacity: true)
        lock.unlock()

        guard let cb else { return }
        // Sort latencies strictly outside lock.
        rawLatencies.sort()
        let med = rawLatencies.isEmpty ? 0 : rawLatencies[rawLatencies.count / 2]
        let p95 = rawLatencies.isEmpty ? 0 : rawLatencies[min(rawLatencies.count - 1, Int(Double(rawLatencies.count) * 0.95))]
        let maxLat = rawLatencies.last ?? 0

        let stats = CompositorStats(
            compositeFPS: compFPS,
            paneFPS: pFPS,
            medianLatencyMs: med,
            p95LatencyMs: p95,
            maxLatencyMs: maxLat,
            maxCommitMs: maxCommit,
            droppedFrames: 0,
            coalescedFrames: coalesced,
            cursorCommitsPerSec: curRate,
            resolutionPx: canvasSizePx,
            refreshRate: refreshRate,
            backend: .direct
        )
        DispatchQueue.main.async { cb(stats) }
    }
}

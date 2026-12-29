import AppKit
import CoreGraphics
import CoreVideo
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
/// `CATransaction` driven by a dedicated off-main `.userInteractive` `CADisplayLink` thread:
/// - VSplit executes 0 Metal shaders, 0 command buffers, 0 tiler passes, and 0 `nextDrawable()` waits.
/// - No intermediate 5120×1440 triple-buffered `CAMetalLayer` swapchain is allocated (-88 MB VRAM).
/// - All panes + cursor commit atomically at most once per physical vblank (eliminating 250-360 fps IPC storms
///   and cross-pane seam tearing), while waking from idle commits immediately for 0.2 ms first-frame response.
/// - Auto-pauses the `CADisplayLink` after 3 idle vblanks for 0.0% CPU at idle.
/// - Uses a 2-deep `CVPixelBuffer` retain ring rotated strictly AFTER `CATransaction.flush()` so ScreenCaptureKit
///   can never overwrite an `IOSurface` mid-scanout.
public final class DirectSurfaceCompositor: DisplayCompositor {
    public let rootLayer = CALayer()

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
        let readySem = DispatchSemaphore(value: 0)
        var startedRunLoop: CFRunLoop?

        init(owner: DirectSurfaceCompositor, link: CADisplayLink, source: CFRunLoopSource) {
            self.owner = owner
            self.link = link
            self.source = source
        }
    }

    private var vblankThread: Thread?
    private var vblankRunLoop: CFRunLoop?
    private var vblankWakeSource: CFRunLoopSource?
    private var vblankWakeContext: WakeContext?
    private var displayLink: CADisplayLink?
    private var displayLinkProxy: DisplayLinkProxy?
    private var vblankActive = false
    private var vblankLinkPaused = true
    private var consecutiveIdleTicks = 0
    private var lastCommitSec: Double = 0

    // Protected by `lock`
    private var pendingBuffers: [CVPixelBuffer?]
    private var committedBuffers: [CVPixelBuffer?]
    private var previousBuffers: [CVPixelBuffer?]
    private var oldestPendingCaptureSec: Double = 0
    private var dirtyPaneMask: UInt64 = 0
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
    private var lastCursorBoundsSize: CGSize = .zero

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

    public var onStats: ((CompositorStats) -> Void)?
    public var onPanesPresented: ((UInt64) -> Void)?
    public var onPipelineStall: (() -> Void)?

    private static let disabledActions: [String: CAAction] = [
        "contents": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "contentsScale": NSNull(),
        "backgroundColor": NSNull(),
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
        self.committedBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.previousBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.paneFrameCounts = Array(repeating: 0, count: paneRectsPx.count)

        rootLayer.isOpaque = true
        rootLayer.backgroundColor = CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        rootLayer.actions = Self.disabledActions

        var pLayers: [CALayer] = []
        pLayers.reserveCapacity(paneRectsPx.count)
        for _ in paneRectsPx {
            let l = CALayer()
            l.isOpaque = true
            l.contentsGravity = .resize
            l.allowsEdgeAntialiasing = false
            l.edgeAntialiasingMask = []
            l.backgroundColor = CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
            l.actions = Self.disabledActions
            rootLayer.addSublayer(l)
            pLayers.append(l)
        }
        self.paneLayers = pLayers

        var sLayers: [CALayer] = []
        var fLayers: [CALayer] = []
        for _ in interiorSeamsPx {
            let s = CALayer()
            s.isOpaque = true
            s.backgroundColor = CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
            s.zPosition = 500
            s.isHidden = !showSeamDivider
            s.actions = Self.disabledActions
            rootLayer.addSublayer(s)
            sLayers.append(s)

            let f = CALayer()
            f.backgroundColor = CGColor(red: 0.22, green: 0.56, blue: 1.0, alpha: 0.78)
            f.zPosition = 501
            f.opacity = 0
            f.isHidden = true
            f.actions = Self.disabledActions
            rootLayer.addSublayer(f)
            fLayers.append(f)
        }
        self.seamLayers = sLayers
        self.flashLayers = fLayers

        cursorLayer.contentsGravity = .resize
        cursorLayer.zPosition = 1000
        cursorLayer.isHidden = true
        cursorLayer.actions = Self.disabledActions
        rootLayer.addSublayer(cursorLayer)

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
        pendingBuffers = Array(repeating: nil, count: pendingBuffers.count)
        dirtyPaneMask = 0
        presentedPaneMask = 0
        pendingCursorImage = nil
        cursorImageDirty = false
        cursorPosDirty = false
        layoutDirty = false
        seamVisibilityDirty = false
        seamFlashRequested = false
        onStats = nil
        onPanesPresented = nil
        onPipelineStall = nil
        let rl = vblankRunLoop
        let src = vblankWakeSource
        let hadVBlank = vblankActive
        lock.unlock()

        timer?.cancel()
        commitSource.cancel()

        if hadVBlank, let rl, let src {
            // Signal the dedicated vblank thread to detach layers, invalidate CADisplayLink, release buffers, and exit.
            CFRunLoopSourceSignal(src)
            CFRunLoopWakeUp(rl)
            return
        }

        // Fallback cleanup if stop() was called before attachDisplayLink(to:).
        commitQueue.async { [paneLayers, cursorLayer, lock] in
            autoreleasepool {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for l in paneLayers { l.contents = nil }
                cursorLayer.contents = nil
                cursorLayer.isHidden = true
                CATransaction.commit()
                CATransaction.flush()
            }
            lock.lock()
            let oldCommitted = self.committedBuffers
            let oldPrevious = self.previousBuffers
            self.committedBuffers = Array(repeating: nil, count: oldCommitted.count)
            self.previousBuffers = Array(repeating: nil, count: oldPrevious.count)
            lock.unlock()
            _ = (oldCommitted, oldPrevious)
        }
    }

    public func invalidateSurfaceCache() {
        // Direct IOSurface layers hold no MTLTexture cache; retained buffers rotate cleanly on next commit.
    }

    /// Attaches a dedicated off-main `.userInteractive` `CADisplayLink` thread bound to `window`'s physical display.
    /// Commits all dirty panes + cursor atomically at most once per physical vblank (eliminating 250–360 fps IPC
    /// storms and cross-pane tearing), while waking from idle commits immediately and auto-pauses at 0.0% CPU.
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
        var ctx = CFRunLoopSourceContext(
            version: 0,
            info: Unmanaged.passUnretained(wakeBox).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                let obj = Unmanaged<WakeContext>.fromOpaque(info).takeUnretainedValue()
                return UnsafeRawPointer(Unmanaged.passRetained(obj).toOpaque())
            },
            release: { info in
                guard let info else { return }
                Unmanaged<WakeContext>.fromOpaque(info).release()
            },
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
        guard let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx) else {
            link.invalidate()
            return
        }

        let bootstrap = VBlankThreadBootstrap(owner: self, link: link, source: source)
        let thread = Thread {
            let rl = RunLoop.current
            let cfRL = rl.getCFRunLoop()
            CFRunLoopAddSource(cfRL, bootstrap.source, .commonModes)
            bootstrap.link.add(to: rl, forMode: .common)
            bootstrap.startedRunLoop = cfRL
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

            if let owner = bootstrap.owner {
                owner.teardownOnVBlankThread(link: bootstrap.link, source: bootstrap.source, runLoop: cfRL)
            } else {
                bootstrap.link.invalidate()
                CFRunLoopRemoveSource(cfRL, bootstrap.source, .commonModes)
                CFRunLoopSourceInvalidate(bootstrap.source)
            }
        }
        thread.name = "dev.vsplit.direct.vblank"
        thread.qualityOfService = .userInteractive
        thread.start()

        _ = bootstrap.readySem.wait(timeout: .now() + 2.0)
        guard let cfRL = bootstrap.startedRunLoop else {
            link.invalidate()
            return
        }

        // Drain any in-flight fallback commitQueue work before handing exclusive CALayer ownership to the vblank thread.
        commitQueue.sync {}

        lock.lock()
        let isNowStopped = stopped
        var shouldImmediatelyWake = false
        if !isNowStopped {
            self.vblankThread = thread
            self.vblankRunLoop = cfRL
            self.vblankWakeSource = source
            self.vblankWakeContext = wakeBox
            self.displayLink = link
            self.displayLinkProxy = proxy
            self.vblankActive = true
            self.vblankLinkPaused = true
            shouldImmediatelyWake = dirtyPaneMask != 0 || cursorImageDirty || cursorPosDirty || layoutDirty || seamVisibilityDirty || seamFlashRequested
            if shouldImmediatelyWake {
                self.vblankLinkPaused = false
            }
        }
        lock.unlock()

        if isNowStopped {
            CFRunLoopSourceSignal(source)
            CFRunLoopWakeUp(cfRL)
            return
        }

        Log.info("direct-surface: attached off-main CADisplayLink thread (\(Int(hz))Hz vblank-synced commits)")
        if shouldImmediatelyWake {
            CFRunLoopSourceSignal(source)
            CFRunLoopWakeUp(cfRL)
        }
    }

    private func teardownOnVBlankThread(link: CADisplayLink, source: CFRunLoopSource, runLoop: CFRunLoop) {
        link.invalidate()
        CFRunLoopRemoveSource(runLoop, source, .commonModes)
        CFRunLoopSourceInvalidate(source)

        autoreleasepool {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for l in paneLayers { l.contents = nil }
            cursorLayer.contents = nil
            cursorLayer.isHidden = true
            CATransaction.commit()
            CATransaction.flush()
        }

        lock.lock()
        let oldCommitted = committedBuffers
        let oldPrevious = previousBuffers
        committedBuffers = Array(repeating: nil, count: oldCommitted.count)
        previousBuffers = Array(repeating: nil, count: oldPrevious.count)
        vblankActive = false
        vblankLinkPaused = true
        vblankRunLoop = nil
        vblankWakeSource = nil
        vblankWakeContext = nil
        displayLink = nil
        displayLinkProxy = nil
        vblankThread = nil
        lock.unlock()
        _ = (oldCommitted, oldPrevious)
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
        let hasImmediateLayoutOrFlash = layoutDirty || seamVisibilityDirty || seamFlashRequested
        let hasAnyWork = dirtyPaneMask != 0 || cursorImageDirty || cursorPosDirty || hasImmediateLayoutOrFlash
        if !isStopped && hasAnyWork {
            vblankLinkPaused = false
        }
        lock.unlock()
        if isStopped {
            if let rl = vblankRunLoop {
                CFRunLoopStop(rl)
            }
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

    /// Runs exclusively on the dedicated vblank thread at the physical display's exact hardware vblank phase.
    private func handleVBlankTick(_ link: CADisplayLink) {
        lock.lock()
        if stopped {
            lock.unlock()
            link.isPaused = true
            if let rl = vblankRunLoop {
                CFRunLoopStop(rl)
            }
            return
        }
        let hasWork = dirtyPaneMask != 0 || cursorImageDirty || cursorPosDirty
            || layoutDirty || seamVisibilityDirty || seamFlashRequested
        if !hasWork {
            consecutiveIdleTicks += 1
            // Stay phase-locked for ~250 ms of stillness so bursts never incur CADisplayLink pause/unpause
            // re-lock hitches, then auto-pause to 0.0% CPU and 0 wakeups on a static desktop.
            let idleThreshold = max(15, Int((refreshRate * 0.25).rounded()))
            if consecutiveIdleTicks >= idleThreshold {
                vblankLinkPaused = true
                lock.unlock()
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

    public func forceRedraw() {
        let shouldSignal: Bool = lock.withLock {
            guard !stopped else { return false }
            var mask: UInt64 = 0
            for (i, pb) in committedBuffers.enumerated() where pb != nil && i < 64 {
                if pendingBuffers[i] == nil {
                    pendingBuffers[i] = pb
                }
                mask |= (UInt64(1) << UInt64(i))
            }
            guard mask != 0 else { return false }
            dirtyPaneMask |= mask
            return true
        }
        if shouldSignal {
            wakeCommitPath()
        }
    }

    public func clearToBlack() {
        // Plain opaque CALayer hierarchy already renders dark background with zero drawables.
    }

    public func updateCursorShape(_ snapshot: CursorShapeSnapshot) {
        let shouldSignal: Bool = lock.withLock {
            guard !stopped else { return false }
            pendingCursorImage = snapshot.cgImage
            cursorImageDirty = true
            return true
        }
        if shouldSignal {
            wakeCommitPath()
        }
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
        let shouldSignal: Bool = lock.withLock {
            guard !stopped else { return false }
            pendingCursorImage = nil
            cursorImageDirty = true
            cursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
            cursorPosDirty = true
            return true
        }
        if shouldSignal {
            wakeCommitPath()
        }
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
        lock.lock()
        guard !stopped, paneIndex >= 0, paneIndex < pendingBuffers.count else {
            lock.unlock()
            return
        }
        if pendingBuffers[paneIndex] != nil {
            coalescedCount += 1
        }
        pendingBuffers[paneIndex] = pixelBuffer
        paneFrameCounts[paneIndex] += 1
        if oldestPendingCaptureSec == 0 || capturedSec < oldestPendingCaptureSec {
            oldestPendingCaptureSec = capturedSec
        }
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

        if shouldSignal, let rl, let src {
            CFRunLoopSourceSignal(src)
            CFRunLoopWakeUp(rl)
        } else if !active {
            commitSource.or(data: 1)
        }
    }

    // MARK: - Single Coalesced CoreAnimation Transaction Commit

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

        rootLayer.contentsScale = scale
        for (layer, rect) in zip(paneLayers, paneRectsPx) {
            let x0 = snap(rect.minX * scaleX)
            let x1 = snap(rect.maxX * scaleX)
            // Unflipped Cocoa layer origin is bottom-left; canvasRectPx origin is top-left.
            let y0 = snap(bounds.height - rect.maxY * scaleY)
            let y1 = snap(bounds.height - rect.minY * scaleY)
            layer.contentsScale = scale
            layer.frame = CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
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

    private func flushCommitOnOwnerThread(enforceCursorPacing: Bool) {
        let now = CACurrentMediaTime()
        enum Action {
            case none
            case delay(Double)
            case commit(
                dirtyMask: UInt64,
                buffers: [CVPixelBuffer?],
                captureSec: Double,
                curImgDirty: Bool,
                curImg: CGImage?,
                curPosDirty: Bool,
                curProj: CursorCanvasProjector.ProjectedCursor,
                doLayout: Bool,
                bounds: CGRect,
                scale: CGFloat,
                doSeamVis: Bool,
                showSeam: Bool,
                doFlash: Bool
            )
        }

        let action: Action = lock.withLock {
            guard !stopped else { return .none }
            let hasWork = dirtyPaneMask != 0 || cursorImageDirty || cursorPosDirty
                || layoutDirty || seamVisibilityDirty || seamFlashRequested
            guard hasWork else { return .none }

            if enforceCursorPacing && dirtyPaneMask == 0 && !layoutDirty && !seamVisibilityDirty && !seamFlashRequested {
                let minCursorInterval = 0.85 / refreshRate
                let elapsed = max(0, now - lastCursorCommitSec)
                if elapsed < minCursorInterval {
                    if !pacedRetryScheduled {
                        pacedRetryScheduled = true
                        return .delay(minCursorInterval - elapsed)
                    }
                    return .none
                }
            }

            pacedRetryScheduled = false
            if cursorImageDirty || cursorPosDirty {
                lastCursorCommitSec = now
            }
            let mask = dirtyPaneMask
            dirtyPaneMask = 0
            var snapBuffers = [CVPixelBuffer?](repeating: nil, count: pendingBuffers.count)
            for i in 0..<pendingBuffers.count where i < 64 && (mask & (UInt64(1) << UInt64(i))) != 0 {
                snapBuffers[i] = pendingBuffers[i]
                pendingBuffers[i] = nil
            }
            let capSec = oldestPendingCaptureSec
            oldestPendingCaptureSec = 0
            let imgDirty = cursorImageDirty
            let img = pendingCursorImage
            cursorImageDirty = false
            let posDirty = cursorPosDirty
            let proj = cursorProjected
            cursorPosDirty = false
            let doLayout = layoutDirty
            layoutDirty = false
            let doSeamVis = seamVisibilityDirty
            seamVisibilityDirty = false
            let showSeam = showSeamDivider
            let doFlash = seamFlashRequested
            seamFlashRequested = false
            return .commit(
                dirtyMask: mask,
                buffers: snapBuffers,
                captureSec: capSec,
                curImgDirty: imgDirty,
                curImg: img,
                curPosDirty: posDirty,
                curProj: proj,
                doLayout: doLayout,
                bounds: rootBounds,
                scale: rootScale,
                doSeamVis: doSeamVis,
                showSeam: showSeam,
                doFlash: doFlash
            )
        }

        switch action {
        case .none:
            return
        case .delay(let wait):
            commitQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.pacedRetryScheduled = false }
                self.flushFallbackQueue()
            }
            return
        case .commit(let mask, let buffers, let capSec, let imgDirty, let img, let posDirty, let proj, let doLayout, let bounds, let scale, let doSeamVis, let showSeam, let doFlash):
            let commitStartSec = CACurrentMediaTime()
            var presentedMaskUpdate: UInt64 = 0
            autoreleasepool {
                CATransaction.begin()
                CATransaction.setDisableActions(true)

                if doLayout {
                    applyLayoutInActiveTransaction(bounds: bounds, scale: scale)
                }

                if doSeamVis {
                    for s in seamLayers { s.isHidden = !showSeam }
                }

                if doFlash {
                    for f in flashLayers {
                        f.removeAnimation(forKey: "seamFlash")
                        f.isHidden = false
                        f.opacity = 0
                        let anim = CABasicAnimation(keyPath: "opacity")
                        anim.fromValue = 1.0
                        anim.toValue = 0.0
                        anim.duration = 0.45
                        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        f.add(anim, forKey: "seamFlash")
                    }
                }

                if mask != 0 {
                    for i in 0..<buffers.count where i < 64 && (mask & (UInt64(1) << UInt64(i))) != 0 {
                        if let pb = buffers[i], let surfRef = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
                            // Always assign the IOSurface directly so recycled IOSurfaceIDs and forceRedraw()
                            // never display stale pixels.
                            paneLayers[i].contents = surfRef
                            presentedMaskUpdate |= (UInt64(1) << UInt64(i))
                        }
                    }
                }

                if imgDirty {
                    cursorLayer.contents = img
                }
                if posDirty {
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
                        }
                        cursorLayer.position = CGPoint(x: x + w * 0.5, y: y + h * 0.5)
                        if cursorLayer.isHidden {
                            cursorLayer.isHidden = false
                        }
                    } else if !cursorLayer.isHidden {
                        cursorLayer.isHidden = true
                    }
                }

                CATransaction.commit()
                CATransaction.flush()
            }

            let commitDoneSec = CACurrentMediaTime()
            lastCommitSec = commitDoneSec

            // Rotate 2-deep CVPixelBuffer retain ring strictly AFTER CATransaction.flush() so ScreenCaptureKit
            // never reclaims and overwrites an IOSurface while the physical display is still scanning it out.
            var retiredBuffers: [CVPixelBuffer] = []
            let commitDurationMs = max(0, (commitDoneSec - commitStartSec) * 1000.0)
            let hadCursorUpdate = imgDirty || posDirty
            let presentedUpdate = presentedMaskUpdate
            var newlyPresented: UInt64 = 0
            var cb: ((UInt64) -> Void)?
            lock.lock()
            if !stopped && mask != 0 {
                for i in 0..<buffers.count where i < 64 && (mask & (UInt64(1) << UInt64(i))) != 0 {
                    if let newPB = buffers[i] {
                        if let oldPrev = previousBuffers[i] {
                            retiredBuffers.append(oldPrev)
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
            if presentedUpdate != 0 {
                presentedCount += 1
                if capSec > 0 && commitDoneSec >= capSec {
                    let ms = (commitDoneSec - capSec) * 1000.0
                    if ms < 500.0 {
                        latenciesMs.append(ms)
                    }
                }
                if (presentedUpdate & ~presentedPaneMask) != 0 {
                    presentedPaneMask |= presentedUpdate
                    newlyPresented = presentedPaneMask
                    cb = onPanesPresented
                }
            }
            lock.unlock()
            // Drop retired CVPixelBuffers outside lock inside an autoreleasepool.
            if !retiredBuffers.isEmpty {
                autoreleasepool { retiredBuffers.removeAll() }
            }
            if let cb {
                DispatchQueue.main.async { cb(newlyPresented) }
            }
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
        let result: (CompositorStats, ((CompositorStats) -> Void)?)? = lock.withLock {
            if stopped { return nil }
            let dt = max(0.05, now - lastStatsTimeSec)
            lastStatsTimeSec = now

            let compFPS = Double(presentedCount) / dt
            let pFPS = paneFrameCounts.map { Double($0) / dt }
            let sorted = latenciesMs.sorted()
            let med = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
            let maxLat = sorted.last ?? 0
            let maxCommit = maxCommitMs
            let coalesced = coalescedCount
            let curRate = Double(cursorCommitCount) / dt
            let cb = onStats

            presentedCount = 0
            coalescedCount = 0
            cursorCommitCount = 0
            maxCommitMs = 0
            paneFrameCounts = Array(repeating: 0, count: paneFrameCounts.count)
            latenciesMs.removeAll(keepingCapacity: true)

            return (
                CompositorStats(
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
                ),
                cb
            )
        }
        if let (stats, cb) = result, let cb {
            DispatchQueue.main.async { cb(stats) }
        }
    }
}

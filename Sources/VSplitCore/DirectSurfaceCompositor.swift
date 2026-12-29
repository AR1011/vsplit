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
/// `CATransaction` so:
/// - VSplit executes 0 Metal shaders, 0 command buffers, 0 tiler passes, and 0 `nextDrawable()` waits.
/// - No intermediate 5120×1440 triple-buffered `CAMetalLayer` swapchain is allocated (-88 MB VRAM).
/// - Updating 1 active pane never touches or re-reads static panes.
/// - Cursor updates coalesce into the same transaction (eliminating 240–1000 Hz `CARenderServer` IPC storms).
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

    private let commitQueue = DispatchQueue(label: "dev.vsplit.direct.commit", qos: .userInteractive)
    private let commitSource: DispatchSourceUserDataOr
    private let lock = OSAllocatedUnfairLock()
    /// Optional macOS 14+ `CADisplayLink` bound to `CanvasWindow` when `displaySyncEnabled == true` (Exp 2).
    /// Auto-pauses at 0% CPU when idle and flushes dirty pane IOSurfaces + cursor strictly on the physical vblank.
    private var displayLink: CADisplayLink?
    private var displayLinkTarget: DisplayLinkProxy?

    private final class DisplayLinkProxy: NSObject {
        weak var owner: DirectSurfaceCompositor?
        init(_ owner: DirectSurfaceCompositor) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            owner?.handleDisplayLinkTick(link)
        }
    }

    // Protected by `lock`
    private var pendingBuffers: [CVPixelBuffer?]
    private var retainedBuffers: [CVPixelBuffer?]
    private var lastCommittedSurfaceIDs: [IOSurfaceID]
    private var oldestPendingCaptureSec: Double = 0
    private var dirtyPaneMask: UInt64 = 0
    private var presentedPaneMask: UInt64 = 0
    private var lastPaneCommitSec: Double = 0
    private var lastCursorCommitSec: Double = 0
    private var pacedRetryScheduled = false
    private var transientVSync = false
    private var displaySyncEnabled: Bool
    private var showSeamDivider: Bool
    private var stopped = false

    // Cursor state (protected by `lock`)
    private var pendingCursorImage: CGImage?
    private var cursorImageDirty = false
    private var cursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
    private var cursorPosDirty = false

    // Layout geometry (protected by `lock`)
    private var rootBounds: CGRect = .zero
    private var rootScale: CGFloat = 1.0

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
        self.retainedBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.lastCommittedSurfaceIDs = Array(repeating: 0, count: paneRectsPx.count)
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
            self?.flushIfReady()
        }
        self.commitSource.resume()

        Log.info("direct-surface: initialized \(Int(canvasSizePx.width))x\(Int(canvasSizePx.height))px panes=\(paneRectsPx.count) seams=\(interiorSeamsPx.count) zeroMetal=true")
        startStatsTimer()
    }

    deinit {
        stop()
    }

    public func stop() {
        let timer: DispatchSourceTimer? = lock.withLock {
            if stopped { return nil }
            stopped = true
            let t = statsTimer
            statsTimer = nil
            pendingBuffers = Array(repeating: nil, count: pendingBuffers.count)
            dirtyPaneMask = 0
            presentedPaneMask = 0
            pendingCursorImage = nil
            cursorImageDirty = false
            cursorPosDirty = false
            onStats = nil
            onPanesPresented = nil
            onPipelineStall = nil
            return t
        }
        timer?.cancel()
        commitSource.cancel()
        if Thread.isMainThread {
            displayLink?.invalidate()
            displayLink = nil
            displayLinkTarget = nil
        } else {
            let dl = displayLink
            displayLink = nil
            displayLinkTarget = nil
            DispatchQueue.main.async { dl?.invalidate() }
        }

        // Detach IOSurfaces from CoreAnimation layers BEFORE releasing retained CVPixelBuffers so SCK pools stay clean.
        commitQueue.async { [paneLayers, cursorLayer, lock] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for l in paneLayers { l.contents = nil }
            cursorLayer.contents = nil
            cursorLayer.isHidden = true
            CATransaction.commit()
            CATransaction.flush()
            lock.withLock {
                self.retainedBuffers = Array(repeating: nil, count: self.retainedBuffers.count)
            }
        }
    }

    public func invalidateSurfaceCache() {
        // Direct IOSurface layers hold no MTLTexture cache; retained latest buffers rotate naturally on next frame.
    }

    /// Attaches an auto-pausing macOS 14+ `CADisplayLink` to `window` when `displaySyncEnabled == true` so
    /// dirty pane commits align cleanly to the physical display's exact vblank phase.
    @MainActor
    public func attachDisplayLink(to window: NSWindow) {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkTarget = nil
        let wantsSync = lock.withLock { displaySyncEnabled }
        guard wantsSync else { return }
        let proxy = DisplayLinkProxy(self)
        let link = window.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        let hz = Float(max(30.0, min(240.0, refreshRate)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: hz, preferred: hz)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.displayLinkTarget = proxy
        self.displayLink = link
        Log.info("direct-surface: attached CADisplayLink (\(Int(hz))Hz vblank-synced commits)")
    }

    private func wakeCommitPath() {
        let usesLink = lock.withLock { displaySyncEnabled }
        if usesLink {
            DispatchQueue.main.async { [weak self] in
                guard let self, let link = self.displayLink else { return }
                let dead = self.lock.withLock { self.stopped }
                if !dead && link.isPaused {
                    link.isPaused = false
                }
            }
        } else {
            commitSource.or(data: 1)
        }
    }

    private func handleDisplayLinkTick(_ link: CADisplayLink) {
        let hasWork: Bool = lock.withLock {
            guard !stopped else { return false }
            return dirtyPaneMask != 0 || cursorImageDirty || cursorPosDirty
        }
        guard hasWork else {
            link.isPaused = true
            return
        }
        flushCommitNow(enforcePacing: false)
    }

    public func setDisplaySyncEnabled(_ enabled: Bool) {
        lock.withLock { displaySyncEnabled = enabled }
    }

    public func setTransientVSync(_ active: Bool) {
        lock.withLock { transientVSync = active }
        // Keep DirectSurfaceCompositor at native refresh rate so the hardware cursor stays smooth even during
        // Mission Control (ScreenCaptureKit already paces pane capture to 60 fps while Mission Control is active).
    }

    public func setShowSeamDivider(_ show: Bool) {
        lock.withLock { showSeamDivider = show }
        commitQueue.async { [weak self] in
            guard let self else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for s in self.seamLayers { s.isHidden = !show }
            CATransaction.commit()
            CATransaction.flush()
        }
    }

    public func triggerSeamFlash() {
        guard !flashLayers.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let dead = self.lock.withLock { self.stopped }
            guard !dead else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for f in self.flashLayers {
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
            CATransaction.commit()
        }
    }

    public func forceRedraw() {
        let shouldSignal: Bool = lock.withLock {
            guard !stopped else { return false }
            var mask: UInt64 = 0
            for (i, pb) in retainedBuffers.enumerated() where pb != nil && i < 64 {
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
        lock.withLock {
            rootBounds = bounds
            rootScale = clampedScale
            if cursorProjected.visible {
                cursorPosDirty = true
            }
        }
        let scaleX = bounds.width / canvasSizePx.width
        let scaleY = bounds.height / canvasSizePx.height
        let snap: (CGFloat) -> CGFloat = { ($0 * clampedScale).rounded() / clampedScale }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.contentsScale = clampedScale
        for (layer, rect) in zip(paneLayers, paneRectsPx) {
            let x0 = snap(rect.minX * scaleX)
            let x1 = snap(rect.maxX * scaleX)
            // Unflipped Cocoa layer origin is bottom-left; canvasRectPx origin is top-left.
            let y0 = snap(bounds.height - rect.maxY * scaleY)
            let y1 = snap(bounds.height - rect.minY * scaleY)
            layer.contentsScale = clampedScale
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
                sFrame = CGRect(x: cx - (1.0 / clampedScale), y: y0, width: 2.0 / clampedScale, height: h)
                fFrame = CGRect(x: cx - (2.0 / clampedScale), y: y0, width: 4.0 / clampedScale, height: h)
            } else {
                let x0 = snap(seam.minX * scaleX)
                let w = max(1, snap(seam.maxX * scaleX) - x0)
                let cy = snap(bounds.height - seam.minY * scaleY)
                sFrame = CGRect(x: x0, y: cy - (1.0 / clampedScale), width: w, height: 2.0 / clampedScale)
                fFrame = CGRect(x: x0, y: cy - (2.0 / clampedScale), width: w, height: 4.0 / clampedScale)
            }
            seamLayers[i].contentsScale = clampedScale
            seamLayers[i].frame = sFrame
            flashLayers[i].contentsScale = clampedScale
            flashLayers[i].frame = fFrame
        }
        cursorLayer.contentsScale = clampedScale
        CATransaction.commit()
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
        lock.unlock()
        wakeCommitPath()
    }

    // MARK: - Single Coalesced CoreAnimation Transaction Commit

    private func flushIfReady() {
        flushCommitNow(enforcePacing: true)
    }

    private func flushCommitNow(enforcePacing: Bool) {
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
                bounds: CGRect,
                scale: CGFloat
            )
        }

        let action: Action = lock.withLock {
            guard !stopped else { return .none }
            let hasWork = dirtyPaneMask != 0 || cursorImageDirty || cursorPosDirty
            guard hasWork else { return .none }

            if enforcePacing {
                // Decouple pane-frame commits from cursor-only commits:
                // - Real pane frames are already hardware-paced by ScreenCaptureKit; use a short 0.30/Hz batch window
                //   against `lastPaneCommitSec` so multi-pane bursts coalesce cleanly while cursor movement NEVER
                //   delays or drops incoming pane frames (`coalesced`).
                // - Cursor-only moves coalesce at <= display refresh rate against `lastCursorCommitSec` so high-polling
                //   mice (240-1000 Hz) never flood CARenderServer.
                if dirtyPaneMask != 0 {
                    let minPaneInterval = 0.30 / refreshRate
                    let elapsed = max(0, now - lastPaneCommitSec)
                    if elapsed < minPaneInterval {
                        if !pacedRetryScheduled {
                            pacedRetryScheduled = true
                            return .delay(minPaneInterval - elapsed)
                        }
                        return .none
                    }
                } else {
                    let minCursorInterval = 0.90 / refreshRate
                    let elapsed = max(0, now - lastCursorCommitSec)
                    if elapsed < minCursorInterval {
                        if !pacedRetryScheduled {
                            pacedRetryScheduled = true
                            return .delay(minCursorInterval - elapsed)
                        }
                        return .none
                    }
                }
            }

            pacedRetryScheduled = false
            if dirtyPaneMask != 0 {
                lastPaneCommitSec = now
            }
            if cursorImageDirty || cursorPosDirty {
                lastCursorCommitSec = now
            }
            let mask = dirtyPaneMask
            dirtyPaneMask = 0
            var snapBuffers = [CVPixelBuffer?](repeating: nil, count: pendingBuffers.count)
            for i in 0..<pendingBuffers.count where i < 64 && (mask & (UInt64(1) << UInt64(i))) != 0 {
                snapBuffers[i] = pendingBuffers[i]
                pendingBuffers[i] = nil
                if let pb = snapBuffers[i] {
                    retainedBuffers[i] = pb
                }
            }
            let capSec = oldestPendingCaptureSec
            oldestPendingCaptureSec = 0
            let imgDirty = cursorImageDirty
            let img = pendingCursorImage
            cursorImageDirty = false
            let posDirty = cursorPosDirty
            let proj = cursorProjected
            cursorPosDirty = false
            return .commit(
                dirtyMask: mask,
                buffers: snapBuffers,
                captureSec: capSec,
                curImgDirty: imgDirty,
                curImg: img,
                curPosDirty: posDirty,
                curProj: proj,
                bounds: rootBounds,
                scale: rootScale
            )
        }

        switch action {
        case .none:
            return
        case .delay(let wait):
            commitQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.pacedRetryScheduled = false }
                self.flushIfReady()
            }
            return
        case .commit(let mask, let buffers, let capSec, let imgDirty, let img, let posDirty, let proj, let bounds, _):
            let commitStartSec = CACurrentMediaTime()
            var presentedMaskUpdate: UInt64 = 0
            autoreleasepool {
                CATransaction.begin()
                CATransaction.setDisableActions(true)

                if mask != 0 {
                    for i in 0..<buffers.count where i < 64 && (mask & (UInt64(1) << UInt64(i))) != 0 {
                        if let pb = buffers[i], let surfRef = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
                            let sid = IOSurfaceGetID(surfRef)
                            if sid == 0 || sid != lastCommittedSurfaceIDs[i] {
                                paneLayers[i].contents = surfRef
                                lastCommittedSurfaceIDs[i] = sid
                            }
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
                        let r = proj.canvasRectPx
                        let w = max(1, r.width * scaleX)
                        let h = max(1, r.height * scaleY)
                        let x = r.minX * scaleX
                        let y = bounds.height - r.maxY * scaleY
                        cursorLayer.frame = CGRect(x: x, y: y, width: w, height: h)
                        cursorLayer.isHidden = false
                    } else {
                        cursorLayer.isHidden = true
                    }
                }

                CATransaction.commit()
                CATransaction.flush()
            }

            let commitDoneSec = CACurrentMediaTime()
            let commitDurationMs = max(0, (commitDoneSec - commitStartSec) * 1000.0)
            let hadCursorUpdate = imgDirty || posDirty
            let presentedUpdate = presentedMaskUpdate
            let (newlyPresented, cb): (UInt64, ((UInt64) -> Void)?) = lock.withLock {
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
                        return (presentedPaneMask, onPanesPresented)
                    }
                }
                return (0, nil)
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

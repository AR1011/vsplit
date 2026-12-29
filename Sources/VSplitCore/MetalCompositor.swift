import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import Metal
import QuartzCore

/// Rendering backend currently driving the physical monitor canvas.
public enum CompositorBackend: String, Equatable, Sendable {
    case direct = "Direct"
    case metal = "Metal"
}

/// Live rendering telemetry emitted once per second by the active compositor.
public struct CompositorStats: Equatable, Sendable {
    public let compositeFPS: Double
    public let paneFPS: [Double]
    public let medianLatencyMs: Double
    public let p95LatencyMs: Double
    public let maxLatencyMs: Double
    public let maxCommitMs: Double
    public let droppedFrames: Int
    public let coalescedFrames: Int
    public let cursorCommitsPerSec: Double
    public let resolutionPx: CGSize
    public let refreshRate: Double
    public let backend: CompositorBackend

    public init(
        compositeFPS: Double,
        paneFPS: [Double],
        medianLatencyMs: Double,
        p95LatencyMs: Double,
        maxLatencyMs: Double = 0,
        maxCommitMs: Double = 0,
        droppedFrames: Int,
        coalescedFrames: Int = 0,
        cursorCommitsPerSec: Double = 0,
        resolutionPx: CGSize,
        refreshRate: Double,
        backend: CompositorBackend = .direct
    ) {
        self.compositeFPS = compositeFPS
        self.paneFPS = paneFPS
        self.medianLatencyMs = medianLatencyMs
        self.p95LatencyMs = p95LatencyMs
        self.maxLatencyMs = maxLatencyMs
        self.maxCommitMs = maxCommitMs
        self.droppedFrames = droppedFrames
        self.coalescedFrames = coalescedFrames
        self.cursorCommitsPerSec = cursorCommitsPerSec
        self.resolutionPx = resolutionPx
        self.refreshRate = refreshRate
        self.backend = backend
    }

    public static let empty = CompositorStats(
        compositeFPS: 0,
        paneFPS: [],
        medianLatencyMs: 0,
        p95LatencyMs: 0,
        maxLatencyMs: 0,
        maxCommitMs: 0,
        droppedFrames: 0,
        coalescedFrames: 0,
        cursorCommitsPerSec: 0,
        resolutionPx: .zero,
        refreshRate: 60,
        backend: .direct
    )
}

/// Zero-copy Metal compositor that draws 2–4 virtual display IOSurfaces into a single CAMetalLayer covering
/// the physical monitor in one GPU render pass.
public final class MetalCompositor: DisplayCompositor {
    public let layer = CAMetalLayer()
    public var rootLayer: CALayer { layer }
    public func updateRootLayout(bounds: CGRect, scale: CGFloat) {}

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let blitPipeline: MTLRenderPipelineState
    private let dividerPipeline: MTLRenderPipelineState
    private let cursorPipeline: MTLRenderPipelineState

    private struct CachedSurface {
        let texture: MTLTexture
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let pixelFormat: MTLPixelFormat
        var lastUsedFrame: UInt64
    }

    /// Direct IOSurfaceID -> MTLTexture cache (accessed strictly on `renderQueue`).
    private var surfaceCache: [IOSurfaceID: CachedSurface] = [:]
    private var renderFrameIndex: UInt64 = 0
    private let maxCachedSurfaces: Int
    /// Defensive fallback if a non-IOSurface CVPixelBuffer is ever submitted (accessed strictly on `renderQueue`).
    private var fallbackTextureCache: CVMetalTextureCache?

    private let physicalDisplayID: CGDirectDisplayID
    private let canvasSizePx: CGSize
    private let paneRectsPx: [CGRect]
    private let interiorSeamsPx: [CGRect]
    private let refreshRate: Double
    private let tenBit: Bool
    private let metalPixelFormat: MTLPixelFormat

    private let renderQueue = DispatchQueue(label: "dev.vsplit.metal.render", qos: .userInteractive)
    private let lock = NSLock()

    /// Dedicated high-priority RunLoop driver for macOS 14+ `CAMetalDisplayLink` when VSync / Mission Control pacing is active.
    private final class DisplayLinkDriver: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
        private let stateLock = NSLock()
        private let link: CAMetalDisplayLink
        private let onUpdate: (CAMetalDisplayLink, CAMetalDisplayLink.Update) -> Void
        private var runLoop: CFRunLoop?
        private var thread: Thread?
        private var stopped = false

        init(layer: CAMetalLayer, refreshRate: Double, onUpdate: @escaping (CAMetalDisplayLink, CAMetalDisplayLink.Update) -> Void) {
            self.link = CAMetalDisplayLink(metalLayer: layer)
            self.onUpdate = onUpdate
            super.init()
            self.link.delegate = self
            self.link.preferredFrameLatency = 1
            let hz = Float(max(30.0, min(240.0, refreshRate)))
            self.link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: hz, preferred: hz)
            self.link.isPaused = true

            let startedSem = DispatchSemaphore(value: 0)
            let t = Thread { [weak self] in
                guard let self else {
                    startedSem.signal()
                    return
                }
                let rl = RunLoop.current
                let cfRL = rl.getCFRunLoop()
                let keepAlive = Port()
                rl.add(keepAlive, forMode: .default)
                self.link.add(to: rl, forMode: .default)
                self.stateLock.lock()
                self.runLoop = cfRL
                let alreadyStopped = self.stopped
                self.stateLock.unlock()
                startedSem.signal()
                if !alreadyStopped {
                    CFRunLoopRun()
                }
                self.link.invalidate()
                rl.remove(keepAlive, forMode: .default)
            }
            t.name = "dev.vsplit.displaylink"
            t.qualityOfService = .userInteractive
            self.thread = t
            t.start()
            startedSem.wait()
        }

        func setPaused(_ paused: Bool) {
            stateLock.lock()
            let dead = stopped
            stateLock.unlock()
            guard !dead else { return }
            if link.isPaused != paused {
                link.isPaused = paused
            }
        }

        func setFrameRateRange(maxHz: Double) {
            stateLock.lock()
            let dead = stopped
            stateLock.unlock()
            guard !dead else { return }
            let hz = Float(max(30.0, min(240.0, maxHz)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: hz, preferred: hz)
        }

        func stop() {
            stateLock.lock()
            if stopped {
                stateLock.unlock()
                return
            }
            stopped = true
            let cfRL = runLoop
            runLoop = nil
            thread = nil
            stateLock.unlock()
            link.isPaused = true
            if let cfRL {
                CFRunLoopStop(cfRL)
            }
        }

        func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
            stateLock.lock()
            let dead = stopped
            stateLock.unlock()
            guard !dead else {
                link.isPaused = true
                return
            }
            onUpdate(link, update)
        }
    }

    private var displayLinkDriver: DisplayLinkDriver?
    private var latestBuffers: [CVPixelBuffer?]
    private var oldestPendingCaptureSec: Double = 0
    private var submittedSeq: UInt64 = 0
    private var renderedSeq: UInt64 = 0
    private var lastRenderStartSec: Double = 0
    private var renderScheduled = false
    private var inFlightGPUCount = 0
    private let maxInFlightGPU = 2
    private var displaySyncEnabled: Bool
    private var transientVSync = false
    private var consecutiveDrawableTimeouts = 0
    private var lastStallNotifySec: Double = 0
    private var stopped = false
    private var showSeamDivider: Bool
    private var presentedPaneMask: UInt64 = 0

    // Brief visual seam flash on activation / layout switch.
    private var flashStartSec: Double = 0
    private let flashDurationSec: Double = 0.45

    // Optional zero-latency Metal cursor state (protected by `lock`).
    private var cursorTexture: MTLTexture?
    private var cursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)

    // Telemetry counters (protected by `lock`).
    private var paneFrameCounts: [Int]
    private var presentedCount = 0
    private var droppedCount = 0
    private var latenciesMs: [Double] = []
    private var lastStatsTimeSec = CACurrentMediaTime()
    private var statsTimer: DispatchSourceTimer?

    public var onStats: ((CompositorStats) -> Void)?
    /// Fired on the main queue whenever one or more new panes successfully present to screen (`presentedTime > 0`).
    /// Argument is the cumulative bitmask of panes presented so far (bit `i` = pane `i`).
    public var onPanesPresented: ((UInt64) -> Void)?
    /// Fired on the main queue (rate-limited while stalled) if `CAMetalLayer.nextDrawable()` times out repeatedly.
    public var onPipelineStall: (() -> Void)?

    public init?(
        physicalDisplayID: CGDirectDisplayID = 0,
        canvasSizePx: CGSize,
        paneRectsPx: [CGRect],
        refreshRate: Double,
        colorSpace: CGColorSpace?,
        displaySyncEnabled: Bool,
        tenBit: Bool,
        showSeamDivider: Bool
    ) {
        let preferredDev = physicalDisplayID != 0 ? CGDirectDisplayCopyCurrentMetalDevice(physicalDisplayID) : nil
        guard let dev = preferredDev ?? MTLCreateSystemDefaultDevice(),
              let cmdQ = dev.makeCommandQueue() else {
            Log.error("metal: no Metal device available")
            return nil
        }

        self.physicalDisplayID = physicalDisplayID
        self.device = dev
        self.commandQueue = cmdQ
        self.canvasSizePx = canvasSizePx
        self.paneRectsPx = paneRectsPx
        self.maxCachedSurfaces = max(12, paneRectsPx.count * 7)
        self.interiorSeamsPx = Self.computeInteriorSeams(paneRectsPx: paneRectsPx)
        self.refreshRate = max(30.0, refreshRate)
        self.displaySyncEnabled = displaySyncEnabled
        self.tenBit = tenBit
        self.showSeamDivider = showSeamDivider
        self.metalPixelFormat = tenBit ? .bgr10a2Unorm : .bgra8Unorm
        self.latestBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.paneFrameCounts = Array(repeating: 0, count: paneRectsPx.count)

        do {
            let lib = try dev.makeLibrary(source: Self.shaderSource, options: nil)
            let vs = lib.makeFunction(name: "vs_quad")

            let blitDesc = MTLRenderPipelineDescriptor()
            blitDesc.vertexFunction = vs
            blitDesc.fragmentFunction = lib.makeFunction(name: "fs_blit")
            blitDesc.colorAttachments[0].pixelFormat = self.metalPixelFormat
            self.blitPipeline = try dev.makeRenderPipelineState(descriptor: blitDesc)

            let divDesc = MTLRenderPipelineDescriptor()
            divDesc.vertexFunction = vs
            divDesc.fragmentFunction = lib.makeFunction(name: "fs_divider")
            divDesc.colorAttachments[0].pixelFormat = self.metalPixelFormat
            divDesc.colorAttachments[0].isBlendingEnabled = true
            divDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            divDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            divDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            divDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.dividerPipeline = try dev.makeRenderPipelineState(descriptor: divDesc)

            let curDesc = MTLRenderPipelineDescriptor()
            curDesc.vertexFunction = vs
            curDesc.fragmentFunction = lib.makeFunction(name: "fs_cursor")
            curDesc.colorAttachments[0].pixelFormat = self.metalPixelFormat
            curDesc.colorAttachments[0].isBlendingEnabled = true
            curDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            curDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            curDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            curDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.cursorPipeline = try dev.makeRenderPipelineState(descriptor: curDesc)
        } catch {
            Log.error("metal: shader compilation failed: \(error)")
            return nil
        }

        layer.device = dev
        layer.pixelFormat = self.metalPixelFormat
        if let colorSpace {
            layer.colorspace = colorSpace
        }
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.drawableSize = canvasSizePx
        layer.displaySyncEnabled = displaySyncEnabled
        layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true
        layer.presentsWithTransaction = false
        layer.contentsGravity = .resize

        Log.info("metal: initialized \(Int(canvasSizePx.width))x\(Int(canvasSizePx.height))px panes=\(paneRectsPx.count) seams=\(interiorSeamsPx.count) fmt=\(tenBit ? "bgr10a2" : "bgra8") vsync=\(displaySyncEnabled) displayLink=\(displaySyncEnabled) directIOSurface=true")
        // QuartzCore forbids calling `layer.nextDrawable()` once a `CAMetalDisplayLink` has been bound to a
        // `CAMetalLayer`. Only attach `CAMetalDisplayLink` when VSync mode is enabled; switching VSync live
        // recreates the compositor with a fresh layer.
        if displaySyncEnabled {
            self.displayLinkDriver = DisplayLinkDriver(layer: layer, refreshRate: self.refreshRate) { [weak self] link, update in
                self?.handleDisplayLinkUpdate(link: link, update: update)
            }
        }
        startStatsTimer()
    }

    deinit {
        stop()
    }

    public func stop() {
        lock.lock()
        let timer = statsTimer
        statsTimer = nil
        let driver = displayLinkDriver
        displayLinkDriver = nil
        stopped = true
        latestBuffers = Array(repeating: nil, count: latestBuffers.count)
        cursorTexture = nil
        cursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
        flashStartSec = 0
        renderScheduled = false
        inFlightGPUCount = 0
        transientVSync = false
        consecutiveDrawableTimeouts = 0
        lastStallNotifySec = 0
        presentedPaneMask = 0
        onStats = nil
        onPanesPresented = nil
        onPipelineStall = nil
        lock.unlock()

        driver?.stop()
        timer?.cancel()

        renderQueue.async { [weak self] in
            guard let self else { return }
            self.surfaceCache.removeAll()
            if let cache = self.fallbackTextureCache {
                CVMetalTextureCacheFlush(cache, 0)
                self.fallbackTextureCache = nil
            }
        }
    }

    public func setDisplaySyncEnabled(_ enabled: Bool) {
        lock.lock()
        let prevEffective = displaySyncEnabled || transientVSync
        displaySyncEnabled = enabled
        let nextEffective = displaySyncEnabled || transientVSync
        let driver = displayLinkDriver
        let targetHz = transientVSync ? min(refreshRate, 60.0) : refreshRate
        let hasPending = !stopped && (submittedSeq != renderedSeq || flashStartSec > 0)
        var immediateDelay: Double? = nil
        if !nextEffective && hasPending {
            immediateDelay = scheduleDelayLocked(cursorOnly: false)
        }
        lock.unlock()
        driver?.setFrameRateRange(maxHz: targetHz)
        driver?.setPaused(!(nextEffective && hasPending))
        if prevEffective != nextEffective {
            DispatchQueue.main.async { [weak self] in
                self?.layer.displaySyncEnabled = nextEffective
            }
        }
        if let immediateDelay {
            scheduleRender(after: immediateDelay)
        }
    }

    /// Temporarily engages VSync pacing during system compositor animations (such as Mission Control)
    /// so unthrottled non-VSync presents never starve WindowServer or Dock animations.
    public func setTransientVSync(_ active: Bool) {
        lock.lock()
        guard !stopped, transientVSync != active else { lock.unlock(); return }
        let prevEffective = displaySyncEnabled || transientVSync
        transientVSync = active
        let nextEffective = displaySyncEnabled || transientVSync
        let driver = displayLinkDriver
        let targetHz = active ? min(refreshRate, 60.0) : refreshRate
        lock.unlock()
        driver?.setFrameRateRange(maxHz: targetHz)
        if prevEffective != nextEffective {
            DispatchQueue.main.async { [weak self] in
                self?.layer.displaySyncEnabled = nextEffective
            }
        }
    }

    /// Clears the Metal-rendered cursor state (e.g., when the decoupled CALayer cursor is active).
    public func clearMetalCursor() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        let hadCursor = cursorTexture != nil || cursorProjected.visible
        cursorTexture = nil
        cursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
        var delay: Double? = nil
        if hadCursor && latestBuffers.contains(where: { $0 != nil }) {
            submittedSeq &+= 1
            delay = scheduleDelayLocked(cursorOnly: false)
        }
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
    }

    /// Schedules an immediate redraw of the latest pane buffers (e.g. right after exiting Mission Control or switching Spaces).
    public func forceRedraw() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        let hasFrame = latestBuffers.contains(where: { $0 != nil })
        var delay: Double? = nil
        if hasFrame {
            submittedSeq &+= 1
            delay = scheduleDelayLocked(cursorOnly: false)
        }
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
    }

    public func setShowSeamDivider(_ show: Bool) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        showSeamDivider = show
        submittedSeq &+= 1
        let delay = scheduleDelayLocked(cursorOnly: false)
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
    }

    /// Triggers a brief ~0.45 s glowing accent border along interior seams so the user sees the active split geometry.
    public func triggerSeamFlash() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        flashStartSec = CACurrentMediaTime()
        submittedSeq &+= 1
        let delay = scheduleDelayLocked(cursorOnly: false)
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
    }

    /// Uploads a new cursor bitmap into a tiny RGBA8 Metal texture (only called when the cursor shape changes).
    /// Supports enlarged macOS Accessibility cursors up to 1024 px by downscaling safely into <= 256 px.
    public func updateCursorShape(_ snapshot: CursorShapeSnapshot) {
        let img = snapshot.cgImage
        let srcW = img.width
        let srcH = img.height
        guard srcW > 0, srcH > 0, srcW <= 1024, srcH <= 1024 else { return }

        let maxDim = 256
        let scaleDown = min(1.0, Double(maxDim) / Double(max(srcW, srcH)))
        let w = max(1, Int((Double(srcW) * scaleDown).rounded()))
        let h = max(1, Int((Double(srcH) * scaleDown).rounded()))

        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = layer.colorspace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return }
        pixels.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }

        lock.lock()
        guard !stopped else { lock.unlock(); return }
        cursorTexture = tex
        submittedSeq &+= 1
        let delay = scheduleDelayLocked(cursorOnly: true)
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
    }

    /// Updates live cursor coordinates and schedules a GPU composite of the cached frames + cursor.
    public func updateCursorPosition(_ projected: CursorCanvasProjector.ProjectedCursor) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        cursorProjected = projected
        let hasFrame = latestBuffers.contains(where: { $0 != nil })
        var delay: Double? = nil
        if hasFrame {
            submittedSeq &+= 1
            delay = scheduleDelayLocked(cursorOnly: true)
        }
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
    }

    /// Clears cached IOSurface -> MTLTexture entries (e.g., when capture streams are replaced) so retired
    /// surfaces are never kept pinned in memory on mostly-static desktops.
    public func invalidateSurfaceCache() {
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.surfaceCache.removeAll()
            if let cache = self.fallbackTextureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
    }

    /// Supplies a freshly captured IOSurface pixel buffer for `paneIndex`.
    public func submitFrame(paneIndex: Int, pixelBuffer: CVPixelBuffer, capturedSec: Double) {
        lock.lock()
        if stopped || paneIndex >= latestBuffers.count {
            lock.unlock()
            return
        }
        latestBuffers[paneIndex] = pixelBuffer
        paneFrameCounts[paneIndex] += 1
        if oldestPendingCaptureSec == 0 || capturedSec < oldestPendingCaptureSec {
            oldestPendingCaptureSec = capturedSec
        }
        submittedSeq &+= 1
        let delay = scheduleDelayLocked(cursorOnly: false)
        lock.unlock()

        if let delay {
            scheduleRender(after: delay)
        }
    }

    /// Must be called with `lock` held.
    /// - When a `CAMetalDisplayLink` is attached (VSync mode), unpauses it so all panes coalesce into one
    ///   hardware-synced render per vblank (returning `nil` so no free-running timer fires).
    /// - Otherwise schedules on `renderQueue` with in-flight GPU backpressure and 60 fps pacing during `transientVSync`.
    private func scheduleDelayLocked(cursorOnly: Bool) -> Double? {
        if let driver = displayLinkDriver {
            driver.setPaused(false)
            return nil
        }
        let maxFlight = transientVSync ? 1 : maxInFlightGPU
        guard !renderScheduled, inFlightGPUCount < maxFlight else { return nil }
        renderScheduled = true
        let now = CACurrentMediaTime()
        let elapsed = max(0, now - lastRenderStartSec)
        let syncPaced = displaySyncEnabled || transientVSync
        let targetFactor: Double = (syncPaced || cursorOnly) ? 0.96 : 0.92
        var minInterval = targetFactor / refreshRate
        if transientVSync {
            minInterval = max(minInterval, 1.0 / 60.0)
        }
        if elapsed >= minInterval {
            return 0
        }
        return minInterval - elapsed
    }

    private func scheduleRender(after delay: Double) {
        if delay <= 0.0005 {
            renderQueue.async { [weak self] in self?.renderFrame() }
        } else {
            renderQueue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.renderFrame() }
        }
    }

    public func clearToBlack() {
        lock.lock()
        let usesDisplayLink = (displayLinkDriver != nil)
        lock.unlock()
        // Never call `layer.nextDrawable()` when `CAMetalDisplayLink` is bound (CanvasWindow is already black).
        guard !usesDisplayLink else { return }

        renderQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let skip = self.stopped || self.submittedSeq > 0 || self.displayLinkDriver != nil
            self.lock.unlock()
            guard !skip,
                  let drawable = self.layer.nextDrawable(),
                  let cmd = self.commandQueue.makeCommandBuffer() else { return }
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = drawable.texture
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
            rp.colorAttachments[0].storeAction = .store
            if let enc = cmd.makeRenderCommandEncoder(descriptor: rp) {
                enc.endEncoding()
            }
            cmd.present(drawable)
            cmd.commit()
        }
    }

    // MARK: - Direct IOSurface Texture Binding with Age-Based Pruning (renderQueue only)

    private func metalFormat(for pb: CVPixelBuffer) -> MTLPixelFormat {
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_32BGRA:
            return .bgra8Unorm
        case kCVPixelFormatType_ARGB2101010LEPacked:
            return .bgr10a2Unorm
        default:
            return metalPixelFormat
        }
    }

    private func resolveTexture(for pb: CVPixelBuffer, retainFallback: inout [CVMetalTexture]) -> MTLTexture? {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let fmt = metalFormat(for: pb)

        if let surfaceRef = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
            let sid = IOSurfaceGetID(surfaceRef)
            let bpr = IOSurfaceGetBytesPerRowOfPlane(surfaceRef, 0)
            if sid != 0, var cached = surfaceCache[sid],
               cached.width == w,
               cached.height == h,
               cached.bytesPerRow == bpr,
               cached.pixelFormat == fmt,
               let cachedSurf = cached.texture.iosurface,
               CFEqual(cachedSurf, surfaceRef) {
                cached.lastUsedFrame = renderFrameIndex
                surfaceCache[sid] = cached
                return cached.texture
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: fmt,
                width: w,
                height: h,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            if let tex = device.makeTexture(descriptor: desc, iosurface: surfaceRef, plane: 0) {
                if sid != 0 {
                    surfaceCache[sid] = CachedSurface(
                        texture: tex,
                        width: w,
                        height: h,
                        bytesPerRow: bpr,
                        pixelFormat: fmt,
                        lastUsedFrame: renderFrameIndex
                    )
                    pruneSurfaceCacheIfNeeded()
                }
                return tex
            }
        }

        if fallbackTextureCache == nil {
            CVMetalTextureCacheCreate(nil, nil, device, nil, &fallbackTextureCache)
        }
        guard let cache = fallbackTextureCache else { return nil }
        var cvTex: CVMetalTexture?
        let st = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, fmt, w, h, 0, &cvTex)
        guard st == kCVReturnSuccess, let cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) else {
            return nil
        }
        retainFallback.append(cvTex)
        return mtlTex
    }

    /// Prunes stale/orphaned IOSurfaces by age without flushing active surfaces (prevents memory pinning & eviction spikes).
    private func pruneSurfaceCacheIfNeeded() {
        guard surfaceCache.count > maxCachedSurfaces || renderFrameIndex % 120 == 0 else { return }
        let cutoff = renderFrameIndex > 90 ? (renderFrameIndex - 90) : 0
        surfaceCache = surfaceCache.filter { $0.value.lastUsedFrame >= cutoff }
        if surfaceCache.count > maxCachedSurfaces {
            let sortedKeys = surfaceCache.sorted { $0.value.lastUsedFrame < $1.value.lastUsedFrame }.map(\.key)
            for k in sortedKeys.prefix(surfaceCache.count - maxCachedSurfaces) {
                surfaceCache.removeValue(forKey: k)
            }
        }
    }

    // MARK: - Render Pass

    /// Driven by `CAMetalDisplayLink` when VSync or Mission Control pacing is active.
    /// Acquires the hardware-paced drawable directly on the display deadline with zero blocking `nextDrawable()` waits,
    /// coalesces all pane updates within each refresh interval, and auto-pauses when desktops are static.
    private func handleDisplayLinkUpdate(link: CAMetalDisplayLink, update: CAMetalDisplayLink.Update) {
        lock.lock()
        // CAMetalDisplayLink already paces directly to the next scanout deadline; keeping 1 in-flight GPU
        // submission avoids queuing an extra buffered frame and lowers end-to-end latency.
        let maxFlight = 1
        let hasPending = !stopped && (submittedSeq != renderedSeq || flashStartSec > 0)
        if stopped || displayLinkDriver == nil || !hasPending {
            link.isPaused = true
            lock.unlock()
            return
        }
        if inFlightGPUCount >= maxFlight {
            lock.unlock()
            return
        }
        let now = CACurrentMediaTime()
        lastRenderStartSec = now
        consecutiveDrawableTimeouts = 0
        lock.unlock()

        let drawable = update.drawable
        renderQueue.sync {
            self.encodeAndPresent(drawable: drawable, now: now, fromDisplayLink: true)
        }
    }

    private func renderFrame() {
        let now = CACurrentMediaTime()
        lock.lock()
        if let driver = displayLinkDriver {
            renderScheduled = false
            let hasPending = !stopped && (submittedSeq != renderedSeq || flashStartSec > 0)
            lock.unlock()
            driver.setPaused(!hasPending)
            return
        }
        let maxFlight = transientVSync ? 1 : maxInFlightGPU
        if stopped || inFlightGPUCount >= maxFlight {
            renderScheduled = false
            lock.unlock()
            return
        }
        lastRenderStartSec = now
        lock.unlock()

        let drawableWaitStart = CACurrentMediaTime()
        guard let drawable = layer.nextDrawable() else {
            let nowAfterWait = CACurrentMediaTime()
            let waitMs = (nowAfterWait - drawableWaitStart) * 1000.0
            lock.lock()
            let flashActive = flashStartSec > 0
            let hasPending = !stopped && (submittedSeq != renderedSeq || flashActive)
            droppedCount += 1
            consecutiveDrawableTimeouts += 1
            let timeouts = consecutiveDrawableTimeouts
            // Rate-limited persistent stall callback: fires at >= 3 consecutive timeouts and repeats every 2.5s
            // while still stalled so a stall starting during Mission Control or cooldown never stops recovering.
            var stallCb: (() -> Void)?
            if !stopped && timeouts >= 3 && (nowAfterWait - lastStallNotifySec) >= 2.5 {
                lastStallNotifySec = nowAfterWait
                stallCb = onPipelineStall
            }
            let shouldScheduleRetry = hasPending
            renderScheduled = shouldScheduleRetry
            lock.unlock()
            if timeouts <= 5 || timeouts % 5 == 0 {
                Log.warn(String(format: "metal: nextDrawable() timed out after %.0f ms (consecutive=%d)", waitMs, timeouts))
            }
            if let stallCb {
                DispatchQueue.main.async { stallCb() }
            }
            if shouldScheduleRetry {
                renderQueue.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                    self?.renderFrame()
                }
            }
            return
        }
        let drawableWaitMs = (CACurrentMediaTime() - drawableWaitStart) * 1000.0
        if drawableWaitMs > 100.0 {
            Log.warn(String(format: "metal: nextDrawable() stalled %.0f ms", drawableWaitMs))
        }
        lock.lock()
        consecutiveDrawableTimeouts = 0
        lock.unlock()

        encodeAndPresent(drawable: drawable, now: now, fromDisplayLink: false)
    }

    /// Runs strictly on `renderQueue` (shared between immediate-present mode and `CAMetalDisplayLink`).
    private func encodeAndPresent(drawable: CAMetalDrawable, now: Double, fromDisplayLink: Bool) {
        guard let cmd = commandQueue.makeCommandBuffer() else {
            lock.lock()
            droppedCount += 1
            let retry = !stopped && !fromDisplayLink && !renderScheduled && (submittedSeq != renderedSeq || flashStartSec > 0)
            if retry { renderScheduled = true }
            lock.unlock()
            if retry {
                renderQueue.asyncAfter(deadline: .now() + 0.006) { [weak self] in self?.renderFrame() }
            }
            return
        }

        lock.lock()
        if stopped {
            renderScheduled = false
            lock.unlock()
            return
        }
        let buffers = latestBuffers
        let captureSec = oldestPendingCaptureSec
        oldestPendingCaptureSec = 0
        let drawDivider = showSeamDivider
        let flashStart = flashStartSec
        let curTex = cursorTexture
        let curProj = cursorProjected
        let seqSnapshot = submittedSeq
        if !fromDisplayLink {
            renderScheduled = false
        }
        lock.unlock()

        renderFrameIndex &+= 1
        if renderFrameIndex % 120 == 0 {
            pruneSurfaceCacheIfNeeded()
        }

        // Resolve all pane textures BEFORE configuring loadAction so any missing/unresolvable pane clears cleanly.
        var resolvedPanes: [(rect: CGRect, texture: MTLTexture)] = []
        resolvedPanes.reserveCapacity(buffers.count)
        var resolvedPaneMask: UInt64 = 0
        var retainedBuffers: [CVPixelBuffer] = []
        retainedBuffers.reserveCapacity(buffers.count)
        var retainedFallback: [CVMetalTexture] = []

        for (paneIdx, (rect, maybePB)) in zip(paneRectsPx, buffers).enumerated() {
            guard let pb = maybePB,
                  let mtlTex = resolveTexture(for: pb, retainFallback: &retainedFallback) else {
                continue
            }
            retainedBuffers.append(pb)
            resolvedPanes.append((rect, mtlTex))
            if paneIdx < 64 {
                resolvedPaneMask |= (UInt64(1) << UInt64(paneIdx))
            }
        }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = (resolvedPanes.count < paneRectsPx.count) ? .clear : .dontCare
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        rp.colorAttachments[0].storeAction = .store

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rp) else {
            lock.lock()
            droppedCount += 1
            if captureSec > 0 && (oldestPendingCaptureSec == 0 || captureSec < oldestPendingCaptureSec) {
                oldestPendingCaptureSec = captureSec
            }
            let shouldRetry = !stopped && !fromDisplayLink && !renderScheduled && (submittedSeq != renderedSeq || flashStartSec > 0)
            if shouldRetry {
                renderScheduled = true
            }
            lock.unlock()
            if shouldRetry {
                renderQueue.asyncAfter(deadline: .now() + 0.016) { [weak self] in self?.renderFrame() }
            }
            return
        }
        // Advance renderedSeq only after the render encoder is created so encoder failures never drop the final frame.
        lock.lock()
        renderedSeq = seqSnapshot
        lock.unlock()
        enc.setRenderPipelineState(blitPipeline)

        let drawableW = Double(drawable.texture.width)
        let drawableH = Double(drawable.texture.height)
        let scaleX = canvasSizePx.width > 0 ? drawableW / Double(canvasSizePx.width) : 1.0
        let scaleY = canvasSizePx.height > 0 ? drawableH / Double(canvasSizePx.height) : 1.0

        for (rect, mtlTex) in resolvedPanes {
            let x0 = min(drawableW, max(0, (Double(rect.minX) * scaleX).rounded()))
            let x1 = min(drawableW, max(x0, (Double(rect.maxX) * scaleX).rounded()))
            let y0 = min(drawableH, max(0, (Double(rect.minY) * scaleY).rounded()))
            let y1 = min(drawableH, max(y0, (Double(rect.maxY) * scaleY).rounded()))
            guard x1 > x0 && y1 > y0 else { continue }
            enc.setViewport(MTLViewport(
                originX: x0,
                originY: y0,
                width: x1 - x0,
                height: y1 - y0,
                znear: 0,
                zfar: 1
            ))
            enc.setFragmentTexture(mtlTex, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        // Draw permanent 2px seam dividers and/or fading accent seam flash along all 1D/2D interior seams.
        let flashElapsed = now - flashStart
        let flashAlpha: Float = (flashStart > 0 && flashElapsed >= 0 && flashElapsed < flashDurationSec)
            ? Float(1.0 - (flashElapsed / flashDurationSec))
            : 0
        let drewFlash = flashAlpha > 0.01

        if (drawDivider || drewFlash) && !interiorSeamsPx.isEmpty {
            enc.setRenderPipelineState(dividerPipeline)
            var color: SIMD4<Float>
            let extraThickness: Double
            if drewFlash {
                color = SIMD4<Float>(0.22, 0.56, 1.0, 0.78 * flashAlpha)
                extraThickness = 4.0
            } else {
                color = SIMD4<Float>(0.08, 0.08, 0.10, 1.0)
                extraThickness = 2.0
            }
            enc.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.size, index: 0)

            for seam in interiorSeamsPx {
                let isVertical = seam.width <= seam.height
                let x0: Double, y0: Double, w: Double, h: Double
                if isVertical {
                    x0 = max(0, (Double(seam.minX) * scaleX).rounded() - extraThickness / 2.0)
                    y0 = min(drawableH, max(0, (Double(seam.minY) * scaleY).rounded()))
                    w = min(extraThickness, drawableW - x0)
                    h = max(0, min(drawableH, (Double(seam.maxY) * scaleY).rounded()) - y0)
                } else {
                    x0 = min(drawableW, max(0, (Double(seam.minX) * scaleX).rounded()))
                    y0 = max(0, (Double(seam.minY) * scaleY).rounded() - extraThickness / 2.0)
                    w = max(0, min(drawableW, (Double(seam.maxX) * scaleX).rounded()) - x0)
                    h = min(extraThickness, drawableH - y0)
                }
                guard w > 0, h > 0 else { continue }
                enc.setViewport(MTLViewport(originX: x0, originY: y0, width: w, height: h, znear: 0, zfar: 1))
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        // Blend zero-latency cursor sprite directly in the same GPU render pass.
        if curProj.visible, let curTex {
            let cx = Double(curProj.canvasRectPx.minX) * scaleX
            let cy = Double(curProj.canvasRectPx.minY) * scaleY
            let cw = max(1, Double(curProj.canvasRectPx.width) * scaleX)
            let ch = max(1, Double(curProj.canvasRectPx.height) * scaleY)
            let vx0 = max(0, cx)
            let vy0 = max(0, cy)
            let vx1 = min(drawableW, cx + cw)
            let vy1 = min(drawableH, cy + ch)
            if vx1 > vx0 && vy1 > vy0 {
                var uvBounds = SIMD4<Float>(
                    Float((vx0 - cx) / cw),
                    Float((vy0 - cy) / ch),
                    Float((vx1 - cx) / cw),
                    Float((vy1 - cy) / ch)
                )
                enc.setRenderPipelineState(cursorPipeline)
                enc.setViewport(MTLViewport(originX: vx0, originY: vy0, width: vx1 - vx0, height: vy1 - vy0, znear: 0, zfar: 1))
                enc.setFragmentBytes(&uvBounds, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
                enc.setFragmentTexture(curTex, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        enc.endEncoding()

        drawable.addPresentedHandler { [weak self] presentedDrawable in
            guard let self else { return }
            let rawPT = presentedDrawable.presentedTime
            // Hardware displays report scanout time (`rawPT > 0`); virtual/non-scanout displays (e.g. simulated
            // ultrawide or some DisplayLink paths) report `0.0` even when presentation succeeded.
            let effectivePT = rawPT > 0 ? rawPT : CACurrentMediaTime()
            self.lock.lock()
            var spikeMs: Double = 0
            var newlyPresentedMask: UInt64 = 0
            var presentedCb: ((UInt64) -> Void)?
            self.presentedCount += 1
            if resolvedPaneMask != 0 && (resolvedPaneMask & ~self.presentedPaneMask) != 0 {
                self.presentedPaneMask |= resolvedPaneMask
                newlyPresentedMask = self.presentedPaneMask
                presentedCb = self.onPanesPresented
            }
            if captureSec > 0 && effectivePT >= captureSec {
                let ms = (effectivePT - captureSec) * 1000.0
                if ms < 500.0 {
                    self.latenciesMs.append(ms)
                } else {
                    spikeMs = ms
                }
            }
            self.lock.unlock()
            if let presentedCb {
                DispatchQueue.main.async { presentedCb(newlyPresentedMask) }
            }
            if spikeMs >= 500.0 {
                Log.warn(String(format: "metal: presentation latency spike %.0f ms", spikeMs))
            }
        }

        lock.lock()
        inFlightGPUCount += 1
        lock.unlock()

        cmd.present(drawable)
        cmd.addCompletedHandler { [weak self] completedCmd in
            _ = retainedBuffers
            _ = retainedFallback
            let cmdErr = completedCmd.error
            if let err = cmdErr {
                Log.warn("metal: command buffer completed with error: \(err.localizedDescription)")
            }
            guard let self else { return }
            self.lock.lock()
            if self.inFlightGPUCount > 0 { self.inFlightGPUCount -= 1 }
            if cmdErr != nil && !self.stopped {
                self.submittedSeq &+= 1
            }
            let hasPending = !self.stopped && (self.submittedSeq != self.renderedSeq || self.flashStartSec > 0)
            let delay = hasPending ? self.scheduleDelayLocked(cursorOnly: false) : nil
            self.lock.unlock()
            if let delay {
                self.scheduleRender(after: delay)
            }
        }
        cmd.commit()

        // Schedule next frame cleanly:
        // - Real pending frames run at full speed (never clamped to 60 Hz during flash).
        // - If a seam flash was drawn, always schedule a follow-up until one clean frame with flashAlpha == 0 is drawn.
        lock.lock()
        if flashStart > 0 && !drewFlash && flashStartSec == flashStart {
            flashStartSec = 0
        }
        let hasNewFrames = !stopped && submittedSeq != renderedSeq
        let needsFlashStep = !stopped && flashStartSec > 0
        var nextDelay: Double? = nil
        if hasNewFrames {
            nextDelay = scheduleDelayLocked(cursorOnly: false)
        } else if needsFlashStep {
            if let d = scheduleDelayLocked(cursorOnly: false) {
                nextDelay = max(d, 0.016)
            }
        }
        lock.unlock()

        if let nextDelay {
            scheduleRender(after: nextDelay)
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
        lock.lock()
        statsTimer = timer
        lock.unlock()
    }

    private func emitStats() {
        let now = CACurrentMediaTime()
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        let dt = max(0.05, now - lastStatsTimeSec)
        lastStatsTimeSec = now

        let compFPS = Double(presentedCount) / dt
        let pFPS = paneFrameCounts.map { Double($0) / dt }
        let dropped = droppedCount

        let sorted = latenciesMs.sorted()
        let med = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let cb = onStats

        presentedCount = 0
        droppedCount = 0
        paneFrameCounts = Array(repeating: 0, count: paneFrameCounts.count)
        latenciesMs.removeAll(keepingCapacity: true)
        lock.unlock()

        let stats = CompositorStats(
            compositeFPS: compFPS,
            paneFPS: pFPS,
            medianLatencyMs: med,
            p95LatencyMs: p95,
            maxLatencyMs: sorted.last ?? 0,
            maxCommitMs: 0,
            droppedFrames: dropped,
            coalescedFrames: 0,
            cursorCommitsPerSec: 0,
            resolutionPx: canvasSizePx,
            refreshRate: refreshRate,
            backend: .metal
        )
        if let cb {
            DispatchQueue.main.async { cb(stats) }
        }
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 pos [[position]];
        float2 uv;
    };

    vertex VertexOut vs_quad(uint vid [[vertex_id]]) {
        float2 uv = float2((vid & 1) ? 1.0 : 0.0, (vid & 2) ? 1.0 : 0.0);
        VertexOut out;
        out.pos = float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
        out.uv = uv;
        return out;
    }

    // Linear filtering is bit-exact identical to nearest at 1:1 pixel mapping and stays smooth under fractional scaling.
    fragment half4 fs_blit(VertexOut in [[stage_in]], texture2d<half> tex [[texture(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        return half4(tex.sample(s, in.uv).rgb, 1.0h);
    }

    fragment half4 fs_divider(VertexOut in [[stage_in]], constant float4 &color [[buffer(0)]]) {
        return half4(color);
    }

    fragment half4 fs_cursor(
        VertexOut in [[stage_in]],
        constant float4 &uvBounds [[buffer(0)]],
        texture2d<half> tex [[texture(0)]]
    ) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 uv = float2(
            mix(uvBounds.x, uvBounds.z, in.uv.x),
            mix(uvBounds.y, uvBounds.w, in.uv.y)
        );
        return tex.sample(s, uv);
    }
    """
}

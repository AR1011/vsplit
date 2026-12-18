import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import Metal
import QuartzCore

/// Live rendering telemetry emitted once per second by MetalCompositor.
public struct CompositorStats: Equatable, Sendable {
    public let compositeFPS: Double
    public let paneFPS: [Double]
    public let medianLatencyMs: Double
    public let p95LatencyMs: Double
    public let droppedFrames: Int
    public let resolutionPx: CGSize
    public let refreshRate: Double

    public init(
        compositeFPS: Double,
        paneFPS: [Double],
        medianLatencyMs: Double,
        p95LatencyMs: Double,
        droppedFrames: Int,
        resolutionPx: CGSize,
        refreshRate: Double
    ) {
        self.compositeFPS = compositeFPS
        self.paneFPS = paneFPS
        self.medianLatencyMs = medianLatencyMs
        self.p95LatencyMs = p95LatencyMs
        self.droppedFrames = droppedFrames
        self.resolutionPx = resolutionPx
        self.refreshRate = refreshRate
    }

    public static let empty = CompositorStats(
        compositeFPS: 0,
        paneFPS: [],
        medianLatencyMs: 0,
        p95LatencyMs: 0,
        droppedFrames: 0,
        resolutionPx: .zero,
        refreshRate: 60
    )
}

/// Zero-copy Metal compositor that draws 2–4 virtual display IOSurfaces into a single CAMetalLayer covering
/// the physical monitor in one GPU render pass.
///
/// Highlights:
/// - **Direct `IOSurface → MTLTexture` caching:** Wraps each recycled SCK `IOSurfaceID` once via
///   `device.makeTexture(descriptor:iosurface:plane:)` — zero per-frame CoreVideo wrapper allocations.
/// - **Zero-wait minimum-interval pacer:** Renders immediately (~3.5–5 ms) on single-pane updates while coalescing
///   rapid multi-pane bursts into a single GPU pass so the 3-drawable pool never thrashes.
/// - **Optional zero-latency Metal cursor pass:** Blends the system cursor directly at live pointer coordinates
///   without waking `ScreenCaptureKit`.
/// - **2D seam dividers & brief layout flash:** Draws vertical and horizontal interior seams (for 2×2 / Main+2)
///   and smoothly fades an accent flash on activation or layout change.
public final class MetalCompositor {
    public let layer = CAMetalLayer()

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let blitPipeline: MTLRenderPipelineState
    private let dividerPipeline: MTLRenderPipelineState
    private let cursorPipeline: MTLRenderPipelineState

    /// Direct IOSurfaceID -> MTLTexture cache (accessed strictly on `renderQueue`).
    private var surfaceCache: [IOSurfaceID: (texture: MTLTexture, width: Int, height: Int)] = [:]
    /// Defensive fallback if a non-IOSurface CVPixelBuffer is ever submitted (accessed strictly on `renderQueue`).
    private var fallbackTextureCache: CVMetalTextureCache?

    private let physicalDisplayID: CGDirectDisplayID
    private let canvasSizePx: CGSize
    private let paneRectsPx: [CGRect]
    private let interiorSeamsPx: [CGRect]
    private let refreshRate: Double
    private let minPresentIntervalSec: Double
    private let tenBit: Bool
    private let metalPixelFormat: MTLPixelFormat

    private let renderQueue = DispatchQueue(label: "dev.vsplit.metal.render", qos: .userInteractive)
    private let lock = NSLock()

    private var latestBuffers: [CVPixelBuffer?]
    private var oldestPendingCaptureSec: Double = 0
    private var submittedSeq: UInt64 = 0
    private var renderedSeq: UInt64 = 0
    private var lastRenderStartSec: Double = 0
    private var renderScheduled = false
    private var stopped = false
    private var showSeamDivider: Bool
    private var firstFrameNotified = false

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
    /// Fired once on the main queue when the first real captured frame is submitted.
    public var onFirstFrame: (() -> Void)?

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
        guard let dev = MTLCreateSystemDefaultDevice(),
              let cmdQ = dev.makeCommandQueue() else {
            Log.error("metal: no Metal device available")
            return nil
        }

        self.physicalDisplayID = physicalDisplayID
        self.device = dev
        self.commandQueue = cmdQ
        self.canvasSizePx = canvasSizePx
        self.paneRectsPx = paneRectsPx
        self.interiorSeamsPx = Self.computeInteriorSeams(paneRectsPx: paneRectsPx, canvasSizePx: canvasSizePx)
        self.refreshRate = max(30.0, refreshRate)
        self.minPresentIntervalSec = 0.72 / self.refreshRate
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
            // CGImage drawn into premultipliedLast RGBA8 uses standard premultiplied alpha blending.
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

        Log.info("metal: initialized \(Int(canvasSizePx.width))x\(Int(canvasSizePx.height))px panes=\(paneRectsPx.count) seams=\(interiorSeamsPx.count) fmt=\(tenBit ? "bgr10a2" : "bgra8") vsync=\(displaySyncEnabled) directIOSurface=true")
        startStatsTimer()
    }

    deinit {
        stop()
    }

    public func stop() {
        statsTimer?.cancel()
        statsTimer = nil

        lock.lock()
        stopped = true
        latestBuffers = Array(repeating: nil, count: latestBuffers.count)
        cursorTexture = nil
        cursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
        renderScheduled = false
        onStats = nil
        onFirstFrame = nil
        lock.unlock()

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
        DispatchQueue.main.async { [weak self] in
            self?.layer.displaySyncEnabled = enabled
        }
    }

    public func setShowSeamDivider(_ show: Bool) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        showSeamDivider = show
        submittedSeq &+= 1
        let delay = scheduleDelayLocked(now: CACurrentMediaTime())
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
    }

    /// Triggers a brief ~0.45 s glowing accent border along interior seams so the user sees the active split geometry.
    public func triggerSeamFlash() {
        let now = CACurrentMediaTime()
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        flashStartSec = now
        submittedSeq &+= 1
        let delay = scheduleDelayLocked(now: now)
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
    }

    /// Uploads a new cursor bitmap into a tiny RGBA8 Metal texture (only called when the cursor shape changes).
    public func updateCursorShape(_ snapshot: CursorShapeSnapshot) {
        let img = snapshot.cgImage
        let w = img.width
        let h = img.height
        guard w > 0, h > 0, w <= 256, h <= 256 else { return }

        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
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

        let now = CACurrentMediaTime()
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        cursorTexture = tex
        submittedSeq &+= 1
        let delay = scheduleDelayLocked(now: now)
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
    }

    /// Updates live cursor coordinates and schedules an immediate GPU composite of the cached frames + cursor.
    public func updateCursorPosition(_ projected: CursorCanvasProjector.ProjectedCursor) {
        let now = CACurrentMediaTime()
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        cursorProjected = projected
        // Only trigger a mouse-only redraw if we have at least one frame to display.
        let hasFrame = latestBuffers.contains(where: { $0 != nil })
        var delay: Double? = nil
        if hasFrame {
            submittedSeq &+= 1
            delay = scheduleDelayLocked(now: now)
        }
        lock.unlock()
        if let delay { scheduleRender(after: delay) }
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
        let delay = scheduleDelayLocked(now: capturedSec)
        var firstCallback: (() -> Void)?
        if !firstFrameNotified {
            firstFrameNotified = true
            firstCallback = onFirstFrame
        }
        lock.unlock()

        if let firstCallback {
            DispatchQueue.main.async { firstCallback() }
        }
        if let delay {
            scheduleRender(after: delay)
        }
    }

    private func scheduleDelayLocked(now: Double) -> Double? {
        guard !renderScheduled else { return nil }
        renderScheduled = true
        let elapsed = now - lastRenderStartSec
        if elapsed >= minPresentIntervalSec {
            return 0
        }
        return minPresentIntervalSec - elapsed
    }

    private func scheduleRender(after delay: Double) {
        if delay <= 0.0005 {
            renderQueue.async { [weak self] in self?.renderFrame() }
        } else {
            renderQueue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.renderFrame() }
        }
    }

    public func clearToBlack() {
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isStopped = self.stopped
            self.lock.unlock()
            guard !isStopped,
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

    // MARK: - Direct IOSurface Texture Binding (renderQueue only)

    private func resolveTexture(for pb: CVPixelBuffer, retainFallback: inout [CVMetalTexture]) -> MTLTexture? {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)

        if let surfaceRef = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
            let sid = IOSurfaceGetID(surfaceRef)
            if sid != 0, let cached = surfaceCache[sid], cached.width == w, cached.height == h {
                return cached.texture
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: metalPixelFormat,
                width: w,
                height: h,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            if let tex = device.makeTexture(descriptor: desc, iosurface: surfaceRef, plane: 0) {
                if sid != 0 {
                    if surfaceCache.count >= 36 {
                        surfaceCache.removeAll(keepingCapacity: true)
                    }
                    surfaceCache[sid] = (tex, w, h)
                }
                return tex
            }
        }

        // Fallback for non-IOSurface pixel buffers.
        if fallbackTextureCache == nil {
            CVMetalTextureCacheCreate(nil, nil, device, nil, &fallbackTextureCache)
        }
        guard let cache = fallbackTextureCache else { return nil }
        var cvTex: CVMetalTexture?
        let st = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, metalPixelFormat, w, h, 0, &cvTex)
        guard st == kCVReturnSuccess, let cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) else {
            return nil
        }
        retainFallback.append(cvTex)
        return mtlTex
    }

    // MARK: - Render Pass

    private func renderFrame() {
        let now = CACurrentMediaTime()
        lock.lock()
        if stopped {
            renderScheduled = false
            lock.unlock()
            return
        }
        lastRenderStartSec = now
        lock.unlock()

        guard let drawable = layer.nextDrawable() else {
            lock.lock()
            let hasPending = !stopped && submittedSeq != renderedSeq
            droppedCount += 1
            renderScheduled = hasPending
            lock.unlock()
            if hasPending {
                renderQueue.asyncAfter(deadline: .now() + 0.006) { [weak self] in
                    self?.renderFrame()
                }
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
        renderedSeq = submittedSeq
        renderScheduled = false
        lock.unlock()

        guard let cmd = commandQueue.makeCommandBuffer() else { return }

        let hasMissing = buffers.contains(where: { $0 == nil })
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = hasMissing ? .clear : .dontCare
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        rp.colorAttachments[0].storeAction = .store

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setRenderPipelineState(blitPipeline)

        var retainedBuffers: [CVPixelBuffer] = []
        retainedBuffers.reserveCapacity(buffers.count)
        var retainedFallback: [CVMetalTexture] = []

        let drawableW = Double(drawable.texture.width)
        let drawableH = Double(drawable.texture.height)
        let scaleX = canvasSizePx.width > 0 ? drawableW / Double(canvasSizePx.width) : 1.0
        let scaleY = canvasSizePx.height > 0 ? drawableH / Double(canvasSizePx.height) : 1.0

        for (rect, maybePB) in zip(paneRectsPx, buffers) {
            guard let pb = maybePB,
                  let mtlTex = resolveTexture(for: pb, retainFallback: &retainedFallback) else {
                continue
            }
            retainedBuffers.append(pb)

            let x0 = (Double(rect.minX) * scaleX).rounded()
            let x1 = (Double(rect.maxX) * scaleX).rounded()
            let y0 = (Double(rect.minY) * scaleY).rounded()
            let y1 = (Double(rect.maxY) * scaleY).rounded()
            enc.setViewport(MTLViewport(
                originX: x0,
                originY: y0,
                width: max(1, x1 - x0),
                height: max(1, y1 - y0),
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

        if (drawDivider || flashAlpha > 0.01) && !interiorSeamsPx.isEmpty {
            enc.setRenderPipelineState(dividerPipeline)
            var color: SIMD4<Float>
            let extraThickness: Double
            if flashAlpha > 0.01 {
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
                    y0 = (Double(seam.minY) * scaleY).rounded()
                    w = min(extraThickness, drawableW - x0)
                    h = max(1, (Double(seam.maxY) * scaleY).rounded() - y0)
                } else {
                    x0 = (Double(seam.minX) * scaleX).rounded()
                    y0 = max(0, (Double(seam.minY) * scaleY).rounded() - extraThickness / 2.0)
                    w = max(1, (Double(seam.maxX) * scaleX).rounded() - x0)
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
            // Clip viewport safely inside drawable bounds so Metal never rejects negative viewport origins near screen edges.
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
            let pt = presentedDrawable.presentedTime
            self.lock.lock()
            if pt > 0 {
                self.presentedCount += 1
                if captureSec > 0 && pt >= captureSec {
                    let ms = (pt - captureSec) * 1000.0
                    if ms < 500.0 {
                        self.latenciesMs.append(ms)
                    }
                }
            } else {
                self.droppedCount += 1
            }
            self.lock.unlock()
        }

        cmd.present(drawable)
        // Retain underlying CVPixelBuffers until GPU finishes sampling their IOSurfaces.
        cmd.addCompletedHandler { _ in
            _ = retainedBuffers
            _ = retainedFallback
        }
        cmd.commit()

        // Continue driving seam flash fade-out or pick up any frame that arrived while encoding.
        lock.lock()
        let keepFlashing = !stopped && flashStart > 0 && (CACurrentMediaTime() - flashStart) < flashDurationSec
        let nextDelay: Double?
        if !stopped && submittedSeq != renderedSeq {
            nextDelay = scheduleDelayLocked(now: CACurrentMediaTime())
        } else if keepFlashing {
            nextDelay = scheduleDelayLocked(now: CACurrentMediaTime()) ?? nil
        } else {
            nextDelay = nil
        }
        lock.unlock()
        if let nextDelay {
            scheduleRender(after: max(nextDelay, keepFlashing ? 0.016 : 0))
        }
    }

    /// Computes all vertical and horizontal interior seam segments between panes (works for 1D columns and 2D grids).
    private static func computeInteriorSeams(paneRectsPx: [CGRect], canvasSizePx: CGSize) -> [CGRect] {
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
        statsTimer = timer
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
            droppedFrames: dropped,
            resolutionPx: canvasSizePx,
            refreshRate: refreshRate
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

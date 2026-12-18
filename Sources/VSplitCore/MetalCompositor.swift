import CoreGraphics
import CoreVideo
import Foundation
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

/// Zero-copy Metal compositor that draws all virtual display IOSurfaces side-by-side into a single CAMetalLayer
/// covering the physical monitor in one GPU render pass.
///
/// Pacing: Uses a zero-wait minimum-interval pacer (`minInterval = 0.72 / refreshRate`) instead of a phase-locked
/// DisplayLink wait. The first frame after idle (or any frame arriving at normal refresh cadence) renders immediately
/// in ~3.5-5 ms with zero phase delay, while bursts from 2-3 asynchronous ScreenCaptureKit streams within the same
/// refresh window coalesce into a single GPU pass without overflowing the 3-drawable pool or halving FPS.
public final class MetalCompositor {
    public let layer = CAMetalLayer()

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let dividerPipeline: MTLRenderPipelineState
    /// Accessed exclusively on `renderQueue`.
    private var textureCache: CVMetalTextureCache?
    private var framesSinceFlush = 0

    private let physicalDisplayID: CGDirectDisplayID
    private let canvasSizePx: CGSize
    private let paneRectsPx: [CGRect]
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
        self.refreshRate = max(30.0, refreshRate)
        // Allow immediate presentation at full display refresh while coalescing sub-frame multi-pane bursts.
        self.minPresentIntervalSec = 0.72 / self.refreshRate
        self.tenBit = tenBit
        self.showSeamDivider = showSeamDivider
        self.metalPixelFormat = tenBit ? .bgr10a2Unorm : .bgra8Unorm
        self.latestBuffers = Array(repeating: nil, count: paneRectsPx.count)
        self.paneFrameCounts = Array(repeating: 0, count: paneRectsPx.count)

        do {
            let lib = try dev.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "vs_quad")
            desc.fragmentFunction = lib.makeFunction(name: "fs_blit")
            desc.colorAttachments[0].pixelFormat = self.metalPixelFormat
            self.pipeline = try dev.makeRenderPipelineState(descriptor: desc)

            let divDesc = MTLRenderPipelineDescriptor()
            divDesc.vertexFunction = lib.makeFunction(name: "vs_quad")
            divDesc.fragmentFunction = lib.makeFunction(name: "fs_divider")
            divDesc.colorAttachments[0].pixelFormat = self.metalPixelFormat
            self.dividerPipeline = try dev.makeRenderPipelineState(descriptor: divDesc)
        } catch {
            Log.error("metal: shader compilation failed: \(error)")
            return nil
        }

        var cache: CVMetalTextureCache?
        let cacheErr = CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache)
        guard cacheErr == kCVReturnSuccess, let cache else {
            Log.error("metal: CVMetalTextureCacheCreate failed (\(cacheErr))")
            return nil
        }
        self.textureCache = cache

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

        Log.info("metal: initialized \(Int(canvasSizePx.width))x\(Int(canvasSizePx.height))px panes=\(paneRectsPx.count) fmt=\(tenBit ? "bgr10a2" : "bgra8") vsync=\(displaySyncEnabled) minInterval=\(String(format: "%.2f", minPresentIntervalSec * 1000))ms")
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
        renderScheduled = false
        onStats = nil
        onFirstFrame = nil
        lock.unlock()

        // Flush and release CVMetalTextureCache strictly on renderQueue to avoid racing renderFrame().
        renderQueue.async { [weak self] in
            guard let self else { return }
            if let cache = self.textureCache {
                CVMetalTextureCacheFlush(cache, 0)
                self.textureCache = nil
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

        if let delay {
            scheduleRender(after: delay)
        }
    }

    /// Supplies a freshly captured IOSurface pixel buffer for `paneIndex`.
    /// Renders immediately when pacing budget allows (~3.5-5 ms to glass), or coalesces sub-frame bursts from
    /// multiple panes into a single GPU pass so the 3-drawable pool never thrashes.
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

    /// Must be called with `lock` held. Returns nil if a render is already scheduled, `0` for immediate dispatch,
    /// or a positive delay (in seconds) to coalesce a rapid multi-pane burst.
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

    /// Draws an initial dark background immediately so the canvas never flashes uninitialized memory while SCK starts.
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

    // MARK: - Render Pass

    private func renderFrame() {
        lock.lock()
        if stopped {
            renderScheduled = false
            lock.unlock()
            return
        }
        lastRenderStartSec = CACurrentMediaTime()
        lock.unlock()

        // Acquire the next drawable BEFORE snapshotting latestBuffers so we always composite the freshest frames.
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
        renderedSeq = submittedSeq
        renderScheduled = false
        lock.unlock()

        guard let cache = textureCache,
              let cmd = commandQueue.makeCommandBuffer() else {
            return
        }

        // Periodic housekeeping on renderQueue prevents CoreVideo texture cache growth over long sessions.
        framesSinceFlush += 1
        if framesSinceFlush >= 120 {
            framesSinceFlush = 0
            CVMetalTextureCacheFlush(cache, 0)
        }

        let hasMissing = buffers.contains(where: { $0 == nil })
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = hasMissing ? .clear : .dontCare
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        rp.colorAttachments[0].storeAction = .store

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setRenderPipelineState(pipeline)

        var retainedTextures: [CVMetalTexture] = []
        retainedTextures.reserveCapacity(buffers.count)

        let drawableW = Double(drawable.texture.width)
        let drawableH = Double(drawable.texture.height)
        let scaleX = canvasSizePx.width > 0 ? drawableW / Double(canvasSizePx.width) : 1.0
        let scaleY = canvasSizePx.height > 0 ? drawableH / Double(canvasSizePx.height) : 1.0

        for (rect, maybePB) in zip(paneRectsPx, buffers) {
            guard let pb = maybePB else { continue }
            var cvTex: CVMetalTexture?
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let st = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pb, nil, metalPixelFormat, w, h, 0, &cvTex
            )
            guard st == kCVReturnSuccess, let cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) else {
                continue
            }
            retainedTextures.append(cvTex)

            let x0 = (Double(rect.minX) * scaleX).rounded()
            let x1 = (Double(rect.maxX) * scaleX).rounded()
            let y0 = (Double(rect.minY) * scaleY).rounded()
            let y1 = (Double(rect.maxY) * scaleY).rounded()
            let vp = MTLViewport(
                originX: x0,
                originY: y0,
                width: max(1, x1 - x0),
                height: max(1, y1 - y0),
                znear: 0,
                zfar: 1
            )
            enc.setViewport(vp)
            enc.setFragmentTexture(mtlTex, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        if drawDivider && paneRectsPx.count > 1 {
            enc.setRenderPipelineState(dividerPipeline)
            for rect in paneRectsPx.dropFirst() {
                let seamX = max(0, (Double(rect.minX) * scaleX).rounded() - 1)
                let vp = MTLViewport(
                    originX: seamX,
                    originY: 0,
                    width: 2,
                    height: drawableH,
                    znear: 0,
                    zfar: 1
                )
                enc.setViewport(vp)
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
        cmd.addCompletedHandler { _ in
            _ = retainedTextures
        }
        cmd.commit()

        // If another pane delivered a newer frame while we were encoding this pass, schedule the next pass cleanly.
        lock.lock()
        let nextDelay: Double? = (!stopped && submittedSeq != renderedSeq)
            ? scheduleDelayLocked(now: CACurrentMediaTime())
            : nil
        lock.unlock()
        if let nextDelay {
            scheduleRender(after: nextDelay)
        }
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

    fragment half4 fs_divider(VertexOut in [[stage_in]]) {
        return half4(0.08h, 0.08h, 0.10h, 1.0h);
    }
    """
}

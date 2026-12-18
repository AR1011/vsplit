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
/// Pacing: A `CVDisplayLink` locked to the physical monitor's exact refresh clock (60/120/144/240 Hz) triggers
/// at most ONE composite per physical refresh whenever one or more virtual panes delivered a new frame. This
/// prevents 2-3 asynchronous ScreenCaptureKit streams from overflowing the 3-drawable pool and eliminates
/// beat-frequency judder while keeping idle GPU usage at 0%.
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
    private let tenBit: Bool
    private let metalPixelFormat: MTLPixelFormat

    private let renderQueue = DispatchQueue(label: "dev.vsplit.metal.render", qos: .userInteractive)
    private let lock = NSLock()

    private var latestBuffers: [CVPixelBuffer?]
    private var oldestPendingCaptureSec: Double = 0
    private var submittedSeq: UInt64 = 0
    private var renderedSeq: UInt64 = 0
    private var renderScheduled = false
    private var stopped = false
    private var showSeamDivider: Bool
    private var firstFrameNotified = false

    private var displayLink: CVDisplayLink?
    private var displayLinkActive = false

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
        self.refreshRate = refreshRate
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

        startDisplayLink()
        Log.info("metal: initialized \(Int(canvasSizePx.width))x\(Int(canvasSizePx.height))px panes=\(paneRectsPx.count) fmt=\(tenBit ? "bgr10a2" : "bgra8") vsync=\(displaySyncEnabled) displayLink=\(displayLinkActive)")
        startStatsTimer()
    }

    deinit {
        stop()
    }

    public func stop() {
        stopDisplayLink()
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
        let shouldTriggerNow = !displayLinkActive && !renderScheduled
        if shouldTriggerNow { renderScheduled = true }
        lock.unlock()

        if shouldTriggerNow {
            renderQueue.async { [weak self] in self?.renderFrame() }
        }
    }

    /// Supplies a freshly captured IOSurface pixel buffer for `paneIndex`.
    /// When `CVDisplayLink` is active, this simply records the latest buffer in O(1) without stalling capture;
    /// the next physical VSync tick composites all updated panes together in a single GPU pass.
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
        let shouldTriggerNow = !displayLinkActive && !renderScheduled
        if shouldTriggerNow { renderScheduled = true }
        var firstCallback: (() -> Void)?
        if !firstFrameNotified {
            firstFrameNotified = true
            firstCallback = onFirstFrame
        }
        lock.unlock()

        if let firstCallback {
            DispatchQueue.main.async { firstCallback() }
        }
        if shouldTriggerNow {
            renderQueue.async { [weak self] in self?.renderFrame() }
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

    // MARK: - CVDisplayLink Pacing

    private func startDisplayLink() {
        guard physicalDisplayID != 0 else { return }
        var link: CVDisplayLink?
        guard CVDisplayLinkCreateWithCGDisplay(physicalDisplayID, &link) == kCVReturnSuccess,
              let link else {
            return
        }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let err = CVDisplayLinkSetOutputCallback(link, { _, _, _, _, _, ctx -> CVReturn in
            guard let ctx else { return kCVReturnSuccess }
            let me = Unmanaged<MetalCompositor>.fromOpaque(ctx).takeUnretainedValue()
            me.displayLinkTick()
            return kCVReturnSuccess
        }, userInfo)
        guard err == kCVReturnSuccess, CVDisplayLinkStart(link) == kCVReturnSuccess else {
            return
        }
        self.displayLink = link
        self.displayLinkActive = true
    }

    private func stopDisplayLink() {
        displayLinkActive = false
        if let link = displayLink {
            CVDisplayLinkStop(link)
            displayLink = nil
        }
    }

    private func displayLinkTick() {
        lock.lock()
        if stopped || renderScheduled || submittedSeq == renderedSeq {
            lock.unlock()
            return
        }
        renderScheduled = true
        lock.unlock()
        renderQueue.async { [weak self] in self?.renderFrame() }
    }

    // MARK: - Render Pass

    private func renderFrame() {
        lock.lock()
        if stopped {
            renderScheduled = false
            lock.unlock()
            return
        }
        lock.unlock()

        // Acquire the next drawable BEFORE snapshotting latestBuffers so we always composite the freshest frames.
        guard let drawable = layer.nextDrawable() else {
            lock.lock()
            let hasPending = !stopped && submittedSeq != renderedSeq
            let retryNow = !displayLinkActive && hasPending
            droppedCount += 1
            renderScheduled = retryNow
            lock.unlock()
            // When DisplayLink is active, the very next physical VSync tick will automatically pick up pending frames.
            if retryNow {
                renderQueue.asyncAfter(deadline: .now() + 0.008) { [weak self] in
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
        if framesSinceFlush >= 60 {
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

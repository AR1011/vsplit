import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Pure coordinate projection helper mapping a global CG mouse coordinate inside a virtual display
/// onto its exact pixel rectangle on the physical Metal canvas.
public enum CursorCanvasProjector {
    public struct ProjectedCursor: Equatable, Sendable {
        public let visible: Bool
        /// Pixel rectangle on the Metal canvas (origin top-left).
        public let canvasRectPx: CGRect
        /// Index of the virtual display pane currently containing the pointer, or -1 if outside.
        public let paneIndex: Int

        public init(visible: Bool, canvasRectPx: CGRect, paneIndex: Int = -1) {
            self.visible = visible
            self.canvasRectPx = canvasRectPx
            self.paneIndex = paneIndex
        }
    }

    public static func project(
        cgPoint: CGPoint,
        virtualBounds: [CGRect],
        paneRectsPx: [CGRect],
        cursorSizePt: CGSize,
        hotSpotPt: CGPoint
    ) -> ProjectedCursor {
        guard virtualBounds.count == paneRectsPx.count,
              cursorSizePt.width > 0, cursorSizePt.height > 0 else {
            return ProjectedCursor(visible: false, canvasRectPx: .zero, paneIndex: -1)
        }

        // Prefer strict half-open contains first so shared interior seams match unambiguously.
        if let idx = virtualBounds.firstIndex(where: { $0.width > 0 && $0.height > 0 && $0.contains(cgPoint) }) {
            return makeProjection(paneIndex: idx, cgPoint: cgPoint, vb: virtualBounds[idx], pxRect: paneRectsPx[idx], cursorSizePt: cursorSizePt, hotSpotPt: hotSpotPt)
        }

        // Second pass with inclusive maxX/maxY so the cursor stays visible at the bottom pixel row (auto-hide Dock)
        // and far-right bezel where Cocoa `mouseLocation.y == 0` maps to `cgPoint.y == vb.maxY`.
        if let idx = virtualBounds.firstIndex(where: { vb in
            vb.width > 0 && vb.height > 0
                && cgPoint.x >= vb.minX && cgPoint.x <= vb.maxX
                && cgPoint.y >= vb.minY && cgPoint.y <= vb.maxY
        }) {
            return makeProjection(paneIndex: idx, cgPoint: cgPoint, vb: virtualBounds[idx], pxRect: paneRectsPx[idx], cursorSizePt: cursorSizePt, hotSpotPt: hotSpotPt)
        }

        return ProjectedCursor(visible: false, canvasRectPx: .zero, paneIndex: -1)
    }

    private static func makeProjection(
        paneIndex: Int,
        cgPoint: CGPoint,
        vb: CGRect,
        pxRect: CGRect,
        cursorSizePt: CGSize,
        hotSpotPt: CGPoint
    ) -> ProjectedCursor {
        let scaleX = pxRect.width / vb.width
        let scaleY = pxRect.height / vb.height
        let localX = (cgPoint.x - vb.minX) * scaleX
        let localY = (cgPoint.y - vb.minY) * scaleY
        let wPx = cursorSizePt.width * scaleX
        let hPx = cursorSizePt.height * scaleY
        let originX = pxRect.minX + localX - hotSpotPt.x * scaleX
        let originY = pxRect.minY + localY - hotSpotPt.y * scaleY
        return ProjectedCursor(
            visible: true,
            canvasRectPx: CGRect(x: originX, y: originY, width: wPx, height: hPx),
            paneIndex: paneIndex
        )
    }
}

/// Cursor sprite bitmap snapshot uploaded to Metal only when the system cursor shape changes.
public struct CursorShapeSnapshot {
    public let cgImage: CGImage
    public let sizePt: CGSize
    public let hotSpotPt: CGPoint
}

/// Lightweight dlsym lookup for CoreGraphics' `CGSCurrentCursorSeed()` (zero-allocation kernel cursor seed)
/// and `CGCursorIsVisible()` (cursor visibility state while typing / watching fullscreen video).
private enum CursorSeedBridge {
    typealias SeedFn = @convention(c) () -> Int32
    typealias VisibleFn = @convention(c) () -> Int32

    static let currentSeed: SeedFn? = {
        guard let sym = dlsym(dlopen(nil, RTLD_LAZY), "CGSCurrentCursorSeed") else { return nil }
        return unsafeBitCast(sym, to: SeedFn.self)
    }()

    static let cursorIsVisible: VisibleFn? = {
        guard let sym = dlsym(dlopen(nil, RTLD_LAZY), "CGCursorIsVisible") else { return nil }
        return unsafeBitCast(sym, to: VisibleFn.self)
    }()

    static var isVisible: Bool {
        guard let fn = cursorIsVisible else { return true }
        return fn() != 0
    }
}

/// Tracks the system cursor shape (`NSCursor.currentSystem`), system cursor visibility (`CGCursorIsVisible()`),
/// and live pointer position so `MetalCompositor` can blend the pointer directly in its GPU pass with near-zero
/// latency and zero ScreenCaptureKit wakeups.
public final class CursorOverlayTracker {
    public var onShapeChange: ((CursorShapeSnapshot) -> Void)?
    public var onPositionChange: ((CursorCanvasProjector.ProjectedCursor) -> Void)?
    /// Fired when the pointer moves onto a different virtual display pane index (for adaptive unfocused-pane pacing).
    public var onActivePaneChange: ((Int) -> Void)?
    /// Optional unified pointer-guard hook invoked once per sampled Cocoa pointer location BEFORE projection.
    /// Return a warped CoreGraphics point if the guard redirected the pointer off the parked physical display.
    public var onPointerSample: ((NSPoint) -> CGPoint?)?

    private var virtualIDs: [CGDirectDisplayID] = []
    private var paneRectsPx: [CGRect] = []
    private var cachedVirtualBounds: [CGRect] = []
    private var cachedPrimaryHeight: CGFloat = 0

    private var currentSizePt: CGSize = CGSize(width: 20, height: 20)
    private var currentHotSpotPt: CGPoint = .zero
    private var lastCursorSeed: Int32?
    private var lastShapeHash: Int?
    private var lastSystemVisible: Bool = true
    private var lastMouseCocoa: NSPoint = NSPoint(x: -1e9, y: -1e9)
    private var lastMovementSec: Double = 0
    private var lastLiveEventSec: Double = 0
    private var lastSeedCheckSec: Double = 0
    private enum PollMode {
        case stopped
        case active
        case idleVisible
    }
    private var pollMode: PollMode = .stopped
    private var pollTickCount: UInt64 = 0
    private var lastProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
    private var lastActivePaneIndex: Int = -1

    private var shapeTimer: Timer?
    private var globalMonitor: Any?
    private var localMonitor: Any?

    public init() {}

    deinit {
        if Thread.isMainThread {
            stop()
        } else {
            let t = shapeTimer
            let gm = globalMonitor
            let lm = localMonitor
            DispatchQueue.main.async {
                t?.invalidate()
                if let gm { NSEvent.removeMonitor(gm) }
                if let lm { NSEvent.removeMonitor(lm) }
            }
        }
    }

    public func start(virtualIDs: [CGDirectDisplayID], paneRectsPx: [CGRect]) {
        stop()
        self.virtualIDs = virtualIDs
        self.paneRectsPx = paneRectsPx
        self.lastCursorSeed = nil
        self.lastShapeHash = nil
        self.lastSystemVisible = true
        self.lastMouseCocoa = NSPoint(x: -1e9, y: -1e9)
        self.lastMovementSec = CACurrentMediaTime()
        self.lastLiveEventSec = 0
        self.lastSeedCheckSec = 0
        self.pollMode = .stopped
        self.pollTickCount = 0
        refreshBounds()
        pollCursorShape(force: true)
        emitCurrentPosition(force: true)

        installPollTimer(mode: .active)

        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.handleLiveMouseEvent()
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleLiveMouseEvent()
            return event
        }
    }

    private func installPollTimer(mode: PollMode) {
        guard pollMode != mode || (mode != .stopped && shapeTimer == nil) else { return }
        shapeTimer?.invalidate()
        shapeTimer = nil
        pollMode = mode

        switch mode {
        case .stopped:
            // 0 Hz wakeups when cursor is hidden or outside virtual displays.
            return
        case .idleVisible:
            // Lightweight 2 Hz check while cursor rests visible over a virtual display so hiding the cursor
            // during typing / fullscreen video, stationary hover-shape updates, and programmatic/Universal Control
            // pointer warps are never missed, dropping to 0 Hz as soon as the cursor hides or leaves the split.
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                let loc = NSEvent.mouseLocation
                if abs(loc.x - self.lastMouseCocoa.x) > 0.1 || abs(loc.y - self.lastMouseCocoa.y) > 0.1 {
                    self.lastMovementSec = CACurrentMediaTime()
                    self.installPollTimer(mode: .active)
                    self.emitCurrentPosition(force: false, explicitCocoa: loc)
                    return
                }
                self.pollCursorShape(force: false)
                if !self.lastSystemVisible || !self.lastProjected.visible {
                    self.installPollTimer(mode: .stopped)
                }
            }
            RunLoop.main.add(t, forMode: .common)
            shapeTimer = t
        case .active:
            // 60 Hz fallback during active pointer movement (catches Mission Control / menu tracking where
            // NSEvent monitors pause), skipping redundant position polls while live NSEvents are actively flowing.
            let interval: TimeInterval = 1.0 / 60.0
            let shapeStride: UInt64 = (CursorSeedBridge.currentSeed != nil) ? 2 : 6
            let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.pollTickCount &+= 1
                let now = CACurrentMediaTime()
                if (now - self.lastLiveEventSec) >= 0.045 {
                    let loc = NSEvent.mouseLocation
                    let moved = abs(loc.x - self.lastMouseCocoa.x) > 0.1 || abs(loc.y - self.lastMouseCocoa.y) > 0.1
                    if moved {
                        self.lastMovementSec = now
                        self.emitCurrentPosition(force: false, explicitCocoa: loc)
                    } else if (now - self.lastMovementSec) > 0.6 {
                        self.installPollTimer(mode: (self.lastSystemVisible && self.lastProjected.visible) ? .idleVisible : .stopped)
                        return
                    }
                }
                if self.pollTickCount % shapeStride == 0 {
                    self.pollCursorShape(force: false)
                }
            }
            RunLoop.main.add(t, forMode: .common)
            shapeTimer = t
        }
    }

    private func handleLiveMouseEvent() {
        let now = CACurrentMediaTime()
        lastMovementSec = now
        lastLiveEventSec = now
        if pollMode != .active {
            installPollTimer(mode: .active)
        }
        // Moving the mouse unhides the system cursor after typing — immediately re-sync visibility if hidden.
        if !lastSystemVisible {
            pollCursorShape(force: false)
        } else if CursorSeedBridge.currentSeed != nil && (now - lastSeedCheckSec) >= (1.0 / 60.0) {
            // Instant cursor shape transitions (arrow -> I-beam -> hand -> resize) with a single shared-memory read.
            lastSeedCheckSec = now
            if let seedFn = CursorSeedBridge.currentSeed, seedFn() != lastCursorSeed {
                pollCursorShape(force: false)
            }
        }
        emitCurrentPosition(force: false)
    }

    public func stop() {
        shapeTimer?.invalidate()
        shapeTimer = nil
        pollMode = .stopped
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        if lastProjected.visible {
            onPositionChange?(CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero))
        }
        virtualIDs = []
        paneRectsPx = []
        cachedVirtualBounds = []
        lastCursorSeed = nil
        lastShapeHash = nil
        lastProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
        lastActivePaneIndex = -1
    }

    /// Re-engages active 60 Hz fallback polling (e.g., on Mission Control entry where NSEvent monitors may pause).
    public func wakePolling() {
        guard !virtualIDs.isEmpty else { return }
        lastMovementSec = CACurrentMediaTime()
        if pollMode != .active || shapeTimer == nil {
            installPollTimer(mode: .active)
        }
    }

    public func refreshBounds() {
        cachedVirtualBounds = virtualIDs.map { CGDisplayBounds($0) }
        cachedPrimaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        emitCurrentPosition(force: true)
    }

    /// Re-projects immediately after a programmatic `CGWarpMouseCursorPosition` (which does not emit NSEvent.mouseMoved).
    public func refreshPosition(explicitCGPoint: CGPoint? = nil) {
        if let pt = explicitCGPoint {
            emitProjected(cgPoint: pt, force: true)
        } else {
            emitCurrentPosition(force: true)
        }
    }

    private func pollCursorShape(force: Bool) {
        // Respect macOS cursor hiding (typing in text fields, fullscreen video playback, games).
        let sysVisible = CursorSeedBridge.isVisible
        if sysVisible != lastSystemVisible {
            lastSystemVisible = sysVisible
            emitCurrentPosition(force: true)
        }
        guard sysVisible else { return }

        // Fast zero-allocation path: skip NSCursor.currentSystem completely when the kernel cursor seed is unchanged.
        if let seedFn = CursorSeedBridge.currentSeed {
            let seed = seedFn()
            if !force && seed == lastCursorSeed { return }
            lastCursorSeed = seed
        }

        let cursor = NSCursor.currentSystem ?? NSCursor.arrow
        let img = cursor.image
        let hot = cursor.hotSpot
        let sizePt = img.size
        guard sizePt.width > 0, sizePt.height > 0 else { return }

        // Pick the highest-resolution bitmap rep for crisp Retina cursor rendering; fall back to 2x CTM rasterization
        // for PDF/vector cursor representations so they never look blurry.
        let reps = img.representations.compactMap { $0 as? NSBitmapImageRep }
        let bestRep = reps.max(by: { $0.pixelsWide < $1.pixelsWide })

        if CursorSeedBridge.currentSeed == nil {
            var hasher = Hasher()
            if let rep = bestRep, let data = rep.bitmapData {
                let len = min(rep.bytesPerRow * rep.pixelsHigh, 65536)
                hasher.combine(bytes: UnsafeRawBufferPointer(start: data, count: len))
            } else if let tiff = img.tiffRepresentation {
                hasher.combine(tiff)
            }
            hasher.combine(Int((hot.x * 10).rounded()))
            hasher.combine(Int((hot.y * 10).rounded()))
            hasher.combine(Int((sizePt.width * 10).rounded()))
            hasher.combine(Int((sizePt.height * 10).rounded()))
            let h = hasher.finalize()
            if !force && h == lastShapeHash { return }
            lastShapeHash = h
        }

        let cgImage: CGImage?
        if let bestRep, let cg = bestRep.cgImage {
            cgImage = cg
        } else {
            var rect = NSRect(origin: .zero, size: sizePt)
            let hints: [NSImageRep.HintKey: Any] = [.ctm: AffineTransform(scale: 2.0)]
            cgImage = img.cgImage(forProposedRect: &rect, context: nil, hints: hints)
        }
        guard let cgImage else { return }

        currentSizePt = sizePt
        currentHotSpotPt = hot
        onShapeChange?(CursorShapeSnapshot(cgImage: cgImage, sizePt: sizePt, hotSpotPt: hot))
        emitCurrentPosition(force: true)
    }

    private func emitCurrentPosition(force: Bool, explicitCocoa: NSPoint? = nil) {
        guard !cachedVirtualBounds.isEmpty else { return }
        let cocoa = explicitCocoa ?? NSEvent.mouseLocation
        lastMouseCocoa = cocoa
        if let warped = onPointerSample?(cocoa) {
            emitProjected(cgPoint: warped, force: true)
            return
        }
        let h = cachedPrimaryHeight > 0 ? cachedPrimaryHeight : CGDisplayBounds(CGMainDisplayID()).height
        let cgPoint = CGPoint(x: cocoa.x, y: h - cocoa.y)
        emitProjected(cgPoint: cgPoint, force: force)
    }

    private func emitProjected(cgPoint: CGPoint, force: Bool) {
        guard !cachedVirtualBounds.isEmpty else { return }
        let projected: CursorCanvasProjector.ProjectedCursor
        if !lastSystemVisible {
            projected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
        } else {
            projected = CursorCanvasProjector.project(
                cgPoint: cgPoint,
                virtualBounds: cachedVirtualBounds,
                paneRectsPx: paneRectsPx,
                cursorSizePt: currentSizePt,
                hotSpotPt: currentHotSpotPt
            )
        }
        if projected.paneIndex >= 0 && projected.paneIndex != lastActivePaneIndex {
            lastActivePaneIndex = projected.paneIndex
            onActivePaneChange?(projected.paneIndex)
        }
        if force || projected != lastProjected {
            lastProjected = projected
            onPositionChange?(projected)
        }
    }
}

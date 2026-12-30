import AppKit
import CoreGraphics
import Darwin
import Foundation
import os.lock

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

    private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)

    static let currentSeed: SeedFn? = {
        guard let sym = dlsym(rtldDefault, "CGSCurrentCursorSeed") else { return nil }
        return unsafeBitCast(sym, to: SeedFn.self)
    }()

    static let cursorIsVisible: VisibleFn? = {
        guard let sym = dlsym(rtldDefault, "CGCursorIsVisible") else { return nil }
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
    /// Fired when a left-mouse drag begins or ends (promotes all panes to native refresh rate during cross-seam drags).
    public var onDragStateChange: ((Bool) -> Void)?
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
    private var lastEmittedCGImage: CGImage?
    private struct ShapeCacheKey: Hashable {
        let bitmapHash: Int
        let pixelsWide: Int
        let pixelsHigh: Int
        let sizeW10: Int
        let sizeH10: Int
        let hotX10: Int
        let hotY10: Int
    }
    private var shapeCache: [ShapeCacheKey: CursorShapeSnapshot] = [:]
    private var shapeCacheOrder: [ShapeCacheKey] = []
    private static let maxCachedShapes = 32

    private struct JITProjectionState: Sendable {
        var active: Bool = false
        var systemVisible: Bool = true
        var virtualBounds: [CGRect] = []
        var paneRectsPx: [CGRect] = []
        var cursorSizePt: CGSize = .zero
        var hotSpotPt: CGPoint = .zero
    }
    private let jitLock = OSAllocatedUnfairLock(initialState: JITProjectionState())

    private var lastSystemVisible: Bool = true
    private var lastMouseCocoa: NSPoint = NSPoint(x: -1e9, y: -1e9)
    private var lastMovementSec: Double = 0
    private var lastLiveEventSec: Double = 0
    private var lastSeedCheckSec: Double = 0
    private enum PollMode {
        case stopped
        case active
        case idleVisible
        case idleDormant
    }
    private var pollMode: PollMode = .stopped
    private var pollTickCount: UInt64 = 0
    private var lastProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
    private var lastActivePaneIndex: Int = -1
    private var isDragging = false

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
        cachedVirtualBounds = virtualIDs.map { CGDisplayBounds($0) }
        cachedPrimaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        syncJITProjectionState(active: true)
        pollCursorShape(force: true, emitPosition: false)
        emitCurrentPosition(force: true)

        installPollTimer(mode: .active)

        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleLiveMouseEvent(type: event.type)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleLiveMouseEvent(type: event.type)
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
            // Strictly reserved for stop() / inactive session teardown.
            return
        case .idleDormant:
            // Ultra-lightweight 1 Hz coalesced watchdog while cursor is hidden or outside the split so
            // Universal Control entry, programmatic warps, and keyboard unhide from fullscreen video never
            // leave the cursor or CursorGuard asleep indefinitely.
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                let loc = NSEvent.mouseLocation
                if abs(loc.x - self.lastMouseCocoa.x) > 0.1 || abs(loc.y - self.lastMouseCocoa.y) > 0.1 {
                    self.lastMovementSec = CACurrentMediaTime()
                    self.pollCursorShape(force: false, emitPosition: false)
                    self.installPollTimer(mode: .active)
                    self.emitCurrentPosition(force: false, explicitCocoa: loc)
                    return
                }
                self.pollCursorShape(force: false, emitPosition: true)
                if self.lastSystemVisible && self.lastProjected.visible {
                    self.installPollTimer(mode: .idleVisible)
                }
            }
            t.tolerance = 0.25
            RunLoop.main.add(t, forMode: .common)
            shapeTimer = t
        case .idleVisible:
            // Lightweight 2 Hz check while cursor rests visible over a virtual display so hiding the cursor
            // during typing / fullscreen video, stationary hover-shape updates, and programmatic/Universal Control
            // pointer warps are never missed, stepping down to 1 Hz dormant once hidden or outside the split.
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                if self.isDragging && (NSEvent.pressedMouseButtons & 1) == 0 {
                    self.isDragging = false
                    self.onDragStateChange?(false)
                }
                let loc = NSEvent.mouseLocation
                if abs(loc.x - self.lastMouseCocoa.x) > 0.1 || abs(loc.y - self.lastMouseCocoa.y) > 0.1 {
                    self.lastMovementSec = CACurrentMediaTime()
                    self.installPollTimer(mode: .active)
                    self.emitCurrentPosition(force: false, explicitCocoa: loc)
                    return
                }
                self.pollCursorShape(force: false, emitPosition: true)
                if !self.lastSystemVisible || !self.lastProjected.visible {
                    self.installPollTimer(mode: .idleDormant)
                }
            }
            t.tolerance = 0.1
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
                    if self.isDragging && (NSEvent.pressedMouseButtons & 1) == 0 {
                        self.isDragging = false
                        self.onDragStateChange?(false)
                    }
                    let loc = NSEvent.mouseLocation
                    let moved = abs(loc.x - self.lastMouseCocoa.x) > 0.1 || abs(loc.y - self.lastMouseCocoa.y) > 0.1
                    if moved {
                        self.lastMovementSec = now
                        self.emitCurrentPosition(force: false, explicitCocoa: loc)
                    } else if (now - self.lastMovementSec) > 0.6 {
                        if self.isDragging && (NSEvent.pressedMouseButtons & 1) == 0 {
                            self.isDragging = false
                            self.onDragStateChange?(false)
                        }
                        self.installPollTimer(mode: (self.lastSystemVisible && self.lastProjected.visible) ? .idleVisible : .idleDormant)
                        return
                    }
                }
                if self.pollTickCount % shapeStride == 0 {
                    self.pollCursorShape(force: false, emitPosition: true)
                }
            }
            RunLoop.main.add(t, forMode: .common)
            shapeTimer = t
        }
    }

    private func handleLiveMouseEvent(type: NSEvent.EventType) {
        let now = CACurrentMediaTime()
        lastMovementSec = now
        lastLiveEventSec = now
        if pollMode != .active {
            installPollTimer(mode: .active)
        }
        // Check visibility / shape at up to 60 Hz (0 ms on first move after typing since lastSeedCheckSec is stale,
        // while capping pointer-lock game polling at 60 Hz).
        if (now - lastSeedCheckSec) >= (1.0 / 60.0) {
            lastSeedCheckSec = now
            if !lastSystemVisible {
                pollCursorShape(force: false, emitPosition: false)
            } else if let seedFn = CursorSeedBridge.currentSeed, seedFn() != lastCursorSeed {
                pollCursorShape(force: false, emitPosition: false)
            }
        }
        emitCurrentPosition(force: false)
        if type == .leftMouseDragged {
            // Only promote adaptive panes for drags involving the virtual split (ignore drags on unrelated screens).
            if !isDragging && lastProjected.visible {
                isDragging = true
                onDragStateChange?(true)
            }
        } else if type == .leftMouseUp || type == .mouseMoved {
            if isDragging {
                isDragging = false
                onDragStateChange?(false)
            }
        }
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
        lastEmittedCGImage = nil
        shapeCache.removeAll()
        shapeCacheOrder.removeAll()
        jitLock.withLock {
            $0 = JITProjectionState()
        }
        lastProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
        lastActivePaneIndex = -1
        // Reset drag flag silently on teardown without firing synthetic drag-end callbacks into a stopping session.
        isDragging = false
    }

    private func syncJITProjectionState(active: Bool) {
        let vBounds = cachedVirtualBounds
        let pRects = paneRectsPx
        let sPt = currentSizePt
        let hPt = currentHotSpotPt
        let vis = lastSystemVisible
        jitLock.withLock { state in
            state.active = active && !vBounds.isEmpty && vBounds.count == pRects.count
            state.systemVisible = vis
            state.virtualBounds = vBounds
            state.paneRectsPx = pRects
            state.cursorSizePt = sPt
            state.hotSpotPt = hPt
        }
    }

    /// Returns a Swift-6-safe, zero-permission `@Sendable` sampler that reads the live CoreGraphics HID cursor
    /// coordinate (~13 us) directly at vblank latch time, bypassing AppKit's NSEventThread -> RunLoop.main queue
    /// without capturing `self`. Returns `nil` when inactive or when the pointer lies outside all virtual displays.
    public func makeJustInTimeSampler() -> @Sendable () -> CursorCanvasProjector.ProjectedCursor? {
        let stateLock = jitLock
        return {
            let state = stateLock.withLock { $0 }
            guard state.active else { return nil }
            guard state.systemVisible else {
                return CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero, paneIndex: -1)
            }
            guard let ev = CGEvent(source: nil) else { return nil }
            let projected = CursorCanvasProjector.project(
                cgPoint: ev.location,
                virtualBounds: state.virtualBounds,
                paneRectsPx: state.paneRectsPx,
                cursorSizePt: state.cursorSizePt,
                hotSpotPt: state.hotSpotPt
            )
            return projected.visible ? projected : nil
        }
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
        guard !virtualIDs.isEmpty else { return }
        cachedVirtualBounds = virtualIDs.map { CGDisplayBounds($0) }
        cachedPrimaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        syncJITProjectionState(active: true)
        pollCursorShape(force: false, emitPosition: false)
        emitCurrentPosition(force: true)
        if pollMode != .active {
            installPollTimer(mode: (lastSystemVisible && lastProjected.visible) ? .idleVisible : .idleDormant)
        }
    }

    /// Re-projects immediately after a programmatic `CGWarpMouseCursorPosition` (which does not emit NSEvent.mouseMoved).
    public func refreshPosition(explicitCGPoint: CGPoint? = nil) {
        guard !virtualIDs.isEmpty else { return }
        pollCursorShape(force: false, emitPosition: false)
        if let pt = explicitCGPoint {
            let h = cachedPrimaryHeight > 0 ? cachedPrimaryHeight : CGDisplayBounds(CGMainDisplayID()).height
            lastMouseCocoa = NSPoint(x: pt.x, y: h - pt.y)
            emitProjected(cgPoint: pt, force: true)
        } else {
            emitCurrentPosition(force: true)
        }
        if pollMode != .active {
            installPollTimer(mode: (lastSystemVisible && lastProjected.visible) ? .idleVisible : .idleDormant)
        }
    }

    private func pollCursorShape(force: Bool, emitPosition: Bool = true) {
        // Respect macOS cursor hiding (typing in text fields, fullscreen video playback, games).
        let sysVisible = CursorSeedBridge.isVisible
        let visibilityChanged = (sysVisible != lastSystemVisible)
        lastSystemVisible = sysVisible
        if visibilityChanged {
            syncJITProjectionState(active: !virtualIDs.isEmpty)
        }
        guard sysVisible else {
            if visibilityChanged && emitPosition {
                emitCurrentPosition(force: true)
            }
            return
        }

        // Fast zero-allocation path: skip NSCursor.currentSystem completely when the kernel cursor seed is unchanged.
        var pendingSeed: Int32?
        if let seedFn = CursorSeedBridge.currentSeed {
            let seed = seedFn()
            if !force && seed == lastCursorSeed {
                if visibilityChanged && emitPosition {
                    emitCurrentPosition(force: true)
                }
                return
            }
            pendingSeed = seed
        }

        let cursor = NSCursor.currentSystem ?? NSCursor.arrow
        let img = cursor.image
        let hot = cursor.hotSpot
        let sizePt = img.size
        guard sizePt.width > 0, sizePt.height > 0 else {
            if visibilityChanged && emitPosition {
                emitCurrentPosition(force: true)
            }
            return
        }

        // Pick the highest-resolution bitmap rep for crisp Retina cursor rendering; fall back to 2x CTM rasterization
        // for PDF/vector cursor representations so they never look blurry.
        let reps = img.representations.compactMap { $0 as? NSBitmapImageRep }
        let bestRep = reps.max(by: { $0.pixelsWide < $1.pixelsWide })

        // Compute content key so we reuse identical retained CGImage objects across cursor transitions
        // (arrow <-> I-beam <-> hand). CoreAnimation caches uploaded textures by CGImage identity, avoiding
        // 2-3 ms Mach IPC bitmap re-uploads on every hover change.
        var hasher = Hasher()
        if let rep = bestRep, let data = rep.bitmapData {
            let len = min(rep.bytesPerRow * rep.pixelsHigh, 65536)
            hasher.combine(bytes: UnsafeRawBufferPointer(start: data, count: len))
        } else if let tiff = img.tiffRepresentation {
            hasher.combine(tiff)
        }
        let bitmapHash = hasher.finalize()
        let cacheKey = ShapeCacheKey(
            bitmapHash: bitmapHash,
            pixelsWide: bestRep?.pixelsWide ?? 0,
            pixelsHigh: bestRep?.pixelsHigh ?? 0,
            sizeW10: Int((sizePt.width * 10).rounded()),
            sizeH10: Int((sizePt.height * 10).rounded()),
            hotX10: Int((hot.x * 10).rounded()),
            hotY10: Int((hot.y * 10).rounded())
        )

        let snapshot: CursorShapeSnapshot
        if let cached = shapeCache[cacheKey] {
            snapshot = cached
        } else {
            let cgImage: CGImage?
            if let bestRep, let cg = bestRep.cgImage {
                cgImage = cg
            } else {
                var rect = NSRect(origin: .zero, size: sizePt)
                let hints: [NSImageRep.HintKey: Any] = [.ctm: AffineTransform(scale: 2.0)]
                cgImage = img.cgImage(forProposedRect: &rect, context: nil, hints: hints)
            }
            guard let cgImage else {
                if visibilityChanged && emitPosition {
                    emitCurrentPosition(force: true)
                }
                return
            }
            let fresh = CursorShapeSnapshot(cgImage: cgImage, sizePt: sizePt, hotSpotPt: hot)
            if shapeCache.count >= Self.maxCachedShapes, let oldest = shapeCacheOrder.first {
                shapeCacheOrder.removeFirst()
                shapeCache.removeValue(forKey: oldest)
            }
            shapeCache[cacheKey] = fresh
            shapeCacheOrder.append(cacheKey)
            snapshot = fresh
        }

        // Commit seed/hash strictly AFTER successful bitmap lookup/extraction so transient failures retry cleanly.
        if let pendingSeed { lastCursorSeed = pendingSeed }
        lastShapeHash = cacheKey.hashValue
        let geometryChanged = currentSizePt != snapshot.sizePt || currentHotSpotPt != snapshot.hotSpotPt
        currentSizePt = snapshot.sizePt
        currentHotSpotPt = snapshot.hotSpotPt
        syncJITProjectionState(active: !virtualIDs.isEmpty)

        // Skip redundant CoreAnimation texture assignment if macOS bumped the cursor seed without changing pixels.
        let imageChanged = force || (lastEmittedCGImage !== snapshot.cgImage)
        if imageChanged {
            lastEmittedCGImage = snapshot.cgImage
            onShapeChange?(snapshot)
        }
        if emitPosition && (imageChanged || geometryChanged || visibilityChanged) {
            emitCurrentPosition(force: true)
        }
    }

    private func emitCurrentPosition(force: Bool, explicitCocoa: NSPoint? = nil) {
        guard !cachedVirtualBounds.isEmpty else { return }
        let cocoa = explicitCocoa ?? NSEvent.mouseLocation
        lastMouseCocoa = cocoa
        let h = cachedPrimaryHeight > 0 ? cachedPrimaryHeight : CGDisplayBounds(CGMainDisplayID()).height
        if let warped = onPointerSample?(cocoa) {
            lastMouseCocoa = NSPoint(x: warped.x, y: h - warped.y)
            emitProjected(cgPoint: warped, force: true)
            return
        }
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

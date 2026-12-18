import AppKit
import CoreGraphics
import Foundation

/// Pure coordinate projection helper mapping a global CG mouse coordinate inside a virtual display
/// onto its exact pixel rectangle on the physical Metal canvas.
public enum CursorCanvasProjector {
    public struct ProjectedCursor: Equatable, Sendable {
        public let visible: Bool
        /// Pixel rectangle on the Metal canvas (origin top-left).
        public let canvasRectPx: CGRect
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
            return ProjectedCursor(visible: false, canvasRectPx: .zero)
        }
        for (vb, pxRect) in zip(virtualBounds, paneRectsPx) {
            guard vb.width > 0, vb.height > 0, vb.contains(cgPoint) else { continue }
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
                canvasRectPx: CGRect(x: originX, y: originY, width: wPx, height: hPx)
            )
        }
        return ProjectedCursor(visible: false, canvasRectPx: .zero)
    }
}

/// Cursor sprite bitmap snapshot uploaded to Metal only when the system cursor shape changes.
public struct CursorShapeSnapshot {
    public let cgImage: CGImage
    public let sizePt: CGSize
    public let hotSpotPt: CGPoint
}

/// Tracks the system cursor shape (`NSCursor.currentSystem`) and live pointer position so `MetalCompositor`
/// can blend the pointer directly in its GPU pass with near-zero latency and zero ScreenCaptureKit wakeups.
public final class CursorOverlayTracker {
    public var onShapeChange: ((CursorShapeSnapshot) -> Void)?
    public var onPositionChange: ((CursorCanvasProjector.ProjectedCursor) -> Void)?

    private var virtualIDs: [CGDirectDisplayID] = []
    private var paneRectsPx: [CGRect] = []
    private var cachedVirtualBounds: [CGRect] = []
    private var cachedPrimaryHeight: CGFloat = 0

    private var currentSizePt: CGSize = CGSize(width: 20, height: 20)
    private var currentHotSpotPt: CGPoint = .zero
    private var lastShapeHash: Int?
    private var lastProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)

    private var shapeTimer: Timer?
    private var globalMonitor: Any?
    private var localMonitor: Any?

    public init() {}

    deinit { stop() }

    public func start(virtualIDs: [CGDirectDisplayID], paneRectsPx: [CGRect]) {
        stop()
        self.virtualIDs = virtualIDs
        self.paneRectsPx = paneRectsPx
        self.lastShapeHash = nil
        refreshBounds()
        pollCursorShape()
        emitCurrentPosition(force: true)

        shapeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.pollCursorShape()
        }

        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.emitCurrentPosition(force: false)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.emitCurrentPosition(force: false)
            return event
        }
    }

    public func stop() {
        shapeTimer?.invalidate()
        shapeTimer = nil
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        virtualIDs = []
        paneRectsPx = []
        cachedVirtualBounds = []
        lastShapeHash = nil
        lastProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
    }

    public func refreshBounds() {
        cachedVirtualBounds = virtualIDs.map { CGDisplayBounds($0) }
        cachedPrimaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        emitCurrentPosition(force: true)
    }

    private func pollCursorShape() {
        let cursor = NSCursor.currentSystem ?? NSCursor.arrow
        let img = cursor.image
        let hot = cursor.hotSpot
        let sizePt = img.size
        guard sizePt.width > 0, sizePt.height > 0 else { return }

        guard let tiff = img.tiffRepresentation else { return }
        var hasher = Hasher()
        hasher.combine(tiff)
        hasher.combine(Int((hot.x * 10).rounded()))
        hasher.combine(Int((hot.y * 10).rounded()))
        hasher.combine(Int((sizePt.width * 10).rounded()))
        hasher.combine(Int((sizePt.height * 10).rounded()))
        let h = hasher.finalize()
        guard h != lastShapeHash else { return }
        lastShapeHash = h

        // Pick the highest-resolution representation for crisp Retina cursor rendering.
        let reps = img.representations.compactMap { $0 as? NSBitmapImageRep }
        let cgImage: CGImage?
        if let best = reps.max(by: { $0.pixelsWide < $1.pixelsWide }) {
            cgImage = best.cgImage
        } else {
            var rect = NSRect(origin: .zero, size: sizePt)
            cgImage = img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
        guard let cgImage else { return }

        currentSizePt = sizePt
        currentHotSpotPt = hot
        onShapeChange?(CursorShapeSnapshot(cgImage: cgImage, sizePt: sizePt, hotSpotPt: hot))
        emitCurrentPosition(force: true)
    }

    private func emitCurrentPosition(force: Bool) {
        guard !cachedVirtualBounds.isEmpty else { return }
        let cocoa = NSEvent.mouseLocation
        let h = cachedPrimaryHeight > 0 ? cachedPrimaryHeight : CGDisplayBounds(CGMainDisplayID()).height
        let cgPoint = CGPoint(x: cocoa.x, y: h - cocoa.y)

        let projected = CursorCanvasProjector.project(
            cgPoint: cgPoint,
            virtualBounds: cachedVirtualBounds,
            paneRectsPx: paneRectsPx,
            cursorSizePt: currentSizePt,
            hotSpotPt: currentHotSpotPt
        )
        if force || projected != lastProjected {
            lastProjected = projected
            onPositionChange?(projected)
        }
    }
}

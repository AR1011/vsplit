import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Non-activating borderless canvas panel that covers the physical monitor edge-to-edge, displaying the
/// MetalCompositor layer above the Dock and Menu Bar without stealing focus or appearing in Mission Control.
public final class CanvasWindow: NSPanel, CanvasWindowControlling {
    public let physicalDisplayID: CGDirectDisplayID
    private let compositor: DisplayCompositor
    private let canvasView: CanvasHostView
    private var overlayView: NSView?

    public init(physicalDisplayID: CGDirectDisplayID, compositor: DisplayCompositor) {
        self.physicalDisplayID = physicalDisplayID
        self.compositor = compositor
        let initialFrame = Self.liveCocoaFrame(for: physicalDisplayID)
        self.canvasView = CanvasHostView(frame: NSRect(origin: .zero, size: initialFrame.size), compositor: compositor)

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        canHide = false
        // Match the physical monitor's native color space so WindowServer skips mismatched-window color matching.
        let cgCS = CGDisplayCopyColorSpace(physicalDisplayID)
        if let nsCS = NSColorSpace(cgColorSpace: cgCS) {
            colorSpace = nsCS
        }
        // Click-through & no window animations so Mission Control / Dock gestures and Space switches never
        // hit-test or animate the physical canvas overlay.
        ignoresMouseEvents = true
        animationBehavior = .none
        // Exclude from ScreenCaptureKit / screen sharing so sharing tools only see our virtual displays cleanly.
        sharingType = .none
        // Sit above Dock and Menu Bar, below macOS Screen Saver and Lock Screen.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        contentView = canvasView
        setFrame(initialFrame, display: true)
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    /// Prevent AppKit from clamping our borderless canvas window to a narrower screen (e.g. a 1/3-width virtual
    /// display) while NSScreen.screens is still updating after display reconfiguration.
    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    /// Installs or detaches the optional overlay view (e.g. live stats HUD).
    /// Detached completely when unused so WindowServer can promote the CAMetalLayer to Direct-to-Display scanout.
    public func setOverlayView(_ view: NSView?) {
        overlayView?.removeFromSuperview()
        overlayView = view
        if let view {
            view.frame = canvasView.bounds
            view.autoresizingMask = [.width, .height]
            canvasView.addSubview(view)
        }
    }

    /// Updates the independent CALayer cursor image (zero Metal redraw).
    public func updateCursorShape(_ snapshot: CursorShapeSnapshot) {
        canvasView.updateCursorShape(snapshot)
    }

    /// Updates the independent CALayer cursor position in canvas pixel coordinates (zero Metal redraw).
    public func updateCursorPosition(_ projected: CursorCanvasProjector.ProjectedCursor, canvasSizePx: CGSize) {
        canvasView.updateCursorPosition(projected, canvasSizePx: canvasSizePx)
    }

    /// Hides and detaches the independent CALayer cursor (e.g., when switching to Metal cursor or pausing).
    public func clearCursorLayer() {
        canvasView.clearCursorLayer()
    }

    /// Hides and detached-closes the canvas window.
    public func hideAndClose() {
        orderOut(nil)
        close()
    }

    public func attachDisplayLinkIfSupported(to compositor: any DisplayCompositor) {
        if let directComp = compositor as? DirectSurfaceCompositor {
            directComp.attachDisplayLink(to: self)
        }
    }

    /// Re-anchors the canvas window using live CoreGraphics display bounds (never stale NSScreen.screens).
    public func syncToPhysicalScreen() {
        let targetFrame = Self.liveCocoaFrame(for: physicalDisplayID)
        let mode = CGDisplayCopyDisplayMode(physicalDisplayID)
        let scale: CGFloat
        if let mode, mode.width > 0 {
            scale = max(1, CGFloat(mode.pixelWidth) / CGFloat(mode.width))
        } else {
            scale = backingScaleFactor
        }
        if frame != targetFrame && targetFrame.width > 0 && targetFrame.height > 0 {
            setFrame(targetFrame, display: true)
            Log.info("canvas: synced window frame to (\(Int(targetFrame.minX)),\(Int(targetFrame.minY))) \(Int(targetFrame.width))x\(Int(targetFrame.height))pt scale=\(scale) mode=\(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0)px")
        }
        // Keep window colorSpace synchronized if display ICC profile / HDR state changed at runtime.
        let liveCGCS = CGDisplayCopyColorSpace(physicalDisplayID)
        if let nsCS = NSColorSpace(cgColorSpace: liveCGCS), nsCS.cgColorSpace != colorSpace?.cgColorSpace {
            colorSpace = nsCS
        }
        canvasView.updateScale(scale)
        orderFrontRegardless()
    }

    /// Converts synchronous `CGDisplayBounds(displayID)` (top-left origin on primary display) into Cocoa
    /// screen coordinates (bottom-left origin on primary display).
    public static func liveCocoaFrame(for displayID: CGDirectDisplayID) -> NSRect {
        let cg = CGDisplayBounds(displayID)
        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        return NSRect(
            x: cg.minX,
            y: primaryH - cg.maxY,
            width: cg.width,
            height: cg.height
        )
    }
}

private final class CanvasHostView: NSView {
    private let compositor: DisplayCompositor
    private let backingLayer: CALayer
    private var cursorLayer: CALayer?
    private var liveScale: CGFloat?
    private var lastAppliedBounds: CGRect = .zero
    private var lastAppliedScale: CGFloat = 0
    private var lastCursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
    private var lastCanvasSizePx: CGSize = .zero

    init(frame: NSRect, compositor: DisplayCompositor) {
        self.compositor = compositor
        self.backingLayer = compositor.rootLayer
        super.init(frame: frame)
        // Use the compositor's rootLayer directly as this view's backing layer (not a sublayer) so WindowServer
        // can promote the full-bleed canvas to Direct-to-Display / hardware DCP plane scanout with zero extra copy.
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func makeBackingLayer() -> CALayer {
        backingLayer
    }

    private func ensureCursorLayer() -> CALayer {
        if let existing = cursorLayer { return existing }
        let cl = CALayer()
        cl.contentsGravity = .resize
        cl.isHidden = true
        cl.zPosition = 1000
        cl.actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "contents": NSNull(),
            "hidden": NSNull(),
            "contentsScale": NSNull(),
        ]
        cl.contentsScale = liveScale ?? window?.backingScaleFactor ?? 2.0
        backingLayer.addSublayer(cl)
        cursorLayer = cl
        return cl
    }

    func updateCursorShape(_ snapshot: CursorShapeSnapshot) {
        let cl = ensureCursorLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cl.contents = snapshot.cgImage
        CATransaction.commit()
    }

    func updateCursorPosition(_ projected: CursorCanvasProjector.ProjectedCursor, canvasSizePx: CGSize) {
        lastCursorProjected = projected
        lastCanvasSizePx = canvasSizePx
        guard projected.visible, canvasSizePx.width > 0, canvasSizePx.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            if let cl = cursorLayer, !cl.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cl.isHidden = true
                CATransaction.commit()
            }
            return
        }
        let cl = ensureCursorLayer()
        let scaleX = bounds.width / canvasSizePx.width
        let scaleY = bounds.height / canvasSizePx.height
        let r = projected.canvasRectPx
        let w = max(1, r.width * scaleX)
        let h = max(1, r.height * scaleY)
        let x = r.minX * scaleX
        // CALayer in non-flipped NSView uses bottom-left origin; canvasRectPx uses top-left origin.
        let y = bounds.height - r.maxY * scaleY
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cl.frame = CGRect(x: x, y: y, width: w, height: h)
        cl.isHidden = false
        CATransaction.commit()
    }

    func clearCursorLayer() {
        lastCursorProjected = CursorCanvasProjector.ProjectedCursor(visible: false, canvasRectPx: .zero)
        cursorLayer?.removeFromSuperlayer()
        cursorLayer = nil
    }

    func updateScale(_ scale: CGFloat) {
        let clamped = max(1, scale)
        liveScale = clamped
        guard bounds != lastAppliedBounds || abs(clamped - lastAppliedScale) > 0.001 else { return }
        lastAppliedBounds = bounds
        lastAppliedScale = clamped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backingLayer.contentsScale = clamped
        cursorLayer?.contentsScale = clamped
        CATransaction.commit()
        compositor.updateRootLayout(bounds: bounds, scale: clamped)
    }

    override func layout() {
        super.layout()
        let scale = liveScale ?? window?.backingScaleFactor ?? 1
        if bounds != lastAppliedBounds || abs(scale - lastAppliedScale) > 0.001 {
            lastAppliedBounds = bounds
            lastAppliedScale = scale
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backingLayer.contentsScale = scale
            cursorLayer?.contentsScale = scale
            CATransaction.commit()
            compositor.updateRootLayout(bounds: bounds, scale: scale)
        }
        if lastCursorProjected.visible {
            updateCursorPosition(lastCursorProjected, canvasSizePx: lastCanvasSizePx)
        }
    }
}

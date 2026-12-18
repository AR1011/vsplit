import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Non-activating borderless canvas panel that covers the physical monitor edge-to-edge, displaying the
/// MetalCompositor layer above the Dock and Menu Bar without stealing focus or appearing in Mission Control.
public final class CanvasWindow: NSPanel {
    public let physicalDisplayID: CGDirectDisplayID
    private let compositor: MetalCompositor
    private let canvasView: CanvasHostView
    private var overlayView: NSView?

    public var onStrayMouseEvent: (() -> Void)? {
        get { canvasView.onStrayMouseEvent }
        set { canvasView.onStrayMouseEvent = newValue }
    }

    public init(physicalDisplayID: CGDirectDisplayID, compositor: MetalCompositor) {
        self.physicalDisplayID = physicalDisplayID
        self.compositor = compositor
        let initialFrame = Self.liveCocoaFrame(for: physicalDisplayID)
        self.canvasView = CanvasHostView(frame: NSRect(origin: .zero, size: initialFrame.size), metalLayer: compositor.layer)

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
    private let metalLayer: CAMetalLayer
    private var trackingArea: NSTrackingArea?
    private var liveScale: CGFloat?
    var onStrayMouseEvent: (() -> Void)?

    init(frame: NSRect, metalLayer: CAMetalLayer) {
        self.metalLayer = metalLayer
        super.init(frame: frame)
        // Use the CAMetalLayer directly as this view's backing layer (not a sublayer) so WindowServer can
        // promote the full-bleed canvas to Direct-to-Display scanout with zero extra compositor copy.
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    func updateScale(_ scale: CGFloat) {
        let clamped = max(1, scale)
        liveScale = clamped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = clamped
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let scale = liveScale ?? window?.backingScaleFactor ?? 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = scale
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(t)
        trackingArea = t
    }

    override func mouseEntered(with event: NSEvent) { onStrayMouseEvent?() }
    override func mouseMoved(with event: NSEvent) { onStrayMouseEvent?() }
    override func mouseDown(with event: NSEvent) { onStrayMouseEvent?() }
    override func rightMouseDown(with event: NSEvent) { onStrayMouseEvent?() }
}

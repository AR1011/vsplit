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
        let scale: CGFloat
        if let mode = CGDisplayCopyDisplayMode(physicalDisplayID), mode.width > 0 {
            scale = max(1, CGFloat(mode.pixelWidth) / CGFloat(mode.width))
        } else {
            scale = backingScaleFactor
        }
        canvasView.updateScale(scale)
        if frame != targetFrame && targetFrame.width > 0 && targetFrame.height > 0 {
            setFrame(targetFrame, display: true)
        }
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
    var onStrayMouseEvent: (() -> Void)?

    init(frame: NSRect, metalLayer: CAMetalLayer) {
        self.metalLayer = metalLayer
        super.init(frame: frame)
        wantsLayer = true
        let root = CALayer()
        root.backgroundColor = NSColor.black.cgColor
        layer = root
        metalLayer.frame = bounds
        metalLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        root.addSublayer(metalLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func updateScale(_ scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = max(1, scale)
        metalLayer.frame = bounds
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        if let s = window?.backingScaleFactor {
            metalLayer.contentsScale = s
        }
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

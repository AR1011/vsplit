import AppKit
import CoreGraphics
import Foundation

/// Pure coordinate-mapping helper for keeping the pointer out of the parked physical canvas display.
public enum CursorMapper {
    /// Maps a point `p` inside `physicalBounds` back to a valid non-parked display.
    /// - If `lastValidPoint` was on ANY valid display (`virtualBounds` or `otherValidBounds`, such as a MacBook
    ///   built-in screen) right before crossing an edge into `physicalBounds`, clamps tightly back to that display's
    ///   edge so the bezel feels like a solid wall and never teleports across monitors.
    /// - Otherwise linearly projects `(u, v)` from `physicalBounds` across `virtualBounds`.
    public static func redirectPoint(
        cursorInPhysical p: CGPoint,
        physicalBounds: CGRect,
        virtualBounds: [CGRect],
        otherValidBounds: [CGRect] = [],
        lastValidPoint: CGPoint?
    ) -> CGPoint? {
        guard !virtualBounds.isEmpty, physicalBounds.width > 0, physicalBounds.height > 0 else { return nil }
        let virtualUnion = virtualBounds.reduce(CGRect.null) { $0.union($1) }
        guard !virtualUnion.isNull && virtualUnion.width > 0 && virtualUnion.height > 0 else { return nil }

        let allValid = virtualBounds + otherValidBounds

        // If the cursor just crossed from any valid display (virtual or built-in), hold it against that display's edge.
        if let prev = lastValidPoint, !physicalBounds.contains(prev) {
            if let hostRect = allValid.first(where: { $0.contains(prev) }) {
                let inset = hostRect.insetBy(dx: 2, dy: 2)
                if !inset.isNull && inset.width > 0 && inset.height > 0 {
                    return CGPoint(
                        x: min(max(prev.x, inset.minX), inset.maxX),
                        y: min(max(prev.y, inset.minY), inset.maxY)
                    )
                }
            }
        }

        // Otherwise map proportionally from physical canvas coordinates into the combined virtual displays.
        let u = min(max((p.x - physicalBounds.minX) / physicalBounds.width, 0.01), 0.99)
        let v = min(max((p.y - physicalBounds.minY) / physicalBounds.height, 0.01), 0.99)
        let mapped = CGPoint(
            x: virtualUnion.minX + u * virtualUnion.width,
            y: virtualUnion.minY + v * virtualUnion.height
        )

        if virtualBounds.contains(where: { $0.contains(mapped) }) {
            return mapped
        }
        let first = virtualBounds[0]
        return CGPoint(x: first.midX, y: first.midY)
    }
}

/// Prevents the mouse pointer from entering or getting stranded on the parked physical canvas display.
/// Works without Accessibility permissions by combining NSEvent global monitors with CGWarpMouseCursorPosition.
public final class CursorGuard {
    private var physicalID: CGDirectDisplayID = 0
    private var virtualIDs: [CGDirectDisplayID] = []
    private var cachedPhysicalBounds: CGRect = .zero
    private var cachedVirtualBounds: [CGRect] = []
    private var cachedOtherValidBounds: [CGRect] = []
    private var cachedPrimaryHeight: CGFloat = 0

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var pollTimer: Timer?
    private var lastCheckedCocoa: NSPoint = NSPoint(x: -1e9, y: -1e9)
    private var lastValidCGPoint: CGPoint?
    private var lastWarpNs: UInt64 = 0
    public var enabled: Bool = true
    /// Called immediately after `CGWarpMouseCursorPosition` so the zero-latency Metal cursor stays visible.
    public var onWarp: ((CGPoint) -> Void)?

    public init() {}

    deinit {
        if Thread.isMainThread {
            stop()
        } else {
            let gm = globalMonitor
            let lm = localMonitor
            let pt = pollTimer
            DispatchQueue.main.async {
                if let gm { NSEvent.removeMonitor(gm) }
                if let lm { NSEvent.removeMonitor(lm) }
                pt?.invalidate()
            }
        }
    }

    public func start(physicalID: CGDirectDisplayID, virtualIDs: [CGDirectDisplayID], externalDriver: Bool = false) {
        stop()
        self.physicalID = physicalID
        self.virtualIDs = virtualIDs
        self.lastValidCGPoint = nil
        self.lastCheckedCocoa = NSPoint(x: -1e9, y: -1e9)
        refreshBounds()

        // Immediately rescue cursor if it is currently on the physical monitor when split turns on.
        rescueIfOnPhysical(initialActivation: true)

        guard !externalDriver else { return }

        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.checkPointer()
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.checkPointer()
            return event
        }
        // Lightweight fallback poll catches pointer movement onto the parked display even when CanvasWindow is
        // click-through (`ignoresMouseEvents = true`) or Mission Control suppresses NSEvent monitors.
        let t = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let loc = NSEvent.mouseLocation
            if abs(loc.x - self.lastCheckedCocoa.x) > 0.5 || abs(loc.y - self.lastCheckedCocoa.y) > 0.5 {
                self.lastCheckedCocoa = loc
                self.checkPointer(cocoaLocation: loc)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    public func stop() {
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        pollTimer?.invalidate()
        pollTimer = nil
        physicalID = 0
        virtualIDs = []
        cachedPhysicalBounds = .zero
        cachedVirtualBounds = []
        cachedOtherValidBounds = []
        lastValidCGPoint = nil
        lastCheckedCocoa = NSPoint(x: -1e9, y: -1e9)
    }

    /// Refreshes cached display rectangles after a display reconfiguration or topology change.
    public func refreshBounds() {
        guard physicalID != 0, !virtualIDs.isEmpty else { return }
        cachedPhysicalBounds = CGDisplayBounds(physicalID)
        cachedVirtualBounds = virtualIDs.map { CGDisplayBounds($0) }
        cachedPrimaryHeight = CGDisplayBounds(CGMainDisplayID()).height

        var active = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetActiveDisplayList(UInt32(active.count), &active, &count)
        let excluded = Set(virtualIDs + [physicalID])
        cachedOtherValidBounds = active.prefix(Int(count))
            .filter { !excluded.contains($0) && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            .map { CGDisplayBounds($0) }
    }

    /// Called by the canvas window if it directly receives mouseEntered or mouseMoved.
    public func handleCanvasMouseEvent() {
        checkPointer()
    }

    /// Checks whether the pointer is on the parked physical display and warps it back if needed.
    public func rescueIfOnPhysical(initialActivation: Bool = false) {
        guard enabled, physicalID != 0, !virtualIDs.isEmpty else { return }
        if !initialActivation && isEmergencyBypassHeld { return }
        refreshBounds()
        let pos = currentCGMouseLocation()
        guard isInsidePhysical(pos) else {
            lastValidCGPoint = pos
            return
        }
        let target = CursorMapper.redirectPoint(
            cursorInPhysical: pos,
            physicalBounds: cachedPhysicalBounds,
            virtualBounds: cachedVirtualBounds,
            otherValidBounds: cachedOtherValidBounds,
            lastValidPoint: initialActivation ? nil : lastValidCGPoint
        )
        if let target {
            _ = warp(to: target, notify: true)
        }
    }

    private var isEmergencyBypassHeld: Bool {
        NSEvent.modifierFlags.intersection([.control, .option, .shift]) == [.control, .option, .shift]
    }

    /// Checks an already-sampled Cocoa pointer location against the parked physical display.
    /// Returns the warped CoreGraphics coordinate if a warp occurred (or the last valid clamped coordinate during
    /// the 5 ms post-warp cooldown so the overlay cursor never blinks invisible), or `nil` otherwise.
    @discardableResult
    public func checkPointer(cocoaLocation: NSPoint, notifyOnWarp: Bool = false) -> CGPoint? {
        guard enabled, physicalID != 0, !cachedVirtualBounds.isEmpty else { return nil }

        let h = cachedPrimaryHeight > 0 ? cachedPrimaryHeight : CGDisplayBounds(CGMainDisplayID()).height
        let pos = CGPoint(x: cocoaLocation.x, y: h - cocoaLocation.y)
        if isInsidePhysical(pos) {
            // Checked only when actually inside the parked display so normal mouse moves do 0 AppKit calls.
            if isEmergencyBypassHeld { return nil }
            let now = nowNs()
            if now &- lastWarpNs <= 5_000_000 {
                return lastValidCGPoint
            }
            if let target = CursorMapper.redirectPoint(
                cursorInPhysical: pos,
                physicalBounds: cachedPhysicalBounds,
                virtualBounds: cachedVirtualBounds,
                otherValidBounds: cachedOtherValidBounds,
                lastValidPoint: lastValidCGPoint
            ) {
                if warp(to: target, notify: notifyOnWarp) {
                    return target
                }
            }
        } else {
            lastValidCGPoint = pos
        }
        return nil
    }

    private func checkPointer() {
        checkPointer(cocoaLocation: NSEvent.mouseLocation, notifyOnWarp: true)
    }

    private func isInsidePhysical(_ p: CGPoint) -> Bool {
        let b = cachedPhysicalBounds
        guard b.width > 0, b.height > 0 else { return false }
        // Never treat a shared corner/edge pixel belonging to a valid virtual or built-in display as parked.
        if cachedVirtualBounds.contains(where: { $0.contains(p) }) { return false }
        if cachedOtherValidBounds.contains(where: { $0.contains(p) }) { return false }
        return p.x >= b.minX && p.x < b.maxX && p.y >= b.minY && p.y < b.maxY
    }

    @discardableResult
    private func warp(to point: CGPoint, notify: Bool) -> Bool {
        guard CGWarpMouseCursorPosition(point) == .success else { return false }
        lastWarpNs = nowNs()
        lastValidCGPoint = point
        // Re-associate immediately so macOS doesn't apply its default ~250ms post-warp local event suppression delay.
        CGAssociateMouseAndMouseCursorPosition(1)
        if notify {
            onWarp?(point)
        }
        return true
    }

    /// Converts NSEvent.mouseLocation (zero-allocation Cocoa bottom-left) into CoreGraphics top-left coordinates.
    private func currentCGMouseLocation() -> CGPoint {
        let cocoa = NSEvent.mouseLocation
        let h = cachedPrimaryHeight > 0 ? cachedPrimaryHeight : CGDisplayBounds(CGMainDisplayID()).height
        return CGPoint(x: cocoa.x, y: h - cocoa.y)
    }
}

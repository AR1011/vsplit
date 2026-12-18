import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Pure geometry helper for computing side-by-side virtual display origins and a non-overlapping,
/// zero-shared-edge parked origin for the physical canvas display.
public enum TopologyPlanner {
    public struct Arrangement: Equatable, Sendable {
        public let virtualOrigins: [CGPoint]
        public let parkedPhysicalOrigin: CGPoint
    }

    /// Returns true if two axis-aligned rects overlap OR share a positive-length edge segment.
    public static func overlapsOrSharesEdge(_ a: CGRect, _ b: CGRect) -> Bool {
        if a.intersects(b) { return true }
        let xOverlap = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let yOverlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        // Touching horizontally with positive vertical overlap, or vertically with positive horizontal overlap.
        if (abs(a.maxX - b.minX) < 0.5 || abs(b.maxX - a.minX) < 0.5) && yOverlap > 0.5 { return true }
        if (abs(a.maxY - b.minY) < 0.5 || abs(b.maxY - a.minY) < 0.5) && xOverlap > 0.5 { return true }
        return false
    }

    /// Places 1D or 2D `virtualLocalFrames` (each pane's `canvasRectPt` relative to `(0, 0)`) starting at
    /// `physicalFrame.origin` (or `(0, 0)` when no other display occupies the primary origin, such as clamshell mode),
    /// and parks the physical monitor touching only a corner (zero shared edge).
    public static func planArrangement(
        physicalFrame: CGRect,
        virtualLocalFrames: [CGRect],
        otherDisplayFrames: [CGRect]
    ) -> Arrangement {
        let hasOtherPrimary = otherDisplayFrames.contains { abs($0.minX) < 1.0 && abs($0.minY) < 1.0 }
        var startOrigin = hasOtherPrimary ? physicalFrame.origin : .zero

        // Avoid placing virtual displays on top of another active display (e.g. MacBook lid opened after
        // activating in clamshell mode where savedPhysicalOrigin was (0, 0) and built-in also claims (0, 0)).
        let proposedUnion = CGRect(origin: startOrigin, size: physicalFrame.size)
        if otherDisplayFrames.contains(where: { $0.intersects(proposedUnion) }),
           let primaryOther = otherDisplayFrames.first(where: { abs($0.minX) < 1.0 && abs($0.minY) < 1.0 }) {
            // Place the ultrawide's virtual displays centered cleanly directly above the built-in primary screen.
            startOrigin = CGPoint(
                x: (primaryOther.midX - physicalFrame.width / 2.0).rounded(),
                y: (primaryOther.minY - physicalFrame.height).rounded()
            )
        }

        var virtualOrigins: [CGPoint] = []
        var virtualFrames: [CGRect] = []
        for local in virtualLocalFrames {
            let origin = CGPoint(x: (startOrigin.x + local.minX).rounded(), y: (startOrigin.y + local.minY).rounded())
            virtualOrigins.append(origin)
            virtualFrames.append(CGRect(origin: origin, size: local.size))
        }

        let occupied = otherDisplayFrames + virtualFrames
        let virtualUnion = virtualFrames.reduce(CGRect.null) { $0.union($1) }
        let allUnion = occupied.reduce(CGRect.null) { $0.union($1) }
        let pSize = physicalFrame.size

        // Candidate corner-touching origins in order of preference (bottom-right avoids top hot corners / menu bar).
        let candidates: [CGPoint] = [
            CGPoint(x: virtualUnion.maxX, y: virtualUnion.maxY),
            CGPoint(x: virtualUnion.maxX, y: virtualUnion.minY - pSize.height),
            CGPoint(x: virtualUnion.minX - pSize.width, y: virtualUnion.maxY),
            CGPoint(x: virtualUnion.minX - pSize.width, y: virtualUnion.minY - pSize.height),
            CGPoint(x: allUnion.maxX, y: allUnion.maxY),
            CGPoint(x: allUnion.maxX, y: allUnion.minY - pSize.height),
            CGPoint(x: allUnion.minX - pSize.width, y: allUnion.maxY),
        ]

        // Prefer a candidate with neither overlap nor any shared edge against every occupied display.
        let parked = candidates.first { origin in
            let rect = CGRect(origin: origin, size: pSize)
            return occupied.allSatisfy { !overlapsOrSharesEdge($0, rect) }
        } ?? candidates.first { origin in
            let rect = CGRect(origin: origin, size: pSize)
            return occupied.allSatisfy { !$0.intersects(rect) }
        } ?? CGPoint(x: allUnion.maxX, y: allUnion.maxY)

        return Arrangement(
            virtualOrigins: virtualOrigins,
            parkedPhysicalOrigin: CGPoint(x: parked.x.rounded(), y: parked.y.rounded())
        )
    }

    /// Convenience overload for horizontal 1D column layouts.
    public static func planArrangement(
        physicalFrame: CGRect,
        virtualSizes: [CGSize],
        otherDisplayFrames: [CGRect]
    ) -> Arrangement {
        var x: CGFloat = 0
        let localFrames = virtualSizes.map { s -> CGRect in
            let r = CGRect(x: x, y: 0, width: s.width, height: s.height)
            x += s.width
            return r
        }
        return planArrangement(
            physicalFrame: physicalFrame,
            virtualLocalFrames: localFrames,
            otherDisplayFrames: otherDisplayFrames
        )
    }
}

/// Applies and restores macOS CoreGraphics display arrangements, handles temporary lock-screen promotion,
/// and optionally migrates windows onto virtual panes on a background queue.
public final class DisplayTopology {
    private var savedPhysicalOrigin: CGPoint?
    private var savedPhysicalUUID: String?
    private var savedPhysicalMode: CGDisplayMode?
    private var savedOtherOrigins: [CGDirectDisplayID: CGPoint] = [:]
    private var promotedForLock = false

    public init() {}

    /// Captures the physical display's current mode before virtual displays are created, so we can immediately
    /// restore it if macOS auto-mirrors or downgrades the physical display's mode when adding virtual displays.
    /// Pass `updateExisting: true` when the user intentionally changed monitor resolution in System Settings.
    public func capturePhysicalModeIfNeeded(for physical: PhysicalDisplay, updateExisting: Bool = false) {
        if savedPhysicalUUID != physical.uuid || savedPhysicalMode == nil || updateExisting {
            if CGDisplayMirrorsDisplay(physical.displayID) == kCGNullDirectDisplay,
               let live = CGDisplayCopyDisplayMode(physical.displayID),
               live.width == physical.pointWidth,
               live.height == physical.pointHeight,
               live.pixelWidth == physical.pixelWidth {
                savedPhysicalMode = live
            } else if savedPhysicalMode == nil {
                savedPhysicalMode = CGDisplayCopyDisplayMode(physical.displayID)
            }
        }
    }

    /// Arranges the virtual displays to replace `physical` in global display space, and parks `physical`
    /// at a corner-touching coordinate. Records the pre-split layout once per physical monitor UUID so layout
    /// switches (e.g. 50/50 -> 60/40) preserve the true original origins.
    @discardableResult
    public func applySplitArrangement(
        physical: PhysicalDisplay,
        virtuals: [VirtualDisplay]
    ) -> Bool {
        guard !virtuals.isEmpty else { return false }
        promotedForLock = false

        let virtualIDSet = Set(virtuals.map(\.displayID))
        var activeIDs = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetActiveDisplayList(UInt32(activeIDs.count), &activeIDs, &count)

        let isNewMonitor = (savedPhysicalUUID != physical.uuid)
        if isNewMonitor {
            savedPhysicalOrigin = physical.bounds.origin
            savedPhysicalUUID = physical.uuid
            savedPhysicalMode = savedPhysicalMode ?? CGDisplayCopyDisplayMode(physical.displayID)
            savedOtherOrigins.removeAll()
        }

        var otherFrames: [CGRect] = []
        var activeOtherIDs = Set<CGDirectDisplayID>()
        for id in activeIDs.prefix(Int(count)) {
            if id == physical.displayID || virtualIDSet.contains(id) { continue }
            if DisplayEnumerator.isVSplitVirtual(id) { continue }
            if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { continue }
            let b = CGDisplayBounds(id)
            activeOtherIDs.insert(id)
            if isNewMonitor || savedOtherOrigins[id] == nil {
                savedOtherOrigins[id] = b.origin
            }
            let anchorOrigin = savedOtherOrigins[id] ?? b.origin
            otherFrames.append(CGRect(origin: anchorOrigin, size: b.size))
        }

        // In clamshell mode (no other active displays), always anchor V0 (VSplit Left) at (0, 0) so WindowServer
        // never re-normalizes display origins and swaps VSplit Left / VSplit Right.
        let baseOrigin: CGPoint
        if otherFrames.isEmpty {
            baseOrigin = .zero
        } else {
            baseOrigin = savedPhysicalOrigin ?? physical.bounds.origin
        }
        let baseFrame = CGRect(origin: baseOrigin, size: CGSize(width: physical.pointWidth, height: physical.pointHeight))
        let arrangement = TopologyPlanner.planArrangement(
            physicalFrame: baseFrame,
            virtualLocalFrames: virtuals.map(\.spec.canvasRectPt),
            otherDisplayFrames: otherFrames
        )

        var cfg: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&cfg)
        guard beginErr == .success else {
            Log.error("topology: CGBeginDisplayConfiguration failed (\(beginErr.rawValue))")
            return false
        }

        // Explicitly un-mirror BOTH the physical display and all virtual displays (macOS can auto-mirror
        // a newly attached virtual display onto the physical monitor, shrinking it to 1/3 width).
        if CGDisplayMirrorsDisplay(physical.displayID) != kCGNullDirectDisplay {
            CGConfigureDisplayMirrorOfDisplay(cfg, physical.displayID, kCGNullDirectDisplay)
        }
        for vd in virtuals {
            if CGDisplayMirrorsDisplay(vd.displayID) != kCGNullDirectDisplay {
                CGConfigureDisplayMirrorOfDisplay(cfg, vd.displayID, kCGNullDirectDisplay)
            }
        }

        // If macOS downgraded the physical monitor's resolution (e.g. to match a 1/3-width virtual display),
        // restore its saved full ultrawide display mode in the same atomic transaction.
        if let savedMode = savedPhysicalMode,
           let curMode = CGDisplayCopyDisplayMode(physical.displayID),
           (curMode.width != savedMode.width || curMode.height != savedMode.height || curMode.pixelWidth != savedMode.pixelWidth) {
            Log.warn("topology: physical display \(physical.displayID) mode shifted to \(curMode.width)x\(curMode.height) (\(curMode.pixelWidth)px); restoring \(savedMode.width)x\(savedMode.height) (\(savedMode.pixelWidth)px)")
            CGConfigureDisplayWithDisplayMode(cfg, physical.displayID, savedMode, nil)
        }

        for (vd, origin) in zip(virtuals, arrangement.virtualOrigins) {
            CGConfigureDisplayOrigin(cfg, vd.displayID, Int32(origin.x.rounded()), Int32(origin.y.rounded()))
        }

        for (id, origin) in savedOtherOrigins where activeOtherIDs.contains(id) {
            CGConfigureDisplayOrigin(cfg, id, Int32(origin.x.rounded()), Int32(origin.y.rounded()))
        }

        CGConfigureDisplayOrigin(
            cfg,
            physical.displayID,
            Int32(arrangement.parkedPhysicalOrigin.x.rounded()),
            Int32(arrangement.parkedPhysicalOrigin.y.rounded())
        )

        let completeErr = CGCompleteDisplayConfiguration(cfg, .forSession)
        if completeErr != .success {
            Log.error("topology: CGCompleteDisplayConfiguration failed (\(completeErr.rawValue))")
            return false
        }

        let actualPhys = CGDisplayBounds(physical.displayID)
        let actualVirts = virtuals.map { "\($0.spec.name)(\($0.displayID))@\(Int(CGDisplayBounds($0.displayID).minX)),\(Int(CGDisplayBounds($0.displayID).minY))" }
            .joined(separator: " ")
        Log.info("topology: applied virtuals=[\(actualVirts)] parked physical \(physical.displayID) -> requested (\(Int(arrangement.parkedPhysicalOrigin.x)),\(Int(arrangement.parkedPhysicalOrigin.y))) actual (\(Int(actualPhys.minX)),\(Int(actualPhys.minY)))")
        return true
    }

    /// Returns true if all virtual displays sit at their exact expected 1D/2D grid offsets relative to `V0`,
    /// non-overlapping with the parked physical display, and the physical display is still un-mirrored at its
    /// full pre-split width/height.
    public func areVirtualsOrderedCorrectly(
        virtuals: [VirtualDisplay],
        physicalID: CGDirectDisplayID,
        expectedPhysicalSize: CGSize? = nil
    ) -> Bool {
        guard virtuals.count >= 2 else { return true }
        if CGDisplayMirrorsDisplay(physicalID) != kCGNullDirectDisplay { return false }
        let vBounds = virtuals.map { CGDisplayBounds($0.displayID) }
        let pBounds = CGDisplayBounds(physicalID)
        if let expected = expectedPhysicalSize {
            if abs(pBounds.width - expected.width) > 4.0 || abs(pBounds.height - expected.height) > 4.0 {
                return false
            }
        }
        for (i, vd) in virtuals.enumerated() {
            if CGDisplayMirrorsDisplay(vd.displayID) != kCGNullDirectDisplay { return false }
            if abs(vBounds[i].width - CGFloat(vd.spec.pointWidth)) > 4.0
                || abs(vBounds[i].height - CGFloat(vd.spec.pointHeight)) > 4.0 {
                return false
            }
        }
        let origin0 = vBounds[0].origin
        let local0 = virtuals[0].spec.canvasRectPt.origin
        for i in 1..<vBounds.count {
            let expectedDX = virtuals[i].spec.canvasRectPt.minX - local0.x
            let expectedDY = virtuals[i].spec.canvasRectPt.minY - local0.y
            let actualDX = vBounds[i].minX - origin0.x
            let actualDY = vBounds[i].minY - origin0.y
            if abs(actualDX - expectedDX) > 4.0 || abs(actualDY - expectedDY) > 4.0 {
                return false
            }
        }
        if vBounds.contains(where: { $0.intersects(pBounds) }) { return false }
        return true
    }

    /// Temporarily promotes the physical monitor to primary `(0, 0)` during macOS Lock Screen / Fast User Switching
    /// if a virtual display was primary, ensuring `loginwindow` renders the unlock password prompt on the physical
    /// monitor while keeping virtual displays (and their Spaces/windows) alive.
    public func promotePhysicalForLockIfNeeded(physicalID: CGDirectDisplayID, virtuals: [VirtualDisplay]) {
        guard !promotedForLock, CGDisplayIsOnline(physicalID) != 0 else { return }
        let mainID = CGMainDisplayID()
        guard virtuals.contains(where: { $0.displayID == mainID }) else { return }

        let pBounds = CGDisplayBounds(physicalID)
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        CGConfigureDisplayOrigin(cfg, physicalID, 0, 0)
        var vx = Int32(pBounds.width.rounded())
        for vd in virtuals {
            CGConfigureDisplayOrigin(cfg, vd.displayID, vx, Int32(pBounds.height.rounded()))
            vx += Int32(vd.spec.pointWidth)
        }
        let st = CGCompleteDisplayConfiguration(cfg, .forSession)
        if st == .success {
            promotedForLock = true
            Log.info("topology: promoted physical display \(physicalID) to (0,0) for lock screen")
        } else {
            Log.warn("topology: failed to promote physical display for lock screen (err \(st.rawValue))")
        }
    }

    /// True if `promotePhysicalForLockIfNeeded` swapped display origins while locked.
    public var wasPromotedForLock: Bool { promotedForLock }

    /// Restores the physical display and other monitors to their pre-split origins.
    /// Call AFTER destroying virtual displays so WindowServer doesn't collide `displayID` with `V0` at `(0,0)`.
    public func restorePhysicalOrigin(displayID: CGDirectDisplayID) {
        defer {
            savedPhysicalOrigin = nil
            savedPhysicalUUID = nil
            savedPhysicalMode = nil
            savedOtherOrigins.removeAll()
            promotedForLock = false
        }
        guard let savedOrigin = savedPhysicalOrigin, CGDisplayIsOnline(displayID) != 0 else { return }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        if CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay {
            CGConfigureDisplayMirrorOfDisplay(cfg, displayID, kCGNullDirectDisplay)
        }
        if let savedMode = savedPhysicalMode,
           let curMode = CGDisplayCopyDisplayMode(displayID),
           (curMode.width != savedMode.width || curMode.height != savedMode.height || curMode.pixelWidth != savedMode.pixelWidth) {
            CGConfigureDisplayWithDisplayMode(cfg, displayID, savedMode, nil)
        }
        let activeOthers = savedOtherOrigins.filter { CGDisplayIsOnline($0.key) != 0 && CGDisplayIsActive($0.key) != 0 }
        var targetOrigin = activeOthers.isEmpty ? .zero : savedOrigin
        if !activeOthers.isEmpty,
           let primaryOtherID = activeOthers.first(where: { abs($0.value.x) < 1 && abs($0.value.y) < 1 })?.key,
           abs(targetOrigin.x) < 1 && abs(targetOrigin.y) < 1 {
            // Clamshell -> lid-open -> deactivate: place physical monitor cleanly above the primary built-in screen.
            let pBounds = CGDisplayBounds(displayID)
            let otherBounds = CGDisplayBounds(primaryOtherID)
            targetOrigin = CGPoint(
                x: (otherBounds.midX - pBounds.width / 2.0).rounded(),
                y: (otherBounds.minY - pBounds.height).rounded()
            )
        }
        CGConfigureDisplayOrigin(cfg, displayID, Int32(targetOrigin.x.rounded()), Int32(targetOrigin.y.rounded()))
        for (id, o) in activeOthers {
            CGConfigureDisplayOrigin(cfg, id, Int32(o.x.rounded()), Int32(o.y.rounded()))
        }
        let st = CGCompleteDisplayConfiguration(cfg, .forSession)
        Log.info("topology: restored physical display \(displayID) to (\(Int(targetOrigin.x)),\(Int(targetOrigin.y))) -> \(st == .success ? "ok" : "err \(st.rawValue)")")
    }
}

/// Moves standard application windows sitting on the parked physical display onto their corresponding virtual panes.
/// Snapshots display geometry on the main thread and executes all AX IPC off-main so slow apps never stall the UI.
public enum WindowGather {
    private struct PaneTarget: Sendable {
        let name: String
        let canvasRectPt: CGRect
        let usableFrame: CGRect
    }

    public static func migrateWindowsAsync(
        fromPhysical physicalID: CGDirectDisplayID,
        into virtuals: [VirtualDisplay],
        completion: ((Int) -> Void)? = nil
    ) {
        guard !virtuals.isEmpty else {
            completion?(0)
            return
        }
        guard AXIsProcessTrusted() else {
            Log.info("window gather: Accessibility not granted; skipping automatic migration")
            completion?(0)
            return
        }

        let physBounds = CGDisplayBounds(physicalID)
        guard physBounds.width > 0 && physBounds.height > 0 else {
            completion?(0)
            return
        }

        let targets = virtuals.map { vd in
            PaneTarget(name: vd.spec.name, canvasRectPt: vd.spec.canvasRectPt, usableFrame: usableArea(vd.displayID))
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let appInfos: [(pid: pid_t, name: String)] = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != myPID }
            .map { ($0.processIdentifier, $0.localizedName ?? "app") }

        DispatchQueue.global(qos: .userInitiated).async {
            let moved = performMigration(physBounds: physBounds, targets: targets, apps: appInfos, physicalID: physicalID)
            if let completion {
                DispatchQueue.main.async { completion(moved) }
            }
        }
    }

    private static func performMigration(
        physBounds: CGRect,
        targets: [PaneTarget],
        apps: [(pid: pid_t, name: String)],
        physicalID: CGDirectDisplayID
    ) -> Int {
        var moved = 0
        for app in apps {
            let axApp = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(axApp, 0.2)

            var rawWindows: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows) == .success,
                  let windows = rawWindows as? [AXUIElement] else { continue }

            for window in windows {
                guard stringAttr(window, kAXSubroleAttribute) == (kAXStandardWindowSubrole as String),
                      !boolAttr(window, kAXMinimizedAttribute),
                      !boolAttr(window, "AXFullScreen"),
                      let pos = pointAttr(window),
                      let size = sizeAttr(window) else { continue }

                let frame = CGRect(origin: pos, size: size)
                let overlap = frame.intersection(physBounds)
                let frameArea = max(1, frame.width * frame.height)
                guard !overlap.isNull && (overlap.width * overlap.height) / frameArea >= 0.4 else { continue }

                let unionW = max(1, targets.map(\.canvasRectPt.maxX).max() ?? physBounds.width)
                let unionH = max(1, targets.map(\.canvasRectPt.maxY).max() ?? physBounds.height)
                let relCenterX = max(0, min(1, (frame.midX - physBounds.minX) / physBounds.width))
                let relCenterY = max(0, min(1, (frame.midY - physBounds.minY) / physBounds.height))

                let target = targets.first { t in
                    let minU = t.canvasRectPt.minX / unionW
                    let maxU = t.canvasRectPt.maxX / unionW
                    let minV = t.canvasRectPt.minY / unionH
                    let maxV = t.canvasRectPt.maxY / unionH
                    return relCenterX >= minU && relCenterX <= maxU && relCenterY >= minV && relCenterY <= maxV
                } ?? targets[0]

                let dest = target.usableFrame
                var newSize = CGSize(
                    width: min(size.width, dest.width),
                    height: min(size.height, dest.height)
                )
                let localX = (frame.minX - physBounds.minX) - target.canvasRectPt.minX
                let localY = (frame.minY - physBounds.minY) - target.canvasRectPt.minY
                let clampedX = dest.minX + max(0, min(localX, dest.width - newSize.width))
                let clampedY = max(dest.minY, min(dest.minY + localY, dest.maxY - newSize.height))
                var newPos = CGPoint(x: clampedX.rounded(), y: clampedY.rounded())

                guard let sizeVal = AXValueCreate(.cgSize, &newSize),
                      let posVal = AXValueCreate(.cgPoint, &newPos) else { continue }

                if newSize != size { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal) }
                let err = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
                if newSize != size { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal) }

                if err == .success {
                    moved += 1
                    Log.info("window gather: moved '\(app.name)' -> \(target.name)")
                }
            }
        }

        if moved > 0 {
            Log.info("window gather: migrated \(moved) window(s) off physical display \(physicalID)")
        }
        return moved
    }

    private static func usableArea(_ id: CGDirectDisplayID) -> CGRect {
        let b = CGDisplayBounds(id)
        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        if let screen = DisplayEnumerator.nsScreen(for: id) {
            let v = screen.visibleFrame
            let r = CGRect(x: v.minX, y: primaryH - v.maxY, width: v.width, height: v.height)
            if r.width > 100 && r.height > 100 && b.insetBy(dx: -1, dy: -1).contains(r) {
                return r
            }
        }
        return CGRect(x: b.minX, y: b.minY + 32, width: b.width, height: max(100, b.height - 32))
    }

    private static func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    private static func stringAttr(_ e: AXUIElement, _ name: String) -> String? { attr(e, name) as? String }
    private static func boolAttr(_ e: AXUIElement, _ name: String) -> Bool { (attr(e, name) as? Bool) ?? false }
    private static func pointAttr(_ e: AXUIElement) -> CGPoint? {
        guard let v = attr(e, kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }
    private static func sizeAttr(_ e: AXUIElement) -> CGSize? {
        guard let v = attr(e, kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
}

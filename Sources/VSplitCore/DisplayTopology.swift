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

    /// Briefly mirrors `physical` onto `primaryVirtual` (making `primaryVirtual` the mirror master) BEFORE parking
    /// `physical`. This causes macOS WindowServer to natively evacuate 100% of pre-existing Desktop Spaces,
    /// Full-Screen app Spaces, and open windows (Finder, Chrome, Arc, etc.) from `physical` onto `primaryVirtual`
    /// with full native `CGSSpace` ownership — requiring zero Accessibility permission.
    /// Follow up ~0.35s later with `applySplitArrangement`, which atomically un-mirrors `physical` and restores its
    /// full saved ultrawide display mode, leaving `physical` with a single fresh, empty Space behind `CanvasWindow`.
    @discardableResult
    public func beginSpaceEvacuation(physical: PhysicalDisplay, onto primaryVirtual: VirtualDisplay) -> Bool {
        guard savedPhysicalMode != nil else { return false }

        var activeIDs = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetActiveDisplayList(UInt32(activeIDs.count), &activeIDs, &count)

        let isNewMonitor = (savedPhysicalUUID != physical.uuid)
        if isNewMonitor {
            savedPhysicalOrigin = physical.bounds.origin
            savedPhysicalUUID = physical.uuid
            savedOtherOrigins.removeAll()
        }

        var hasOtherPhysical = false
        for id in activeIDs.prefix(Int(count)) {
            if id == physical.displayID || id == primaryVirtual.displayID { continue }
            if DisplayEnumerator.isVSplitVirtual(id) { continue }
            if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { continue }
            hasOtherPhysical = true
            if isNewMonitor || savedOtherOrigins[id] == nil {
                savedOtherOrigins[id] = CGDisplayBounds(id).origin
            }
        }

        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        if CGDisplayMirrorsDisplay(primaryVirtual.displayID) != kCGNullDirectDisplay {
            CGConfigureDisplayMirrorOfDisplay(cfg, primaryVirtual.displayID, kCGNullDirectDisplay)
        }
        let targetOrigin = hasOtherPhysical ? (savedPhysicalOrigin ?? physical.bounds.origin) : .zero
        CGConfigureDisplayOrigin(cfg, primaryVirtual.displayID, Int32(targetOrigin.x.rounded()), Int32(targetOrigin.y.rounded()))
        CGConfigureDisplayMirrorOfDisplay(cfg, physical.displayID, primaryVirtual.displayID)
        let st = CGCompleteDisplayConfiguration(cfg, .forSession)
        if st == .success {
            Log.info("topology: evacuating pre-existing Spaces/windows from physical \(physical.displayID) -> '\(primaryVirtual.spec.name)' (\(primaryVirtual.displayID))")
            return true
        }
        Log.warn("topology: space evacuation mirror step failed (err \(st.rawValue)); falling back to direct arrangement")
        return false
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
        // a newly attached virtual display onto the physical monitor, or we may have just completed Space evacuation).
        let physicalWasMirrored = CGDisplayMirrorsDisplay(physical.displayID) != kCGNullDirectDisplay
        if physicalWasMirrored {
            CGConfigureDisplayMirrorOfDisplay(cfg, physical.displayID, kCGNullDirectDisplay)
        }
        for vd in virtuals {
            if CGDisplayMirrorsDisplay(vd.displayID) != kCGNullDirectDisplay {
                CGConfigureDisplayMirrorOfDisplay(cfg, vd.displayID, kCGNullDirectDisplay)
            }
        }

        // Unconditionally restore the saved full ultrawide display mode if physical was mirrored or shifted.
        if let savedMode = savedPhysicalMode {
            let curMode = CGDisplayCopyDisplayMode(physical.displayID)
            let modeDiffers = curMode == nil
                || curMode!.width != savedMode.width
                || curMode!.height != savedMode.height
                || curMode!.pixelWidth != savedMode.pixelWidth
            if physicalWasMirrored || modeDiffers {
                if !physicalWasMirrored, let curMode {
                    Log.warn("topology: physical display \(physical.displayID) mode shifted to \(curMode.width)x\(curMode.height) (\(curMode.pixelWidth)px); restoring \(savedMode.width)x\(savedMode.height) (\(savedMode.pixelWidth)px)")
                }
                CGConfigureDisplayWithDisplayMode(cfg, physical.displayID, savedMode, nil)
            }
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

/// Detects and moves application windows sitting on the parked physical display onto their corresponding virtual panes.
/// Snapshots display geometry on the main thread and executes all AX IPC off-main so slow apps never stall the UI.
public enum WindowGather {
    public struct StrandedApp: Equatable, Sendable {
        public let pid: pid_t
        public let name: String
    }

    public struct PhysicalDisplayAudit: Equatable, Sendable {
        public let strandedApps: [StrandedApp]
        public let missionControlActive: Bool
    }

    private struct PaneTarget: Sendable {
        let name: String
        let canvasRectPt: CGRect
        let usableFrame: CGRect
    }

    private static let ignoredSystemOwners: Set<String> = [
        "Window Server", "Dock", "Control Center", "Notification Center",
        "Wallpaper", "Spotlight", "SystemUIServer", "loginwindow", "VSplit"
    ]

    /// Pure geometry helper: returns true if a window frame sits primarily on the parked physical monitor.
    public static func isWindowOnPhysical(_ frame: CGRect, physicalBounds: CGRect) -> Bool {
        guard physicalBounds.width > 0, physicalBounds.height > 0,
              frame.width >= 80, frame.height >= 50 else { return false }
        let overlap = frame.intersection(physicalBounds)
        guard !overlap.isNull else { return false }
        let frameArea = max(1, frame.width * frame.height)
        if (overlap.width * overlap.height) / frameArea >= 0.30 { return true }
        return physicalBounds.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    /// Returns true for Finder's non-movable desktop backdrop window covering the full display bounds.
    public static func isDesktopBackdrop(
        appName: String,
        role: String,
        subrole: String,
        title: String,
        frame: CGRect,
        physicalBounds: CGRect
    ) -> Bool {
        if role == "AXScrollArea" || role == "AXDesktop" { return true }
        if appName == "Finder" && subrole.isEmpty && title.isEmpty
            && abs(frame.width - physicalBounds.width) < 4
            && abs(frame.height - physicalBounds.height) < 4 {
            return true
        }
        return false
    }

    /// Fast (<0.3 ms), zero-Accessibility single-pass audit of WindowServer's on-screen window list:
    /// 1. Detects real application windows trapped behind CanvasWindow on `physicalID`.
    /// 2. Detects whether Mission Control / App Exposé is currently active on screen.
    public static func auditPhysicalDisplay(_ physicalID: CGDirectDisplayID) -> PhysicalDisplayAudit {
        let physBounds = CGDisplayBounds(physicalID)
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return PhysicalDisplayAudit(strandedApps: [], missionControlActive: false)
        }

        var missionControl = false
        var seenPIDs = Set<pid_t>()
        var stranded: [StrandedApp] = []

        for w in list {
            let owner = (w[kCGWindowOwnerName as String] as? String) ?? ""
            let name = (w[kCGWindowName as String] as? String) ?? ""
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            guard let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }

            if owner == "Dock" && ((layer >= 17 && layer <= 25 && rect.width >= 500 && rect.height >= 300)
                                   || name == "Mission Control" || name == "Spaces") {
                missionControl = true
                continue
            }

            guard layer == 0,
                  let pidNum = w[kCGWindowOwnerPID as String] as? NSNumber else {
                continue
            }
            let pid = pid_t(pidNum.int32Value)
            guard pid != myPID, !ignoredSystemOwners.contains(owner) else { continue }
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.01 else { continue }
            if owner == "Finder" && name.isEmpty
                && abs(rect.width - physBounds.width) < 4
                && abs(rect.height - physBounds.height) < 4 {
                continue
            }

            if isWindowOnPhysical(rect, physicalBounds: physBounds), !seenPIDs.contains(pid) {
                seenPIDs.insert(pid)
                stranded.append(StrandedApp(pid: pid, name: owner.isEmpty ? "App" : owner))
            }
        }

        stranded.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return PhysicalDisplayAudit(strandedApps: stranded, missionControlActive: missionControl)
    }

    /// Moves windows off `physicalID` onto `virtuals`.
    /// - `onlyPIDs`: when non-nil, only inspects those PIDs (sub-millisecond targeted rescue when Finder/Chrome activates).
    /// - `preferredPaneIndex`: when non-nil, places rescued windows directly onto that pane (e.g. the pane under the cursor)
    ///   and raises them; when nil, maps each window spatially by its previous position on the ultrawide.
    public static func migrateWindowsAsync(
        fromPhysical physicalID: CGDirectDisplayID,
        into virtuals: [VirtualDisplay],
        onlyPIDs: Set<pid_t>? = nil,
        preferredPaneIndex: Int? = nil,
        completion: ((Int) -> Void)? = nil
    ) {
        guard !virtuals.isEmpty else {
            completion?(0)
            return
        }
        guard AXIsProcessTrusted() else {
            if onlyPIDs == nil {
                Log.info("window gather: Accessibility not granted; skipping automatic migration")
            }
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
            .filter { app in
                guard !app.isTerminated, app.processIdentifier != myPID else { return false }
                if let onlyPIDs {
                    return onlyPIDs.contains(app.processIdentifier)
                }
                return app.activationPolicy == .regular
            }
            .map { ($0.processIdentifier, $0.localizedName ?? "app") }

        guard !appInfos.isEmpty else {
            completion?(0)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let result = performMigration(
                physBounds: physBounds,
                targets: targets,
                apps: appInfos,
                physicalID: physicalID,
                preferredPaneIndex: preferredPaneIndex
            )
            // If we exited Full-Screen on any trapped window on `P`, schedule one follow-up move after macOS
            // completes the ~0.4s Full-Screen exit transition.
            if !result.exitedFullScreenPIDs.isEmpty {
                let followUpApps = appInfos.filter { result.exitedFullScreenPIDs.contains($0.pid) }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) {
                    _ = performMigration(
                        physBounds: physBounds,
                        targets: targets,
                        apps: followUpApps,
                        physicalID: physicalID,
                        preferredPaneIndex: preferredPaneIndex
                    )
                }
            }
            if let completion {
                DispatchQueue.main.async { completion(result.moved) }
            }
        }
    }

    private struct MigrationResult {
        var moved: Int
        var exitedFullScreenPIDs: Set<pid_t>
    }

    private static let allowedSubroles: Set<String> = [
        "",
        kAXStandardWindowSubrole as String,
        kAXDialogSubrole as String,
        kAXFloatingWindowSubrole as String,
        kAXSystemDialogSubrole as String,
    ]

    private static func performMigration(
        physBounds: CGRect,
        targets: [PaneTarget],
        apps: [(pid: pid_t, name: String)],
        physicalID: CGDirectDisplayID,
        preferredPaneIndex: Int?
    ) -> MigrationResult {
        var moved = 0
        var exitedFullScreenPIDs = Set<pid_t>()

        for app in apps {
            let axApp = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(axApp, 0.2)

            var rawWindows: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows) == .success,
                  let windows = rawWindows as? [AXUIElement] else { continue }

            for window in windows {
                let role = stringAttr(window, kAXRoleAttribute) ?? ""
                let subrole = stringAttr(window, kAXSubroleAttribute) ?? ""
                let title = stringAttr(window, kAXTitleAttribute) ?? ""
                guard allowedSubroles.contains(subrole),
                      !boolAttr(window, kAXMinimizedAttribute),
                      let pos = pointAttr(window),
                      let size = sizeAttr(window) else { continue }

                let frame = CGRect(origin: pos, size: size)
                guard !isDesktopBackdrop(
                    appName: app.name,
                    role: role,
                    subrole: subrole,
                    title: title,
                    frame: frame,
                    physicalBounds: physBounds
                ) else { continue }
                guard isWindowOnPhysical(frame, physicalBounds: physBounds) else { continue }

                // Exit Full-Screen on the hidden parked physical display first; try AXFullScreen attribute,
                // then fall back to pressing the window's Full-Screen button (required for Chromium/Electron apps).
                if boolAttr(window, "AXFullScreen") {
                    var exited = AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse) == .success
                    if !exited, let fsBtn = attr(window, kAXFullScreenButtonAttribute),
                       CFGetTypeID(fsBtn) == AXUIElementGetTypeID() {
                        exited = AXUIElementPerformAction(fsBtn as! AXUIElement, kAXPressAction as CFString) == .success
                    }
                    if exited {
                        exitedFullScreenPIDs.insert(app.pid)
                        Log.info("window gather: exiting full-screen for '\(app.name)' trapped on parked physical display")
                    }
                    continue
                }

                let target: PaneTarget
                if let pref = preferredPaneIndex, pref >= 0, pref < targets.count {
                    target = targets[pref]
                } else {
                    let unionW = max(1, targets.map(\.canvasRectPt.maxX).max() ?? physBounds.width)
                    let unionH = max(1, targets.map(\.canvasRectPt.maxY).max() ?? physBounds.height)
                    let relCenterX = max(0, min(1, (frame.midX - physBounds.minX) / physBounds.width))
                    let relCenterY = max(0, min(1, (frame.midY - physBounds.minY) / physBounds.height))

                    target = targets.first { t in
                        let minU = t.canvasRectPt.minX / unionW
                        let maxU = t.canvasRectPt.maxX / unionW
                        let minV = t.canvasRectPt.minY / unionH
                        let maxV = t.canvasRectPt.maxY / unionH
                        return relCenterX >= minU && relCenterX <= maxU && relCenterY >= minV && relCenterY <= maxV
                    } ?? targets[0]
                }

                let dest = target.usableFrame
                var newSize = CGSize(
                    width: min(size.width, dest.width),
                    height: min(size.height, dest.height)
                )
                let clampedX: CGFloat
                let clampedY: CGFloat
                if preferredPaneIndex != nil {
                    // Center rescued app windows cleanly on the active pane under the cursor.
                    clampedX = dest.minX + max(0, (dest.width - newSize.width) / 2.0)
                    clampedY = dest.minY + max(0, (dest.height - newSize.height) / 2.0)
                } else {
                    let localX = (frame.minX - physBounds.minX) - target.canvasRectPt.minX
                    let localY = (frame.minY - physBounds.minY) - target.canvasRectPt.minY
                    clampedX = dest.minX + max(0, min(localX, dest.width - newSize.width))
                    clampedY = max(dest.minY, min(dest.minY + localY, dest.maxY - newSize.height))
                }
                var newPos = CGPoint(x: clampedX.rounded(), y: clampedY.rounded())

                guard let sizeVal = AXValueCreate(.cgSize, &newSize),
                      let posVal = AXValueCreate(.cgPoint, &newPos) else { continue }

                if newSize != size { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal) }
                let err = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
                if newSize != size { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal) }

                // Verify the window actually left the parked physical display; if WindowServer pinned it to P's Space,
                // invoke the app's native "Window -> Move to <Display>" menu item to transfer CGSSpace ownership cleanly.
                var relocated = (err == .success)
                if relocated, let afterPos = pointAttr(window),
                   isWindowOnPhysical(CGRect(origin: afterPos, size: newSize), physicalBounds: physBounds) {
                    relocated = triggerMoveToDisplayMenu(axApp: axApp, displayName: target.name)
                }

                if relocated {
                    if preferredPaneIndex != nil {
                        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    }
                    moved += 1
                    Log.info("window gather: moved '\(app.name)' -> \(target.name)")
                }
            }
        }

        if moved > 0 {
            Log.info("window gather: migrated \(moved) window(s) off physical display \(physicalID)")
        }
        return MigrationResult(moved: moved, exitedFullScreenPIDs: exitedFullScreenPIDs)
    }

    /// Searches the app's `Window` menu for macOS's native `Move to <displayName>` item and triggers it.
    private static func triggerMoveToDisplayMenu(axApp: AXUIElement, displayName: String) -> Bool {
        guard let bar = attr(axApp, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        guard let topItems = attr(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] else { return false }
        let targetSuffix = displayName.lowercased()
        for top in topItems {
            let topTitle = (stringAttr(top, kAXTitleAttribute) ?? "").lowercased()
            guard topTitle == "window" else { continue }
            guard let menus = attr(top, kAXChildrenAttribute) as? [AXUIElement], let menu = menus.first,
                  let items = attr(menu, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            for item in items {
                let itemTitle = (stringAttr(item, kAXTitleAttribute) ?? "").lowercased()
                if itemTitle.contains(targetSuffix) && itemTitle.contains("move") {
                    if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }
        }
        return false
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

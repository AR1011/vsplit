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
        /// Non-overlapping origins matching `otherDisplayFrames` in order (unchanged unless an other display
        /// collided with the virtual displays while V0 had to anchor `(0, 0)`).
        public let adjustedOtherOrigins: [CGPoint]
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
    /// guarantees at least one display sits at `(0, 0)` with zero overlaps, and parks the physical monitor touching
    /// only a corner (zero shared edge).
    public static func planArrangement(
        physicalFrame: CGRect,
        virtualLocalFrames: [CGRect],
        otherDisplayFrames: [CGRect]
    ) -> Arrangement {
        let primaryOther = otherDisplayFrames.first { abs($0.minX) < 1.0 && abs($0.minY) < 1.0 }
        var startOrigin = (primaryOther != nil) ? physicalFrame.origin : .zero

        // If another display already occupies (0, 0) and collides with the proposed virtual displays
        // (e.g. clamshell savedPhysicalOrigin == (0,0) -> lid open with built-in primary at (0,0)),
        // place the virtual displays cleanly centered directly above the built-in primary screen.
        let proposedUnion = CGRect(origin: startOrigin, size: physicalFrame.size)
        if let primaryOther, otherDisplayFrames.contains(where: { $0.intersects(proposedUnion) }) {
            let otherUnion = otherDisplayFrames.reduce(CGRect.null) { $0.union($1) }
            startOrigin = CGPoint(
                x: (primaryOther.midX - physicalFrame.width / 2.0).rounded(),
                y: (otherUnion.minY - physicalFrame.height).rounded()
            )
        }

        var virtualOrigins: [CGPoint] = []
        var virtualFrames: [CGRect] = []
        for local in virtualLocalFrames {
            let origin = CGPoint(x: (startOrigin.x + local.minX).rounded(), y: (startOrigin.y + local.minY).rounded())
            virtualOrigins.append(origin)
            virtualFrames.append(CGRect(origin: origin, size: local.size))
        }
        let virtualUnion = virtualFrames.reduce(CGRect.null) { $0.union($1) }

        // If NO other display occupies (0, 0), V0 anchors (0, 0). Any other display that overlaps `virtualUnion`
        // (or another stationary display) is placed cleanly without colliding against ANY occupied display.
        let adjustedOtherOrigins: [CGPoint]
        let adjustedOtherFrames: [CGRect]
        if primaryOther == nil {
            adjustedOtherOrigins = resolveNonOverlappingOrigins(anchorRect: virtualUnion, others: otherDisplayFrames)
            adjustedOtherFrames = zip(adjustedOtherOrigins, otherDisplayFrames).map { CGRect(origin: $0, size: $1.size) }
        } else {
            adjustedOtherOrigins = otherDisplayFrames.map { CGPoint(x: $0.minX.rounded(), y: $0.minY.rounded()) }
            adjustedOtherFrames = zip(adjustedOtherOrigins, otherDisplayFrames).map { CGRect(origin: $0, size: $1.size) }
        }

        let occupied = adjustedOtherFrames + virtualFrames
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
            parkedPhysicalOrigin: CGPoint(x: parked.x.rounded(), y: parked.y.rounded()),
            adjustedOtherOrigins: adjustedOtherOrigins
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

    /// Resolves pairwise non-overlapping origins for `others` around a fixed `anchorRect`.
    /// Reserves all stationary displays (that do not collide with `anchorRect` or earlier stationary displays)
    /// FIRST, then places each displaced display against the full occupied set so two displays can never collide.
    public static func resolveNonOverlappingOrigins(
        anchorRect: CGRect,
        others: [CGRect]
    ) -> [CGPoint] {
        guard !others.isEmpty else { return [] }
        var finalOrigins = [CGPoint?](repeating: nil, count: others.count)
        var occupied: [CGRect] = [anchorRect]
        var displacedIndices: [Int] = []

        // Pass 1: reserve every stationary display that doesn't intersect anchorRect or an earlier stationary display.
        for (i, other) in others.enumerated() {
            let rounded = CGRect(
                origin: CGPoint(x: other.minX.rounded(), y: other.minY.rounded()),
                size: other.size
            )
            if occupied.allSatisfy({ !$0.intersects(rounded) }) {
                finalOrigins[i] = rounded.origin
                occupied.append(rounded)
            } else {
                displacedIndices.append(i)
            }
        }

        // Pass 2: place each displaced display against the entire occupied set.
        for i in displacedIndices {
            let size = others[i].size
            let occUnion = occupied.reduce(CGRect.null) { $0.union($1) }
            var candidates: [CGPoint] = [
                CGPoint(x: (anchorRect.midX - size.width / 2.0).rounded(), y: anchorRect.maxY.rounded()),
                CGPoint(x: anchorRect.minX.rounded(), y: anchorRect.maxY.rounded()),
                CGPoint(x: (anchorRect.maxX - size.width).rounded(), y: anchorRect.maxY.rounded()),
            ]
            // Also try placing flush to the right or left of any existing occupied rect along the row below anchorRect.
            for occ in occupied {
                candidates.append(CGPoint(x: occ.maxX.rounded(), y: anchorRect.maxY.rounded()))
                candidates.append(CGPoint(x: (occ.minX - size.width).rounded(), y: anchorRect.maxY.rounded()))
            }
            candidates.append(contentsOf: [
                CGPoint(x: (anchorRect.midX - size.width / 2.0).rounded(), y: (anchorRect.minY - size.height).rounded()),
                CGPoint(x: occUnion.maxX.rounded(), y: anchorRect.minY.rounded()),
                CGPoint(x: (occUnion.minX - size.width).rounded(), y: anchorRect.minY.rounded()),
                CGPoint(x: (occUnion.midX - size.width / 2.0).rounded(), y: occUnion.maxY.rounded()),
                CGPoint(x: occUnion.maxX.rounded(), y: occUnion.maxY.rounded()),
            ])

            let chosen = candidates.first { origin in
                let rect = CGRect(origin: origin, size: size)
                return occupied.allSatisfy { !$0.intersects(rect) }
            } ?? CGPoint(x: occUnion.maxX.rounded(), y: occUnion.maxY.rounded())

            finalOrigins[i] = chosen
            occupied.append(CGRect(origin: chosen, size: size))
        }

        return finalOrigins.enumerated().map { idx, pt in
            pt ?? CGPoint(x: others[idx].minX.rounded(), y: others[idx].minY.rounded())
        }
    }
}

/// Applies and restores macOS CoreGraphics display arrangements, handles temporary lock-screen promotion,
/// and optionally migrates windows onto virtual panes on a background queue.
public final class DisplayTopology: DisplayTopologyManaging {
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
    public func beginSpaceEvacuation(physical: PhysicalDisplay, onto primaryVirtual: any VirtualDisplayHandle) -> Bool {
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
            let err = CGConfigureDisplayMirrorOfDisplay(cfg, primaryVirtual.displayID, kCGNullDirectDisplay)
            if err != .success {
                CGCancelDisplayConfiguration(cfg)
                Log.warn("topology: space evacuation un-mirror primaryVirtual failed (err \(err.rawValue))")
                return false
            }
        }
        let targetOrigin = hasOtherPhysical ? (savedPhysicalOrigin ?? physical.bounds.origin) : .zero
        let originErr = CGConfigureDisplayOrigin(cfg, primaryVirtual.displayID, Int32(targetOrigin.x.rounded()), Int32(targetOrigin.y.rounded()))
        let mirrorErr = CGConfigureDisplayMirrorOfDisplay(cfg, physical.displayID, primaryVirtual.displayID)
        guard originErr == .success, mirrorErr == .success else {
            CGCancelDisplayConfiguration(cfg)
            Log.warn("topology: space evacuation configure failed (origin=\(originErr.rawValue) mirror=\(mirrorErr.rawValue))")
            return false
        }
        let st = CGCompleteDisplayConfiguration(cfg, .forSession)
        guard st == .success else {
            Log.warn("topology: space evacuation mirror step failed (err \(st.rawValue)); falling back to direct arrangement")
            return false
        }
        let actualMaster = CGDisplayMirrorsDisplay(physical.displayID)
        if actualMaster != primaryVirtual.displayID {
            Log.warn("topology: space evacuation committed but physical \(physical.displayID) mirrors \(actualMaster) instead of \(primaryVirtual.displayID)")
            return false
        }
        Log.info("topology: evacuating pre-existing Spaces/windows from physical \(physical.displayID) -> '\(primaryVirtual.spec.name)' (\(primaryVirtual.displayID))")
        return true
    }

    /// Arranges the virtual displays to replace `physical` in global display space, and parks `physical`
    /// at a corner-touching coordinate. Records the pre-split layout once per physical monitor UUID so layout
    /// switches (e.g. 50/50 -> 60/40) preserve the true original origins.
    @discardableResult
    public func applySplitArrangement(
        physical: PhysicalDisplay,
        virtuals: [any VirtualDisplayHandle]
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
        var orderedOtherIDs: [CGDirectDisplayID] = []
        for id in activeIDs.prefix(Int(count)) {
            if id == physical.displayID || virtualIDSet.contains(id) { continue }
            if DisplayEnumerator.isVSplitVirtual(id) { continue }
            if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { continue }
            let b = CGDisplayBounds(id)
            orderedOtherIDs.append(id)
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

        func checked(_ op: String, _ err: CGError) -> Bool {
            if err != .success {
                CGCancelDisplayConfiguration(cfg)
                Log.error("topology: \(op) failed (err \(err.rawValue))")
                return false
            }
            return true
        }

        // Explicitly un-mirror BOTH the physical display and all virtual displays (macOS can auto-mirror
        // a newly attached virtual display onto the physical monitor, or we may have just completed Space evacuation).
        let physicalWasMirrored = CGDisplayMirrorsDisplay(physical.displayID) != kCGNullDirectDisplay
        if physicalWasMirrored {
            guard checked("un-mirror physical", CGConfigureDisplayMirrorOfDisplay(cfg, physical.displayID, kCGNullDirectDisplay)) else { return false }
        }
        for vd in virtuals {
            if CGDisplayMirrorsDisplay(vd.displayID) != kCGNullDirectDisplay {
                guard checked("un-mirror virtual \(vd.displayID)", CGConfigureDisplayMirrorOfDisplay(cfg, vd.displayID, kCGNullDirectDisplay)) else { return false }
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
                guard checked("restore physical mode", CGConfigureDisplayWithDisplayMode(cfg, physical.displayID, savedMode, nil)) else { return false }
            }
        }

        for (vd, origin) in zip(virtuals, arrangement.virtualOrigins) {
            guard checked("origin virtual \(vd.displayID)", CGConfigureDisplayOrigin(cfg, vd.displayID, Int32(origin.x.rounded()), Int32(origin.y.rounded()))) else { return false }
        }

        for (id, origin) in zip(orderedOtherIDs, arrangement.adjustedOtherOrigins) {
            guard checked("origin other \(id)", CGConfigureDisplayOrigin(cfg, id, Int32(origin.x.rounded()), Int32(origin.y.rounded()))) else { return false }
        }

        guard checked(
            "origin physical \(physical.displayID)",
            CGConfigureDisplayOrigin(
                cfg,
                physical.displayID,
                Int32(arrangement.parkedPhysicalOrigin.x.rounded()),
                Int32(arrangement.parkedPhysicalOrigin.y.rounded())
            )
        ) else { return false }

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
        virtuals: [any VirtualDisplayHandle],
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
    /// Returns `true` if no promotion was needed or promotion succeeded; returns `false` if skipped (asleep) or failed
    /// so the caller can schedule a deferred retry on display wake.
    @discardableResult
    public func promotePhysicalForLockIfNeeded(physicalID: CGDirectDisplayID, virtuals: [any VirtualDisplayHandle]) -> Bool {
        if promotedForLock { return true }
        let mainID = CGMainDisplayID()
        guard virtuals.contains(where: { $0.displayID == mainID }) else { return true }
        guard CGDisplayIsOnline(physicalID) != 0,
              CGDisplayIsActive(physicalID) != 0,
              CGDisplayIsAsleep(physicalID) == 0 else {
            return false
        }

        let pBounds = CGDisplayBounds(physicalID)
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        if CGConfigureDisplayOrigin(cfg, physicalID, 0, 0) != .success {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        var vx = Int32(pBounds.width.rounded())
        for vd in virtuals {
            if CGConfigureDisplayOrigin(cfg, vd.displayID, vx, Int32(pBounds.height.rounded())) != .success {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
            vx += Int32(vd.spec.pointWidth)
        }
        let st = CGCompleteDisplayConfiguration(cfg, .forSession)
        if st == .success && CGMainDisplayID() == physicalID {
            promotedForLock = true
            Log.info("topology: promoted physical display \(physicalID) to (0,0) for lock screen")
            return true
        }
        Log.warn("topology: failed to promote physical display for lock screen (err \(st.rawValue), main=\(CGMainDisplayID()))")
        return false
    }

    /// True if `promotePhysicalForLockIfNeeded` swapped display origins while locked.
    public var wasPromotedForLock: Bool { promotedForLock }

    /// Restores the physical display and other monitors to their pre-split origins using the shared collision-free
    /// placement solver. Preserves the saved snapshot on failure so retries still have original origins/modes.
    /// Call AFTER destroying virtual displays so WindowServer doesn't collide `displayID` with `V0` at `(0,0)`.
    @discardableResult
    public func restorePhysicalOrigin(displayID: CGDirectDisplayID, forceClear: Bool = false) -> Bool {
        func clearSaved() {
            savedPhysicalOrigin = nil
            savedPhysicalUUID = nil
            savedPhysicalMode = nil
            savedOtherOrigins.removeAll()
            promotedForLock = false
        }

        guard let savedOrigin = savedPhysicalOrigin else {
            if forceClear { clearSaved() }
            return true
        }
        guard CGDisplayIsOnline(displayID) != 0 else {
            clearSaved()
            return true
        }

        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else {
            if forceClear { clearSaved() }
            return false
        }

        func checked(_ op: String, _ err: CGError) -> Bool {
            if err != .success {
                CGCancelDisplayConfiguration(cfg)
                Log.warn("topology: restore \(op) failed (err \(err.rawValue))")
                return false
            }
            return true
        }

        if CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay {
            guard checked("un-mirror", CGConfigureDisplayMirrorOfDisplay(cfg, displayID, kCGNullDirectDisplay)) else {
                if forceClear { clearSaved() }
                return false
            }
        }
        if let savedMode = savedPhysicalMode,
           let curMode = CGDisplayCopyDisplayMode(displayID),
           (curMode.width != savedMode.width || curMode.height != savedMode.height || curMode.pixelWidth != savedMode.pixelWidth) {
            guard checked("mode", CGConfigureDisplayWithDisplayMode(cfg, displayID, savedMode, nil)) else {
                if forceClear { clearSaved() }
                return false
            }
        }

        let orderedOthers: [(id: CGDirectDisplayID, savedOrigin: CGPoint, size: CGSize)] = savedOtherOrigins
            .filter { CGDisplayIsOnline($0.key) != 0 && CGDisplayIsActive($0.key) != 0 }
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value, CGDisplayBounds($0.key).size) }

        let pSize = savedPhysicalMode.map { CGSize(width: $0.width, height: $0.height) } ?? CGDisplayBounds(displayID).size
        var targetOrigin = orderedOthers.isEmpty ? .zero : savedOrigin
        if !orderedOthers.isEmpty,
           let primaryOther = orderedOthers.first(where: { abs($0.savedOrigin.x) < 1 && abs($0.savedOrigin.y) < 1 }),
           abs(targetOrigin.x) < 1 && abs(targetOrigin.y) < 1 {
            // Clamshell -> lid-open -> deactivate: place physical monitor cleanly above the primary built-in screen.
            targetOrigin = CGPoint(
                x: (primaryOther.savedOrigin.x + primaryOther.size.width / 2.0 - pSize.width / 2.0).rounded(),
                y: (primaryOther.savedOrigin.y - pSize.height).rounded()
            )
        }
        let restoredPhysRect = CGRect(origin: targetOrigin, size: pSize)
        guard checked("physical origin", CGConfigureDisplayOrigin(cfg, displayID, Int32(targetOrigin.x.rounded()), Int32(targetOrigin.y.rounded()))) else {
            if forceClear { clearSaved() }
            return false
        }

        let otherRects = orderedOthers.map { CGRect(origin: $0.savedOrigin, size: $0.size) }
        let resolvedOtherOrigins = TopologyPlanner.resolveNonOverlappingOrigins(anchorRect: restoredPhysRect, others: otherRects)
        for (other, finalOrigin) in zip(orderedOthers, resolvedOtherOrigins) {
            guard checked("other \(other.id) origin", CGConfigureDisplayOrigin(cfg, other.id, Int32(finalOrigin.x.rounded()), Int32(finalOrigin.y.rounded()))) else {
                if forceClear { clearSaved() }
                return false
            }
        }

        let st = CGCompleteDisplayConfiguration(cfg, .forSession)
        Log.info("topology: restored physical display \(displayID) to (\(Int(targetOrigin.x)),\(Int(targetOrigin.y))) -> \(st == .success ? "ok" : "err \(st.rawValue)")")
        if st == .success || forceClear {
            clearSaved()
        }
        return st == .success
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
        public let missionControlTrigger: String?

        public init(strandedApps: [StrandedApp], missionControlActive: Bool, missionControlTrigger: String? = nil) {
            self.strandedApps = strandedApps
            self.missionControlActive = missionControlActive
            self.missionControlTrigger = missionControlTrigger
        }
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

    /// Pure classifier for Mission Control / App Exposé Dock overlay windows.
    /// Explicitly rejects macOS's normal `"Dock"` window (which sits at layer 20 covering the entire display on
    /// macOS 15/26/27) and requires non-zero visibility alpha + substantial dimensions so transparent/normal Dock
    /// windows never cause persistent false positives.
    public static func isMissionControlDockWindow(
        owner: String,
        name: String,
        layer: Int,
        alpha: Double,
        bounds: CGRect
    ) -> Bool {
        guard owner == "Dock", alpha > 0.01, bounds.width >= 400, bounds.height >= 200 else {
            return false
        }
        if name == "Mission Control" || name == "Spaces" {
            return true
        }
        // macOS's regular Dock host window is named "Dock" (layer 20, full display bounds); never treat it as Mission Control.
        guard name.isEmpty else {
            return false
        }
        if layer >= 17 && layer <= 25 {
            if abs(bounds.origin.y + 1.0) < 0.5 { return true }
            // Unnamed full-screen backdrop on non-Dock layers (e.g. layer 18/19) during Mission Control transitions.
            if layer != 20 && bounds.width >= 500 && bounds.height >= 300 { return true }
        }
        return false
    }

    // Pre-bridged CoreFoundation keys for zero-allocation CGWindowList inspection.
    private static let cfOwnerNameKey = UnsafeRawPointer(Unmanaged.passUnretained(kCGWindowOwnerName).toOpaque())
    private static let cfWindowNameKey = UnsafeRawPointer(Unmanaged.passUnretained(kCGWindowName).toOpaque())
    private static let cfLayerKey = UnsafeRawPointer(Unmanaged.passUnretained(kCGWindowLayer).toOpaque())
    private static let cfAlphaKey = UnsafeRawPointer(Unmanaged.passUnretained(kCGWindowAlpha).toOpaque())
    private static let cfBoundsKey = UnsafeRawPointer(Unmanaged.passUnretained(kCGWindowBounds).toOpaque())
    private static let cfOwnerPIDKey = UnsafeRawPointer(Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque())

    private static func cfInt(_ dict: CFDictionary, _ key: UnsafeRawPointer, default def: Int = 0) -> Int {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return def }
        var val: Int = def
        return CFNumberGetValue(unsafeBitCast(ptr, to: CFNumber.self), .longType, &val) ? val : def
    }

    private static func cfDouble(_ dict: CFDictionary, _ key: UnsafeRawPointer, default def: Double = 1.0) -> Double {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return def }
        var val: Double = def
        return CFNumberGetValue(unsafeBitCast(ptr, to: CFNumber.self), .doubleType, &val) ? val : def
    }

    private static func cfString(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> String {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return "" }
        return unsafeBitCast(ptr, to: CFString.self) as String
    }

    private static func cfRect(_ dict: CFDictionary, _ key: UnsafeRawPointer) -> CGRect? {
        guard let ptr = CFDictionaryGetValue(dict, key) else { return nil }
        return CGRect(dictionaryRepresentation: unsafeBitCast(ptr, to: CFDictionary.self))
    }

    /// Fast (<0.15 ms), zero-Accessibility, zero-bridging single-pass audit of WindowServer's on-screen window list:
    /// 1. Detects real application windows trapped behind CanvasWindow on `physicalID`.
    /// 2. Detects whether Mission Control / App Exposé is currently active on screen (omitting `.excludeDesktopElements`
    ///    so Dock's Mission Control backdrop / `y == -1` overlay windows are visible).
    /// Safe to call off the main thread so WindowServer IPC never stalls `@MainActor`.
    public static func auditPhysicalDisplay(_ physicalID: CGDirectDisplayID) -> PhysicalDisplayAudit {
        let physBounds = CGDisplayBounds(physicalID)
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let cfList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) else {
            return PhysicalDisplayAudit(strandedApps: [], missionControlActive: false)
        }

        let count = CFArrayGetCount(cfList)
        var missionControl = false
        var missionControlTrigger: String? = nil
        var seenPIDs = Set<pid_t>()
        var stranded: [StrandedApp] = []

        for i in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(cfList, i) else { continue }
            let dict = unsafeBitCast(rawPtr, to: CFDictionary.self)
            let layer = cfInt(dict, cfLayerKey)
            // Fast-path filter: only layer 0 (normal windows) and layers 17-25 (Mission Control Dock) matter.
            let isDockMCLayer = (layer >= 17 && layer <= 25)
            guard layer == 0 || isDockMCLayer else { continue }

            let alpha = cfDouble(dict, cfAlphaKey)
            guard alpha > 0.01, let rect = cfRect(dict, cfBoundsKey) else { continue }

            if isDockMCLayer {
                guard rect.width >= 400, rect.height >= 200 else { continue }
                let owner = cfString(dict, cfOwnerNameKey)
                guard owner == "Dock" else { continue }
                let name = cfString(dict, cfWindowNameKey)
                if isMissionControlDockWindow(owner: owner, name: name, layer: layer, alpha: alpha, bounds: rect) {
                    missionControl = true
                    if missionControlTrigger == nil {
                        let safeName: String
                        if name.isEmpty {
                            safeName = "<empty>"
                        } else if name == "Mission Control" || name == "Spaces" {
                            safeName = name
                        } else {
                            safeName = "<named:\(name.count)>"
                        }
                        missionControlTrigger = String(
                            format: "layer=%d alpha=%.2f name=%@ bounds=(%d,%d %dx%d)",
                            layer,
                            alpha,
                            safeName,
                            Int(rect.minX.rounded()),
                            Int(rect.minY.rounded()),
                            Int(rect.width.rounded()),
                            Int(rect.height.rounded())
                        )
                    }
                }
                continue
            }

            // Layer 0 window: fast spatial rejection before bridging any owner/name strings.
            guard isWindowOnPhysical(rect, physicalBounds: physBounds) else { continue }
            let pid = pid_t(cfInt(dict, cfOwnerPIDKey))
            guard pid != 0, pid != myPID, !seenPIDs.contains(pid) else { continue }

            let owner = cfString(dict, cfOwnerNameKey)
            guard !ignoredSystemOwners.contains(owner) else { continue }
            if owner == "Finder"
                && abs(rect.width - physBounds.width) < 4
                && abs(rect.height - physBounds.height) < 4
                && cfString(dict, cfWindowNameKey).isEmpty {
                continue
            }

            seenPIDs.insert(pid)
            stranded.append(StrandedApp(pid: pid, name: owner.isEmpty ? "App" : owner))
        }

        stranded.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return PhysicalDisplayAudit(
            strandedApps: stranded,
            missionControlActive: missionControl,
            missionControlTrigger: missionControlTrigger
        )
    }

    /// Fast (<0.1 ms), zero-Accessibility, zero-bridging check verifying whether `pid` currently owns any visible window
    /// overlapping the parked physical display. Avoids firing expensive AX IPC during normal Cmd-Tab/app clicks.
    public static func hasStrandedWindow(forPID targetPID: pid_t, physicalID: CGDirectDisplayID) -> Bool {
        let physBounds = CGDisplayBounds(physicalID)
        guard physBounds.width > 0, physBounds.height > 0 else { return false }
        guard let cfList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) else {
            return false
        }
        let count = CFArrayGetCount(cfList)
        for i in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(cfList, i) else { continue }
            let dict = unsafeBitCast(rawPtr, to: CFDictionary.self)
            guard pid_t(cfInt(dict, cfOwnerPIDKey)) == targetPID else { continue }
            guard cfInt(dict, cfLayerKey) == 0,
                  cfDouble(dict, cfAlphaKey) > 0.01,
                  let rect = cfRect(dict, cfBoundsKey),
                  isWindowOnPhysical(rect, physicalBounds: physBounds) else { continue }
            let owner = cfString(dict, cfOwnerNameKey)
            guard !ignoredSystemOwners.contains(owner) else { continue }
            if owner == "Finder"
                && abs(rect.width - physBounds.width) < 4
                && abs(rect.height - physBounds.height) < 4
                && cfString(dict, cfWindowNameKey).isEmpty {
                continue
            }
            return true
        }
        return false
    }

    private static let migrationQueue = DispatchQueue(label: "dev.vsplit.ax.migrate", qos: .userInitiated)
    private static let migrationLock = NSLock()
    private static var migrationEpoch: UInt64 = 0
    private static var inFlightPIDs: Set<pid_t> = []

    /// Immediately invalidates any queued or in-progress background AX window migration jobs
    /// (called on Mission Control entry, layout change, pause/lock, and deactivation).
    public static func cancelPendingMigrations() {
        migrationLock.lock()
        migrationEpoch &+= 1
        inFlightPIDs.removeAll()
        migrationLock.unlock()
    }

    private static func currentMigrationEpoch() -> UInt64 {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        return migrationEpoch
    }

    private static func claimPIDs(_ apps: [(pid: pid_t, name: String)]) -> (epoch: UInt64, claimed: [(pid: pid_t, name: String)]) {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        let epoch = migrationEpoch
        let fresh = apps.filter { !inFlightPIDs.contains($0.pid) }
        for a in fresh { inFlightPIDs.insert(a.pid) }
        return (epoch, fresh)
    }

    private static func releasePIDs(_ pids: [pid_t], epoch: UInt64) {
        migrationLock.lock()
        if migrationEpoch == epoch {
            for p in pids { inFlightPIDs.remove(p) }
        }
        migrationLock.unlock()
    }

    /// Moves windows off `physicalID` onto `virtuals` on a serialized, cancellable, per-PID-deduplicated queue.
    /// - `onlyPIDs`: when non-nil, only inspects those PIDs (sub-millisecond targeted rescue when Finder/Chrome activates).
    /// - `preferredPaneIndex`: when non-nil, places rescued windows directly onto that pane (e.g. the pane under the cursor)
    ///   and raises them; when nil, maps each window spatially by its previous position on the ultrawide.
    public static func migrateWindowsAsync(
        fromPhysical physicalID: CGDirectDisplayID,
        into virtuals: [any VirtualDisplayHandle],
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

        let (epoch, claimed) = claimPIDs(appInfos)
        guard !claimed.isEmpty else {
            completion?(0)
            return
        }

        let claimedPIDs = claimed.map(\.pid)
        migrationQueue.async {
            defer { releasePIDs(claimedPIDs, epoch: epoch) }
            guard currentMigrationEpoch() == epoch else {
                if let completion { DispatchQueue.main.async { completion(0) } }
                return
            }
            let result = performMigration(
                physBounds: physBounds,
                targets: targets,
                apps: claimed,
                physicalID: physicalID,
                preferredPaneIndex: preferredPaneIndex,
                expectedEpoch: epoch
            )
            // If we exited Full-Screen on any trapped window on `P`, schedule one cancellable follow-up move
            // after macOS completes the ~0.4s Full-Screen exit transition.
            if !result.exitedFullScreenPIDs.isEmpty, currentMigrationEpoch() == epoch {
                let followUpApps = claimed.filter { result.exitedFullScreenPIDs.contains($0.pid) }
                migrationQueue.asyncAfter(deadline: .now() + 0.5) {
                    guard currentMigrationEpoch() == epoch else { return }
                    _ = performMigration(
                        physBounds: physBounds,
                        targets: targets,
                        apps: followUpApps,
                        physicalID: physicalID,
                        preferredPaneIndex: preferredPaneIndex,
                        expectedEpoch: epoch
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
        preferredPaneIndex: Int?,
        expectedEpoch: UInt64
    ) -> MigrationResult {
        var moved = 0
        var exitedFullScreenPIDs = Set<pid_t>()

        for app in apps {
            guard currentMigrationEpoch() == expectedEpoch else { break }
            let axApp = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(axApp, 0.2)

            var rawWindows: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows) == .success,
                  let windows = rawWindows as? [AXUIElement] else { continue }

            for window in windows {
                guard currentMigrationEpoch() == expectedEpoch else { break }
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
                    guard currentMigrationEpoch() == expectedEpoch else { break }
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

                guard currentMigrationEpoch() == expectedEpoch else { break }
                if newSize != size { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal) }
                let err = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
                if newSize != size { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal) }

                // Verify the window actually left the parked physical display using its live measured size;
                // if WindowServer pinned it to P's Space, verify focus on this exact window and invoke
                // "Window -> Move to <Display>".
                var relocated = false
                if err == .success, let afterPos = pointAttr(window) {
                    let afterSize = sizeAttr(window) ?? newSize
                    let afterRect = CGRect(origin: afterPos, size: afterSize)
                    if !isWindowOnPhysical(afterRect, physicalBounds: physBounds) {
                        relocated = true
                    }
                }
                if !relocated && currentMigrationEpoch() == expectedEpoch {
                    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    if let focused = attr(axApp, kAXFocusedWindowAttribute),
                       CFGetTypeID(focused) == AXUIElementGetTypeID(),
                       CFEqual(focused, window),
                       triggerMoveToDisplayMenu(axApp: axApp, expectedWindow: window, displayName: target.name, expectedEpoch: expectedEpoch),
                       let afterMenuPos = pointAttr(window) {
                        let afterSize = sizeAttr(window) ?? newSize
                        if !isWindowOnPhysical(CGRect(origin: afterMenuPos, size: afterSize), physicalBounds: physBounds) {
                            relocated = true
                        }
                    }
                }

                if relocated {
                    if preferredPaneIndex != nil && currentMigrationEpoch() == expectedEpoch {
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

    /// Searches the app's `Window` menu for macOS's native `Move to <displayName>` item and triggers it
    /// only after re-verifying cancellation epoch and focused window identity.
    private static func triggerMoveToDisplayMenu(
        axApp: AXUIElement,
        expectedWindow: AXUIElement,
        displayName: String,
        expectedEpoch: UInt64
    ) -> Bool {
        guard currentMigrationEpoch() == expectedEpoch else { return false }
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
                    guard currentMigrationEpoch() == expectedEpoch,
                          let focused = attr(axApp, kAXFocusedWindowAttribute),
                          CFGetTypeID(focused) == AXUIElementGetTypeID(),
                          CFEqual(focused, expectedWindow) else {
                        return false
                    }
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

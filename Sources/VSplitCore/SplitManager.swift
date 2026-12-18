import AppKit
import Combine
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// Metadata for an active split session.
public struct ActiveSplitInfo: Equatable, Sendable {
    public let physical: PhysicalDisplay
    public let layout: SplitLayout
    public let panes: [SplitPaneSpec]
    public let virtualDisplayIDs: [CGDirectDisplayID]
    public let startedAt: Date

    public init(
        physical: PhysicalDisplay,
        layout: SplitLayout,
        panes: [SplitPaneSpec],
        virtualDisplayIDs: [CGDirectDisplayID],
        startedAt: Date
    ) {
        self.physical = physical
        self.layout = layout
        self.panes = panes
        self.virtualDisplayIDs = virtualDisplayIDs
        self.startedAt = startedAt
    }
}

/// High-level lifecycle state of VSplit.
public enum SplitState: Equatable, Sendable {
    case inactive
    case activating(displayUUID: String, displayName: String, layout: SplitLayout)
    case active(ActiveSplitInfo)
    case standby(displayUUID: String, displayName: String, layout: SplitLayout)
    case needsScreenRecording
    case error(String)

    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    public var isActivating: Bool {
        if case .activating = self { return true }
        return false
    }

    public var activeInfo: ActiveSplitInfo? {
        if case .active(let info) = self { return info }
        return nil
    }
}

/// Weak wrapper passed to C CoreGraphics display callbacks so SplitManager has zero retain cycles.
private final class ReconfigCallbackBox {
    weak var manager: SplitManager?
    init(_ manager: SplitManager) { self.manager = manager }
}

/// Central coordinator managing physical display hot-plug, virtual display lifecycle, topology,
/// ScreenCaptureKit capture streams, zero-copy Metal presentation, cursor guarding, lock screen /
/// screen saver / Fast User Switching pausing, and sleep/wake recovery.
@MainActor
public final class SplitManager: ObservableObject {
    @Published public private(set) var physicalDisplays: [PhysicalDisplay] = []
    @Published public var selectedDisplayUUID: String?
    @Published public private(set) var state: SplitState = .inactive
    @Published public private(set) var stats: CompositorStats = .empty
    @Published public private(set) var hasScreenRecording: Bool = Permissions.hasScreenRecording
    @Published public private(set) var hasAccessibility: Bool = Permissions.hasAccessibility
    /// Names of user apps currently trapped behind CanvasWindow on the parked physical monitor when Accessibility isn't granted.
    @Published public private(set) var strandedWindowApps: [String] = []
    @Published public var config: VSplitConfig

    /// Optional factory provided by the UI layer to install a SwiftUI stats overlay on the CanvasWindow.
    public var overlayViewFactory: ((SplitManager) -> NSView)?

    /// Optional simulated physical display ID used only in CLI test/benchmark modes.
    public var simulatedPhysicalID: CGDirectDisplayID?

    private let virtualDisplays = VirtualDisplaySet()
    private let topology = DisplayTopology()
    private let cursorGuard = CursorGuard()
    private let cursorOverlay = CursorOverlayTracker()

    private var captures: [PaneCapture] = []
    private var compositor: MetalCompositor?
    private var canvasWindow: CanvasWindow?

    /// Tracks the target physical monitor during both `.activating` and `.active` so switching monitors or
    /// aborting mid-activation always restores the previous display's origin cleanly.
    private var trackedPhysicalID: CGDirectDisplayID?
    private var trackedPhysicalUUID: String?

    private var generation: UInt64 = 0
    private var suppressReconfigUntil: Date = .distantPast
    private var reconfigDebounce: DispatchWorkItem?
    private var wakeWork: DispatchWorkItem?
    private var firstFrameWatchdog: DispatchWorkItem?
    private var captureRecoveryWork: DispatchWorkItem?
    private var pendingStoppedPanes: Set<Int> = []
    private var lastCaptureErrorWindowStart: Date = .distantPast
    private var captureRetryCount = 0
    private static let maxCaptureRetries = 4

    // System pause states (lock screen, screen saver, Fast User Switching, system/display sleep).
    private var sleeping = false
    private var displayAsleep = false
    private var screenLocked = false
    private var screenSaverActive = false
    private var sessionInactive = false

    private var isSystemPaused: Bool {
        sleeping || displayAsleep || screenLocked || screenSaverActive || sessionInactive
    }

    private var reconfigRegistered = false
    private var callbackContext: UnsafeMutableRawPointer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []
    private var permissionTimer: Timer?
    private var activeMonitorTimer: Timer?
    private var lastMissionControlActive = false
    private var lastStallRecoveryAt: Date = .distantPast
    private var isShutDown = false

    /// Offline preview-only initializer for SwiftUI previews and README screenshot generation.
    /// Does not register system callbacks, read disk config, or query hardware displays.
    public init(
        previewDisplays: [PhysicalDisplay],
        selectedUUID: String?,
        state: SplitState,
        stats: CompositorStats,
        config: VSplitConfig = VSplitConfig(),
        hasScreenRecording: Bool = true,
        hasAccessibility: Bool = true
    ) {
        self.config = config
        self.isShutDown = true
        self.physicalDisplays = previewDisplays
        self.selectedDisplayUUID = selectedUUID ?? previewDisplays.first?.uuid
        self.state = state
        self.stats = stats
        self.hasScreenRecording = hasScreenRecording
        self.hasAccessibility = hasAccessibility
    }

    public init(config: VSplitConfig = VSplitConfig.load()) {
        self.config = config
        self.cursorGuard.enabled = config.cursorGuardEnabled
        self.cursorGuard.onWarp = { [weak self] warpedPoint in
            self?.cursorOverlay.refreshPosition(explicitCGPoint: warpedPoint)
        }
        refreshDisplays()
        registerSystemObservers()
        updatePermissionWatcher()
    }

    deinit {
        if reconfigRegistered, let ctx = callbackContext {
            CGDisplayRemoveReconfigurationCallback(Self.displayReconfigCallback, ctx)
            Unmanaged<ReconfigCallbackBox>.fromOpaque(ctx).release()
        }
    }

    /// Releases all system observers, timers, and virtual displays cleanly on app termination.
    public func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        reconfigDebounce?.cancel()
        wakeWork?.cancel()
        firstFrameWatchdog?.cancel()
        captureRecoveryWork?.cancel()
        captureRecoveryWork = nil
        pendingStoppedPanes.removeAll()
        permissionTimer?.invalidate()
        permissionTimer = nil
        activeMonitorTimer?.invalidate()
        activeMonitorTimer = nil

        let wnc = NSWorkspace.shared.notificationCenter
        for o in workspaceObservers { wnc.removeObserver(o) }
        workspaceObservers.removeAll()

        let dnc = DistributedNotificationCenter.default()
        for o in distributedObservers { dnc.removeObserver(o) }
        distributedObservers.removeAll()

        let anc = NotificationCenter.default
        for o in appObservers { anc.removeObserver(o) }
        appObservers.removeAll()

        if reconfigRegistered, let ctx = callbackContext {
            CGDisplayRemoveReconfigurationCallback(Self.displayReconfigCallback, ctx)
            Unmanaged<ReconfigCallbackBox>.fromOpaque(ctx).release()
            callbackContext = nil
            reconfigRegistered = false
        }

        deactivate(restoreOrigin: true, clearStandby: true)
    }

    // MARK: - Public Controls

    public var selectedDisplay: PhysicalDisplay? {
        if let uuid = selectedDisplayUUID,
           let match = physicalDisplays.first(where: { $0.uuid == uuid }) {
            return match
        }
        return physicalDisplays.first
    }

    /// Refreshes connected physical displays and permission state.
    public func refreshDisplays() {
        guard !isShutDown else { return }
        hasScreenRecording = Permissions.hasScreenRecording
        hasAccessibility = Permissions.hasAccessibility
        updatePermissionWatcher()
        let list = DisplayEnumerator.physicalDisplays(includingSimulated: simulatedPhysicalID)
        physicalDisplays = list
        if selectedDisplayUUID == nil || !list.contains(where: { $0.uuid == selectedDisplayUUID }) {
            selectedDisplayUUID = list.first?.uuid
        }
    }

    /// Evaluates auto-split rules on app launch or display plug-in.
    public func evaluateAutoSplit() {
        refreshDisplays()
        guard !state.isActive, !state.isActivating, !isSystemPaused else { return }

        if case .standby(let uuid, _, let layout) = state,
           let match = physicalDisplays.first(where: { $0.uuid == uuid }) {
            Log.info("auto-split: standby monitor '\(match.name)' reconnected; restoring \(layout.shortTitle)")
            activate(display: match, layout: layout, saveProfile: false)
            return
        }

        for display in physicalDisplays {
            if let profile = config.profiles[display.uuid] {
                if profile.autoSplit && profile.layout.isSplit {
                    Log.info("auto-split: matched saved profile for '\(display.name)' -> \(profile.layout.shortTitle)")
                    activate(display: display, layout: profile.layout, saveProfile: false)
                    return
                }
            } else if config.autoSplitNewUltrawides && display.isUltrawide {
                Log.info("auto-split: detected new ultrawide '\(display.name)' (\(display.resolutionSummary)) -> \(config.defaultUltrawideLayout.shortTitle)")
                activate(display: display, layout: config.defaultUltrawideLayout, saveProfile: true)
                return
            }
        }
    }

    /// Toggles split mode on or off for the selected (or specified) physical display.
    public func toggleSplit(for display: PhysicalDisplay? = nil) {
        if state.isActive || state.isActivating {
            deactivate(restoreOrigin: true, clearStandby: true)
        } else if let target = display ?? selectedDisplay {
            let preferred = savedLayout(for: target)
            let layout = preferred.isSplit ? preferred : .even2
            activate(display: target, layout: layout, saveProfile: true)
        }
    }

    /// Applies a layout (including `.single` to disable split) to a physical display.
    public func applyLayout(_ layout: SplitLayout, to display: PhysicalDisplay? = nil) {
        guard let target = display ?? selectedDisplay else { return }
        selectedDisplayUUID = target.uuid
        if !layout.isSplit {
            var profile = config.profiles[target.uuid] ?? DisplayProfile(displayName: target.name, autoSplit: false, layout: .single)
            profile.displayName = target.name
            profile.autoSplit = false
            profile.layout = .single
            config.profiles[target.uuid] = profile
            config.save()
            // Only tear down an active split if it belongs to this monitor.
            if trackedPhysicalUUID == target.uuid || state.activeInfo?.physical.uuid == target.uuid {
                deactivate(restoreOrigin: true, clearStandby: true)
            }
            return
        }
        activate(display: target, layout: layout, saveProfile: true)
    }

    /// Activates virtual-display splitting on `display` with `layout`.
    /// Pass `force: true` when recovering from dead virtual displays or display mode changes.
    /// Pass `modeChanged: true` when the user intentionally changed the physical monitor's resolution/refresh rate.
    public func activate(
        display: PhysicalDisplay,
        layout: SplitLayout,
        saveProfile: Bool = true,
        force: Bool = false,
        modeChanged: Bool = false
    ) {
        guard layout.isSplit else {
            deactivate(restoreOrigin: true, clearStandby: true)
            return
        }

        hasScreenRecording = Permissions.hasScreenRecording
        if !hasScreenRecording {
            Log.warn("activate: Screen Recording permission not granted")
            Permissions.requestScreenRecording()
            updatePermissionWatcher()
            state = .needsScreenRecording
            return
        }

        // Skip redundant rebuild only when geometry, native panel cap, refresh rate, and layout all match and `force == false`.
        if !force, case .active(let info) = state,
           info.physical.displayID == display.displayID,
           info.physical.pixelWidth == display.pixelWidth,
           info.physical.pixelHeight == display.pixelHeight,
           info.physical.nativePixelWidth == display.nativePixelWidth,
           info.physical.nativePixelHeight == display.nativePixelHeight,
           info.physical.pointWidth == display.pointWidth,
           info.physical.pointHeight == display.pointHeight,
           info.physical.backingScale == display.backingScale,
           abs(info.physical.refreshRate - display.refreshRate) < 1.0,
           info.layout == layout {
            Log.info("activate: already active on '\(display.name)' with \(layout.shortTitle)")
            return
        }

        let targetCanvasPxW = config.matchNativePanelPixels
            ? min(display.pixelWidth, display.nativePixelWidth)
            : display.pixelWidth
        let targetCanvasPxH = config.matchNativePanelPixels
            ? min(display.pixelHeight, display.nativePixelHeight)
            : display.pixelHeight

        // Validate layout feasibility BEFORE tearing down any existing session or persisting the profile.
        let specs = SplitPlanner.plan(
            pointWidth: display.pointWidth,
            pointHeight: display.pointHeight,
            canvasPixelWidth: targetCanvasPxW,
            canvasPixelHeight: targetCanvasPxH,
            scale: display.backingScale,
            refreshRate: display.refreshRate,
            physicalSizeMM: display.sizeInMillimeters,
            layout: layout
        )
        guard specs.count >= 2 else {
            state = .error("Display \(display.name) is too small for \(layout.shortTitle).")
            return
        }

        // If switching to a DIFFERENT physical display while one is already split, restore the previous display first.
        if let prevID = trackedPhysicalID, let prevUUID = trackedPhysicalUUID, prevUUID != display.uuid {
            Log.info("activate: switching target monitor from \(prevID) to \(display.displayID); restoring previous monitor first")
            stopCaptureAndCanvas()
            virtualDisplays.destroyAll()
            topology.restorePhysicalOrigin(displayID: prevID)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
        }

        if saveProfile {
            config.profiles[display.uuid] = DisplayProfile(
                displayName: display.name,
                autoSplit: true,
                layout: layout
            )
            config.save()
        }

        // Evacuate pre-existing Spaces/Full-Screen apps from `display` onto V0 when transitioning from unsplit -> split.
        let shouldEvacuateSpaces = (trackedPhysicalUUID != display.uuid && simulatedPhysicalID != display.displayID)

        generation &+= 1
        let gen = generation
        captureRetryCount = 0
        trackedPhysicalID = display.displayID
        trackedPhysicalUUID = display.uuid
        state = .activating(displayUUID: display.uuid, displayName: display.name, layout: layout)
        Log.info("activating \(layout.shortTitle) on '\(display.name)' (id=\(display.displayID) \(display.resolutionSummary))")

        stopCaptureAndCanvas()

        // Snapshot the physical monitor's full mode BEFORE creating virtual displays so we can detect and
        // repair any macOS auto-mirroring or mode downgrade (e.g. when creating 3 virtual displays).
        topology.capturePhysicalModeIfNeeded(for: display, updateExisting: modeChanged)

        // Ensure WindowServer is awake while reconfiguring displays, and release the assertion promptly.
        var wakeID: IOPMAssertionID = 0
        if IOPMAssertionDeclareUserActivity("VSplit: configure displays" as CFString, kIOPMUserActiveLocal, &wakeID) == kIOReturnSuccess,
           wakeID != 0 {
            IOPMAssertionRelease(wakeID)
        }

        suppressReconfigUntil = Date().addingTimeInterval(2.5)

        let physCS = CGDisplayCopyColorSpace(display.displayID)
        let useWideGamut = config.tenBitColor || physCS.isWideGamutRGB

        guard let created = virtualDisplays.create(
            specs: specs,
            wideGamut: useWideGamut,
            onTerminated: { [weak self] terminatedID in
                Task { @MainActor [weak self] in
                    self?.handleVirtualDisplayTerminated(terminatedID, expectedGen: gen)
                }
            }
        ) else {
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            state = .error("Could not create virtual displays.")
            return
        }

        virtualDisplays.waitUntilReady(minDelay: 0.25, timeout: 4.0) { [weak self] in
            Task { @MainActor [weak self] in
                self?.finishActivation(
                    display: display,
                    layout: layout,
                    specs: specs,
                    virtuals: created,
                    shouldEvacuateSpaces: shouldEvacuateSpaces,
                    gen: gen
                )
            }
        }
    }

    /// Cleanly tears down capture, canvas, virtual displays, and restores the physical display's pre-split origin.
    public func deactivate(restoreOrigin: Bool = true, clearStandby: Bool = true) {
        let prevPhysicalID = state.activeInfo?.physical.displayID ?? trackedPhysicalID
        generation &+= 1
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        captureRetryCount = 0
        suppressReconfigUntil = Date().addingTimeInterval(1.5)

        stopCaptureAndCanvas()
        // Destroy virtual displays BEFORE restoring the physical monitor's origin so WindowServer doesn't collide
        // the physical display with V0 at (0, 0).
        virtualDisplays.destroyAll()
        if restoreOrigin, let pid = prevPhysicalID {
            topology.restorePhysicalOrigin(displayID: pid)
        }
        trackedPhysicalID = nil
        trackedPhysicalUUID = nil
        strandedWindowApps = []
        stats = .empty

        if clearStandby {
            state = .inactive
        }
        Log.info("split deactivated (restoreOrigin=\(restoreOrigin))")
        if !isShutDown {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.refreshDisplays()
            }
        }
    }

    /// Moves any application windows off the parked physical monitor onto their matching virtual panes.
    public func gatherWindows() {
        guard case .active(let info) = state else { return }
        WindowGather.migrateWindowsAsync(fromPhysical: info.physical.displayID, into: virtualDisplays.displays)
    }

    /// One-click recovery (also bound to ⌃⌥⇧R): re-applies the active split arrangement, restores full physical
    /// display mode if shifted, re-syncs the canvas window & cursor trackers, rescues any stranded app windows,
    /// optionally restarts ScreenCaptureKit streams, and flashes the active seams briefly.
    public func realignDisplays(restartCapture: Bool = false) {
        guard !isSystemPaused, case .active(let info) = state else { return }
        let vds = virtualDisplays.displays
        guard !vds.isEmpty else { return }
        Log.info("realign: re-enforcing topology and canvas for '\(info.physical.name)' (restartCapture=\(restartCapture))")
        suppressReconfigUntil = Date().addingTimeInterval(1.5)
        for vd in vds { vd.selectBestMode() }
        topology.applySplitArrangement(physical: info.physical, virtuals: vds)
        if restartCapture {
            captureRetryCount = 0
            restartPipelineForActiveSession(info)
        } else {
            canvasWindow?.syncToPhysicalScreen()
            cursorGuard.refreshBounds()
            cursorOverlay.refreshBounds()
            compositor?.forceRedraw()
            compositor?.triggerSeamFlash()
        }
        cursorGuard.rescueIfOnPhysical(initialActivation: false)
        if Permissions.hasAccessibility {
            WindowGather.migrateWindowsAsync(fromPhysical: info.physical.displayID, into: vds)
        }
    }

    public func setAutoSplit(_ enabled: Bool, for display: PhysicalDisplay) {
        var profile = config.profiles[display.uuid] ?? DisplayProfile(
            displayName: display.name,
            autoSplit: enabled,
            layout: .even2
        )
        profile.displayName = display.name
        profile.autoSplit = enabled
        config.profiles[display.uuid] = profile
        config.save()
    }

    public func savedLayout(for display: PhysicalDisplay) -> SplitLayout {
        config.profiles[display.uuid]?.layout ?? config.defaultUltrawideLayout
    }

    public func isAutoSplitEnabled(for display: PhysicalDisplay) -> Bool {
        if let profile = config.profiles[display.uuid] {
            return profile.autoSplit
        }
        return config.autoSplitNewUltrawides && display.isUltrawide
    }

    /// Active parked physical display ID, if any (used by UI to avoid placing Settings behind CanvasWindow).
    public var parkedPhysicalDisplayID: CGDirectDisplayID? {
        state.activeInfo?.physical.displayID
    }

    // MARK: - Live Config Updates

    public func updateConfig(_ mutate: (inout VSplitConfig) -> Void) {
        let old = config
        mutate(&config)
        config.save()

        cursorGuard.enabled = config.cursorGuardEnabled
        if old.displaySyncEnabled != config.displaySyncEnabled {
            compositor?.setDisplaySyncEnabled(config.displaySyncEnabled)
        }
        if old.showSeamDivider != config.showSeamDivider {
            compositor?.setShowSeamDivider(config.showSeamDivider)
        }
        if old.showStatsOverlay != config.showStatsOverlay {
            updateCanvasOverlayAttachment()
        }
        if (old.matchNativePanelPixels != config.matchNativePanelPixels
            || old.tenBitColor != config.tenBitColor),
           case .active(let info) = state, !isSystemPaused {
            // Rebuilding virtual displays ensures native pixel cap and wide-gamut Display P3 primaries update cleanly.
            activate(display: info.physical, layout: info.layout, saveProfile: false, force: true)
        } else if (old.lowLatencyCursor != config.lowLatencyCursor
            || old.directColorScanout != config.directColorScanout),
           case .active(let info) = state, !isSystemPaused {
            restartPipelineForActiveSession(info)
        }
    }

    public func toggleStatsOverlay() {
        updateConfig { $0.showStatsOverlay.toggle() }
    }

    // MARK: - Activation Completion

    private func finishActivation(
        display: PhysicalDisplay,
        layout: SplitLayout,
        specs: [SplitPaneSpec],
        virtuals: [VirtualDisplay],
        shouldEvacuateSpaces: Bool,
        gen: UInt64
    ) {
        guard gen == generation else { return }

        guard CGDisplayIsOnline(display.displayID) != 0 else {
            Log.warn("finishActivation: physical display \(display.displayID) vanished during startup")
            virtualDisplays.destroyAll()
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            state = .standby(displayUUID: display.uuid, displayName: display.name, layout: layout)
            return
        }

        for vd in virtuals {
            vd.selectBestMode()
        }

        // Stage 1 (initial split only): briefly mirror physical onto V0 so macOS WindowServer natively evacuates
        // ALL pre-existing Desktop Spaces, Full-Screen app Spaces, and open windows off the parked physical monitor.
        if shouldEvacuateSpaces, let primaryVirtual = virtuals.first {
            suppressReconfigUntil = Date().addingTimeInterval(2.5)
            if topology.beginSpaceEvacuation(physical: display, onto: primaryVirtual) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.completeActivationAfterEvacuation(
                            display: display,
                            layout: layout,
                            specs: specs,
                            virtuals: virtuals,
                            gen: gen
                        )
                    }
                }
                return
            }
        }

        completeActivationAfterEvacuation(
            display: display,
            layout: layout,
            specs: specs,
            virtuals: virtuals,
            gen: gen
        )
    }

    private func completeActivationAfterEvacuation(
        display: PhysicalDisplay,
        layout: SplitLayout,
        specs: [SplitPaneSpec],
        virtuals: [VirtualDisplay],
        gen: UInt64
    ) {
        guard gen == generation else { return }

        guard CGDisplayIsOnline(display.displayID) != 0 else {
            Log.warn("completeActivation: physical display \(display.displayID) vanished during startup")
            virtualDisplays.destroyAll()
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            state = .standby(displayUUID: display.uuid, displayName: display.name, layout: layout)
            return
        }

        suppressReconfigUntil = Date().addingTimeInterval(2.0)
        guard topology.applySplitArrangement(physical: display, virtuals: virtuals) else {
            Log.error("finishActivation: topology arrangement failed; rolling back cleanly")
            virtualDisplays.destroyAll()
            topology.restorePhysicalOrigin(displayID: display.displayID)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            state = .error("Could not arrange displays for \(display.name).")
            return
        }

        // Re-assert virtual display modes in case Space-evacuation mirroring nudged V0's mode.
        for vd in virtuals {
            vd.selectBestMode()
        }

        let info = ActiveSplitInfo(
            physical: display,
            layout: layout,
            panes: specs,
            virtualDisplayIDs: virtuals.map(\.displayID),
            startedAt: Date()
        )

        guard startCaptureAndCanvas(info: info, virtuals: virtuals, gen: gen) else {
            virtualDisplays.destroyAll()
            topology.restorePhysicalOrigin(displayID: display.displayID)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            state = .error("Failed to initialize Metal compositor.")
            return
        }

        state = .active(info)
        cursorGuard.start(physicalID: display.displayID, virtualIDs: info.virtualDisplayIDs)
        startActiveMonitorTimer(gen: gen)

        if config.gatherWindowsOnActivate && Permissions.hasAccessibility {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.generation == gen else { return }
                self.gatherWindows()
            }
            // Second pass catches slow apps (e.g. Electron/Chrome) finishing window relocation after topology change.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, self.generation == gen else { return }
                self.gatherWindows()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.generation == gen, !self.isSystemPaused else { return }
            self.verifyAndRepairVirtualOrder(expectedGen: gen, reason: "post-activation 0.35s")
            self.canvasWindow?.syncToPhysicalScreen()
            self.cursorGuard.rescueIfOnPhysical(initialActivation: true)
        }

        // Second check at +1.1s catches WindowServer asynchronously restoring a stale cached clamshell order.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            guard let self, self.generation == gen, !self.isSystemPaused else { return }
            self.verifyAndRepairVirtualOrder(expectedGen: gen, reason: "post-activation 1.1s")
        }

        Log.info("split active: '\(display.name)' -> \(specs.count) virtual display(s) \(info.virtualDisplayIDs)")
    }

    /// Checks that virtual displays are genuinely ordered left-to-right (`VSplit Left` | `VSplit Right` [| ...])
    /// and re-applies the topology if WindowServer swapped them (e.g., on MacBook lid close in clamshell mode).
    private func verifyAndRepairVirtualOrder(expectedGen: UInt64? = nil, reason: String) {
        if let expectedGen, expectedGen != generation { return }
        guard !isSystemPaused, case .active(let info) = state else { return }
        let vds = virtualDisplays.displays
        guard vds.count >= 2 else { return }
        let expectedSize = CGSize(width: info.physical.pointWidth, height: info.physical.pointHeight)
        guard !topology.areVirtualsOrderedCorrectly(
            virtuals: vds,
            physicalID: info.physical.displayID,
            expectedPhysicalSize: expectedSize
        ) else {
            return
        }
        Log.warn("topology: virtual displays out of order or physical mode shifted (\(reason)); repairing arrangement")
        suppressReconfigUntil = Date().addingTimeInterval(1.5)
        topology.applySplitArrangement(physical: info.physical, virtuals: vds)
        canvasWindow?.syncToPhysicalScreen()
        cursorGuard.refreshBounds()
        cursorOverlay.refreshBounds()
        cursorGuard.rescueIfOnPhysical(initialActivation: false)
    }

    private func startCaptureAndCanvas(
        info: ActiveSplitInfo,
        virtuals: [VirtualDisplay],
        gen: UInt64
    ) -> Bool {
        let display = info.physical
        let physColorSpace = CGDisplayCopyColorSpace(display.displayID)
        let canonicalName: CFString = (config.tenBitColor || physColorSpace.isWideGamutRGB)
            ? CGColorSpace.displayP3
            : CGColorSpace.sRGB
        let layerColorSpace: CGColorSpace?
        if config.directColorScanout {
            // Direct-to-Display fast path: tag CAMetalLayer with the monitor's exact ICC color space so
            // WindowServer skips full-screen color-matching shaders.
            layerColorSpace = physColorSpace
        } else {
            // Color-matched mode: tag CAMetalLayer with the exact canonical color space that ScreenCaptureKit outputs
            // (`canonicalName`), so WindowServer converts accurately to the monitor's calibrated ICC profile.
            layerColorSpace = CGColorSpace(name: canonicalName)
        }

        let canvasW = info.panes.map { $0.canvasRectPx.maxX }.max() ?? CGFloat(display.pixelWidth)
        let canvasH = info.panes.map { $0.canvasRectPx.maxY }.max() ?? CGFloat(display.pixelHeight)

        guard let comp = MetalCompositor(
            physicalDisplayID: display.displayID,
            canvasSizePx: CGSize(width: canvasW, height: canvasH),
            paneRectsPx: info.panes.map(\.canvasRectPx),
            refreshRate: display.refreshRate,
            colorSpace: layerColorSpace,
            displaySyncEnabled: config.displaySyncEnabled,
            tenBit: config.tenBitColor,
            showSeamDivider: config.showSeamDivider
        ) else {
            return false
        }

        comp.onStats = { [weak self] newStats in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                if self.stats != newStats {
                    self.stats = newStats
                }
            }
        }
        comp.onFirstFrame = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                self.firstFrameWatchdog?.cancel()
                self.firstFrameWatchdog = nil
                self.captureRetryCount = 0
                self.compositor?.triggerSeamFlash()
            }
        }
        comp.onPipelineStall = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, !self.isSystemPaused else { return }
                guard Date().timeIntervalSince(self.lastStallRecoveryAt) > 5.0 else { return }
                self.lastStallRecoveryAt = Date()
                Log.warn("compositor reported repeated drawable timeouts; auto-recovering canvas and capture pipeline")
                self.realignDisplays(restartCapture: true)
            }
        }
        self.compositor = comp

        let window = CanvasWindow(physicalDisplayID: display.displayID, compositor: comp)
        self.canvasWindow = window
        updateCanvasOverlayAttachment()
        window.syncToPhysicalScreen()
        comp.clearToBlack()

        // First-frame watchdog: prevents ever trapping a clamshell user behind a blank CanvasWindow if SCK fails.
        firstFrameWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, !self.isSystemPaused,
                      case .active(let active) = self.state else { return }
                Log.error("watchdog: no frames received within 7s on '\(active.physical.name)'; deactivating to prevent blackout")
                self.deactivate(restoreOrigin: true, clearStandby: true)
                self.state = .error("Screen capture produced no frames. Check Screen Recording permission in System Settings and restart VSplit.")
            }
        }
        firstFrameWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.0, execute: watchdog)

        // Start zero-latency Metal cursor tracker when enabled (captures run with showsCursor = false).
        if config.lowLatencyCursor {
            cursorOverlay.onShapeChange = { [weak comp] snap in
                comp?.updateCursorShape(snap)
            }
            cursorOverlay.onPositionChange = { [weak comp] proj in
                comp?.updateCursorPosition(proj)
            }
            cursorOverlay.start(virtualIDs: info.virtualDisplayIDs, paneRectsPx: info.panes.map(\.canvasRectPx))
        } else {
            cursorOverlay.stop()
        }

        var streams: [PaneCapture] = []
        for vd in virtuals {
            let cap = makePaneCapture(vd: vd, comp: comp, canonicalName: canonicalName, gen: gen)
            cap.start()
            streams.append(cap)
        }
        self.captures = streams
        return true
    }

    private func makePaneCapture(
        vd: VirtualDisplay,
        comp: MetalCompositor,
        canonicalName: CFString,
        gen: UInt64
    ) -> PaneCapture {
        let cap = PaneCapture(
            paneIndex: vd.spec.index,
            displayID: vd.displayID,
            pixelWidth: vd.spec.captureWidth,
            pixelHeight: vd.spec.captureHeight,
            refreshRate: vd.spec.refreshRate,
            tenBit: config.tenBitColor,
            showsCursor: !config.lowLatencyCursor,
            colorSpaceName: canonicalName
        )
        cap.onFrame = { [weak comp] index, pb, capturedSec in
            comp?.submitFrame(paneIndex: index, pixelBuffer: pb, capturedSec: capturedSec)
        }
        cap.onPermissionDenied = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                Log.warn("Screen Recording denied during capture; deactivating")
                self.deactivate(restoreOrigin: true, clearStandby: true)
                self.hasScreenRecording = false
                self.updatePermissionWatcher()
                self.state = .needsScreenRecording
            }
        }
        cap.onStopped = { [weak self] paneIndex, err in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, !self.isSystemPaused else { return }
                Log.warn("pane[\(paneIndex)] capture stopped (\(err?.localizedDescription ?? "timeout")); scheduling surgical recovery")
                self.scheduleCaptureRecovery(paneIndex: paneIndex, expectedGen: gen)
            }
        }
        return cap
    }

    private func updateCanvasOverlayAttachment() {
        guard let window = canvasWindow else { return }
        if config.showStatsOverlay, let overlay = overlayViewFactory?(self) {
            window.setOverlayView(overlay)
        } else {
            // Detach completely when unused so Direct-to-Display scanout stays optimal.
            window.setOverlayView(nil)
        }
    }

    private func stopCaptureAndCanvas() {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        captureRecoveryWork?.cancel()
        captureRecoveryWork = nil
        pendingStoppedPanes.removeAll()
        activeMonitorTimer?.invalidate()
        activeMonitorTimer = nil
        lastMissionControlActive = false
        cursorGuard.stop()
        cursorOverlay.stop()
        for cap in captures { cap.stop() }
        captures.removeAll()
        compositor?.stop()
        compositor = nil
        canvasWindow?.orderOut(nil)
        canvasWindow?.close()
        canvasWindow = nil
    }

    private func restartPipelineForActiveSession(_ info: ActiveSplitInfo) {
        let gen = generation
        stopCaptureAndCanvas()
        guard !virtualDisplays.displays.isEmpty else { return }
        if startCaptureAndCanvas(info: info, virtuals: virtualDisplays.displays, gen: gen) {
            cursorGuard.start(physicalID: info.physical.displayID, virtualIDs: info.virtualDisplayIDs)
            startActiveMonitorTimer(gen: gen)
        }
    }

    // MARK: - Continuous Stranded-Window & Mission Control Guard

    private func startActiveMonitorTimer(gen: UInt64) {
        activeMonitorTimer?.invalidate()
        lastMissionControlActive = false
        let t = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.runActiveMonitorTick(expectedGen: gen)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        activeMonitorTimer = t
    }

    private func runActiveMonitorTick(expectedGen: UInt64) {
        guard generation == expectedGen, !isSystemPaused, case .active(let info) = state else { return }
        let audit = WindowGather.auditPhysicalDisplay(info.physical.displayID)

        // Pace Metal smoothly to VSync while Mission Control / App Exposé is active so non-VSync immediate
        // presents never contend with Dock's Space-transition compositor animations.
        compositor?.setTransientVSync(audit.missionControlActive)
        if lastMissionControlActive && !audit.missionControlActive {
            canvasWindow?.syncToPhysicalScreen()
            cursorGuard.refreshBounds()
            cursorOverlay.refreshBounds()
            compositor?.forceRedraw()
        }
        lastMissionControlActive = audit.missionControlActive

        // Don't move windows mid-Mission-Control animation; rescue them as soon as Mission Control exits.
        guard !audit.missionControlActive else { return }

        if audit.strandedApps.isEmpty {
            if !strandedWindowApps.isEmpty { strandedWindowApps = [] }
            return
        }

        if Permissions.hasAccessibility {
            if !strandedWindowApps.isEmpty { strandedWindowApps = [] }
            let pids = Set(audit.strandedApps.map(\.pid))
            let paneIdx = preferredPaneIndexUnderCursor(virtualIDs: info.virtualDisplayIDs)
            WindowGather.migrateWindowsAsync(
                fromPhysical: info.physical.displayID,
                into: virtualDisplays.displays,
                onlyPIDs: pids,
                preferredPaneIndex: paneIdx
            )
        } else {
            let names = audit.strandedApps.map(\.name)
            if strandedWindowApps != names {
                strandedWindowApps = names
            }
        }
    }

    /// Returns the index of the virtual pane currently containing the mouse pointer (defaults to 0).
    private func preferredPaneIndexUnderCursor(virtualIDs: [CGDirectDisplayID]) -> Int {
        guard !virtualIDs.isEmpty else { return 0 }
        let cocoa = NSEvent.mouseLocation
        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        let cg = CGPoint(x: cocoa.x, y: primaryH - cocoa.y)
        for (idx, vid) in virtualIDs.enumerated() {
            if CGDisplayBounds(vid).contains(cg) {
                return idx
            }
        }
        return 0
    }

    private func rescueActivatedOrLaunchedApp(pid: pid_t) {
        guard !isSystemPaused, !lastMissionControlActive, case .active(let info) = state else { return }
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        if Permissions.hasAccessibility {
            let paneIdx = preferredPaneIndexUnderCursor(virtualIDs: info.virtualDisplayIDs)
            WindowGather.migrateWindowsAsync(
                fromPhysical: info.physical.displayID,
                into: virtualDisplays.displays,
                onlyPIDs: [pid],
                preferredPaneIndex: paneIdx
            )
        } else {
            let audit = WindowGather.auditPhysicalDisplay(info.physical.displayID)
            let names = audit.strandedApps.map(\.name)
            if strandedWindowApps != names {
                strandedWindowApps = names
            }
        }
    }

    /// Coalesces simultaneous multi-pane SCK stops into a single recovery wave and surgically restarts ONLY
    /// the stopped `PaneCapture`(s) in-place (~80 ms) with zero CanvasWindow/Metal flash.
    private func scheduleCaptureRecovery(paneIndex: Int, expectedGen: UInt64) {
        guard !isSystemPaused else { return }
        pendingStoppedPanes.insert(paneIndex)
        guard captureRecoveryWork == nil else { return }

        let now = Date()
        if now.timeIntervalSince(lastCaptureErrorWindowStart) > 15.0 {
            captureRetryCount = 0
            lastCaptureErrorWindowStart = now
        }
        captureRetryCount += 1
        if captureRetryCount > Self.maxCaptureRetries {
            pendingStoppedPanes.removeAll()
            Log.error("capture recovery exceeded \(Self.maxCaptureRetries) waves in 15s; deactivating cleanly")
            deactivate(restoreOrigin: true, clearStandby: true)
            state = .error("Screen capture stopped repeatedly. Re-enable split or check Screen Recording permission.")
            return
        }

        let delay: Double = captureRetryCount == 1 ? 0.08 : Double(captureRetryCount - 1) * 0.5
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.captureRecoveryWork = nil
                let stoppedIndices = self.pendingStoppedPanes
                self.pendingStoppedPanes.removeAll()
                guard self.generation == expectedGen, !self.isSystemPaused,
                      case .active(let info) = self.state else { return }
                guard CGDisplayIsOnline(info.physical.displayID) != 0 else {
                    self.handleTargetPhysicalUnplugged(info: info)
                    return
                }
                guard let comp = self.compositor else {
                    self.restartPipelineForActiveSession(info)
                    return
                }
                let physCS = CGDisplayCopyColorSpace(info.physical.displayID)
                let canonicalName: CFString = (self.config.tenBitColor || physCS.isWideGamutRGB)
                    ? CGColorSpace.displayP3
                    : CGColorSpace.sRGB
                let vds = self.virtualDisplays.displays
                var restarted = 0
                for idx in stoppedIndices.sorted() {
                    guard idx >= 0, idx < self.captures.count, idx < vds.count else { continue }
                    self.captures[idx].stop()
                    let replacement = self.makePaneCapture(vd: vds[idx], comp: comp, canonicalName: canonicalName, gen: expectedGen)
                    self.captures[idx] = replacement
                    replacement.start()
                    restarted += 1
                }
                Log.info("surgically recovered \(restarted) capture stream(s) \(stoppedIndices.sorted()) for '\(info.physical.name)' (wave \(self.captureRetryCount)/\(Self.maxCaptureRetries))")
            }
        }
        captureRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleVirtualDisplayTerminated(_ terminatedID: CGDirectDisplayID, expectedGen: UInt64) {
        guard generation == expectedGen, !isSystemPaused, case .active(let info) = state else { return }
        if CGDisplayIsOnline(info.physical.displayID) == 0 {
            handleTargetPhysicalUnplugged(info: info)
        } else {
            Log.warn("virtual display \(terminatedID) terminated unexpectedly while physical monitor online; reactivating")
            activate(display: info.physical, layout: info.layout, saveProfile: false, force: true)
        }
    }

    private func handleTargetPhysicalUnplugged(info: ActiveSplitInfo) {
        Log.info("target physical monitor '\(info.physical.name)' unplugged; tearing down virtual displays immediately")
        deactivate(restoreOrigin: false, clearStandby: false)
        state = .standby(
            displayUUID: info.physical.uuid,
            displayName: info.physical.name,
            layout: info.layout
        )
    }

    // MARK: - Display Hot-Plug, Lock Screen, Screen Saver, FUS & Sleep/Wake Observers

    private func registerSystemObservers() {
        let box = ReconfigCallbackBox(self)
        let ctx = Unmanaged.passRetained(box).toOpaque()
        callbackContext = ctx
        let err = CGDisplayRegisterReconfigurationCallback(Self.displayReconfigCallback, ctx)
        if err == .success {
            reconfigRegistered = true
        } else {
            Log.warn("failed to register CGDisplayReconfigurationCallback (\(err.rawValue))")
            Unmanaged<ReconfigCallbackBox>.fromOpaque(ctx).release()
            callbackContext = nil
        }

        let wnc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handlePauseEvent(.systemSleep) }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleResumeEvent(.systemWake) }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handlePauseEvent(.displaySleep) }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleResumeEvent(.displayWake) }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handlePauseEvent(.sessionResign) }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleResumeEvent(.sessionActive) }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier ?? 0
                guard pid != 0 else { return }
                Task { @MainActor [weak self] in
                    self?.rescueActivatedOrLaunchedApp(pid: pid)
                    // Second pass at +0.4s catches windows revealed only after a Space-switch animation finishes.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.rescueActivatedOrLaunchedApp(pid: pid)
                    }
                }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier ?? 0
                guard pid != 0 else { return }
                Task { @MainActor [weak self] in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        self?.rescueActivatedOrLaunchedApp(pid: pid)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) { [weak self] in
                        self?.rescueActivatedOrLaunchedApp(pid: pid)
                    }
                }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, case .active = self.state, !self.isSystemPaused else { return }
                    self.canvasWindow?.syncToPhysicalScreen()
                    self.cursorGuard.refreshBounds()
                    self.cursorOverlay.refreshBounds()
                    self.compositor?.forceRedraw()
                    if let front = NSWorkspace.shared.frontmostApplication {
                        self.rescueActivatedOrLaunchedApp(pid: front.processIdentifier)
                    }
                }
            }
        )

        let dnc = DistributedNotificationCenter.default()
        distributedObservers.append(
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handlePauseEvent(.screenLock) }
            }
        )
        distributedObservers.append(
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleResumeEvent(.screenUnlock) }
            }
        )
        distributedObservers.append(
            dnc.addObserver(forName: NSNotification.Name("com.apple.screensaver.didstart"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handlePauseEvent(.screenSaverStart) }
            }
        )
        distributedObservers.append(
            dnc.addObserver(forName: NSNotification.Name("com.apple.screensaver.didstop"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleResumeEvent(.screenSaverStop) }
            }
        )

        appObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, case .active = self.state, !self.isSystemPaused else { return }
                    self.canvasWindow?.syncToPhysicalScreen()
                    self.cursorGuard.refreshBounds()
                    self.cursorOverlay.refreshBounds()
                    if Date() >= self.suppressReconfigUntil {
                        self.verifyAndRepairVirtualOrder(reason: "screen parameters change")
                    }
                }
            }
        )
    }

    private nonisolated static let displayReconfigCallback: CGDisplayReconfigurationCallBack = { displayID, flags, userInfo in
        guard let userInfo else { return }
        guard !flags.contains(.beginConfigurationFlag) else { return }
        let box = Unmanaged<ReconfigCallbackBox>.fromOpaque(userInfo).takeUnretainedValue()
        Task { @MainActor in
            box.manager?.handleDisplayReconfiguration(displayID: displayID, flags: flags)
        }
    }

    private func handleDisplayReconfiguration(displayID: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        if case .active(let info) = state,
           displayID == info.physical.displayID,
           (flags.contains(.removeFlag) || CGDisplayIsOnline(info.physical.displayID) == 0) {
            handleTargetPhysicalUnplugged(info: info)
            return
        }

        if Date() < suppressReconfigUntil {
            if case .active = state, !isSystemPaused {
                canvasWindow?.syncToPhysicalScreen()
                cursorGuard.refreshBounds()
                cursorOverlay.refreshBounds()
            }
            return
        }

        let relevant: CGDisplayChangeSummaryFlags = [
            .addFlag, .removeFlag, .enabledFlag, .disabledFlag, .setModeFlag, .movedFlag
        ]
        guard !flags.isDisjoint(with: relevant) else { return }

        reconfigDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.processSettledDisplayChange()
            }
        }
        reconfigDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func processSettledDisplayChange() {
        refreshDisplays()
        guard !isSystemPaused else { return }

        if case .active(let info) = state {
            guard let updated = physicalDisplays.first(where: { $0.displayID == info.physical.displayID }) else {
                handleTargetPhysicalUnplugged(info: info)
                return
            }
            if updated.pixelWidth != info.physical.pixelWidth
                || updated.pixelHeight != info.physical.pixelHeight
                || updated.nativePixelWidth != info.physical.nativePixelWidth
                || updated.nativePixelHeight != info.physical.nativePixelHeight
                || updated.pointWidth != info.physical.pointWidth
                || updated.pointHeight != info.physical.pointHeight
                || updated.backingScale != info.physical.backingScale
                || abs(updated.refreshRate - info.physical.refreshRate) >= 1.5 {
                Log.info("physical monitor '\(updated.name)' mode changed (\(updated.resolutionSummary)); rebuilding split")
                activate(display: updated, layout: info.layout, saveProfile: false, force: true, modeChanged: true)
            } else {
                // Closing/opening the MacBook lid triggers a settled display change without changing the ultrawide's
                // resolution — verify virtual displays are still strictly left-to-right and repair immediately if swapped.
                verifyAndRepairVirtualOrder(reason: "settled display change")
                canvasWindow?.syncToPhysicalScreen()
                cursorGuard.refreshBounds()
                cursorOverlay.refreshBounds()
            }
            return
        }

        evaluateAutoSplit()
    }

    // MARK: - Pause / Resume (Sleep, Display Sleep, Lock Screen, Screen Saver, Fast User Switching)

    private enum PauseReason: String {
        case systemSleep = "system sleep"
        case displaySleep = "display sleep"
        case screenLock = "screen lock"
        case screenSaverStart = "screen saver"
        case sessionResign = "Fast User Switching"
    }

    private enum ResumeReason: String {
        case systemWake = "system wake"
        case displayWake = "display wake"
        case screenUnlock = "screen unlock"
        case screenSaverStop = "screen saver end"
        case sessionActive = "session active"
    }

    private func handlePauseEvent(_ reason: PauseReason) {
        switch reason {
        case .systemSleep: sleeping = true
        case .displaySleep: displayAsleep = true
        case .screenLock: screenLocked = true
        case .screenSaverStart: screenSaverActive = true
        case .sessionResign: sessionInactive = true
        }
        wakeWork?.cancel()
        firstFrameWatchdog?.cancel()

        guard case .active(let info) = state else { return }
        Log.info("pausing split for \(reason.rawValue)")

        // Stop capture streams, stop CursorGuard/CursorOverlay/monitor, and hide CanvasWindow so macOS Lock Screen,
        // Touch ID, Fast User Switching, and Screen Saver operate natively on the physical display with 0% GPU overhead.
        activeMonitorTimer?.invalidate()
        activeMonitorTimer = nil
        lastMissionControlActive = false
        cursorGuard.stop()
        cursorOverlay.stop()
        for cap in captures { cap.stop() }
        captures.removeAll()
        canvasWindow?.orderOut(nil)

        // During Lock Screen or Fast User Switching, temporarily promote the physical monitor to (0,0) if a
        // virtual display was primary so loginwindow displays the password prompt on the physical monitor.
        if reason == .screenLock || reason == .sessionResign {
            suppressReconfigUntil = Date().addingTimeInterval(2.0)
            topology.promotePhysicalForLockIfNeeded(
                physicalID: info.physical.displayID,
                virtuals: virtualDisplays.displays
            )
        }
    }

    private func handleResumeEvent(_ reason: ResumeReason) {
        switch reason {
        case .systemWake:
            sleeping = false
            displayAsleep = false
        case .displayWake:
            displayAsleep = false
        case .screenUnlock:
            screenLocked = false
            screenSaverActive = false
            displayAsleep = false
        case .screenSaverStop:
            screenSaverActive = false
        case .sessionActive:
            sessionInactive = false
        }

        guard !isSystemPaused else {
            Log.info("resume event (\(reason.rawValue)) received, still paused (sleep=\(sleeping) dispSleep=\(displayAsleep) lock=\(screenLocked) saver=\(screenSaverActive) fus=\(sessionInactive))")
            return
        }

        wakeWork?.cancel()
        let delay: Double = (reason == .systemWake || reason == .displayWake) ? 1.2 : 0.5
        scheduleResumeCheck(reason: reason.rawValue, delay: delay, retryIfMissing: (reason == .systemWake || reason == .displayWake))
    }

    private func scheduleResumeCheck(reason: String, delay: Double, retryIfMissing: Bool) {
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.recoverAfterResume(reason: reason, retryIfMissing: retryIfMissing)
            }
        }
        wakeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func recoverAfterResume(reason: String, retryIfMissing: Bool) {
        guard !isSystemPaused else { return }
        refreshDisplays()
        Log.info("resuming after \(reason); online physical displays=\(physicalDisplays.count)")

        if case .active(let info) = state {
            guard let updated = physicalDisplays.first(where: { $0.uuid == info.physical.uuid }) else {
                // Thunderbolt/DisplayPort monitors can take 2-3 seconds to re-train after wake.
                if retryIfMissing {
                    Log.info("physical monitor '\(info.physical.name)' not yet online after \(reason); retrying in 2.0s")
                    scheduleResumeCheck(reason: "\(reason) (retry)", delay: 2.0, retryIfMissing: false)
                    return
                }
                Log.info("physical monitor '\(info.physical.name)' was unplugged while paused")
                handleTargetPhysicalUnplugged(info: info)
                return
            }

            let allVirtualsAlive = info.virtualDisplayIDs.allSatisfy { CGDisplayIsActive($0) != 0 }
            let geometryChanged = updated.displayID != info.physical.displayID
                || updated.pixelWidth != info.physical.pixelWidth
                || updated.pixelHeight != info.physical.pixelHeight
                || updated.nativePixelWidth != info.physical.nativePixelWidth
                || updated.nativePixelHeight != info.physical.nativePixelHeight
                || updated.pointWidth != info.physical.pointWidth
                || updated.pointHeight != info.physical.pointHeight
                || updated.backingScale != info.physical.backingScale
                || abs(updated.refreshRate - info.physical.refreshRate) >= 1.5

            if !allVirtualsAlive || geometryChanged {
                Log.info("display state changed across \(reason); reactivating \(info.layout.shortTitle)")
                activate(display: updated, layout: info.layout, saveProfile: false, force: true, modeChanged: geometryChanged)
            } else {
                for vd in virtualDisplays.displays { vd.selectBestMode() }
                if topology.wasPromotedForLock {
                    suppressReconfigUntil = Date().addingTimeInterval(1.5)
                    topology.applySplitArrangement(physical: updated, virtuals: virtualDisplays.displays)
                }
                captureRetryCount = 0
                restartPipelineForActiveSession(info)
                let expectedGen = generation
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self, self.generation == expectedGen, !self.isSystemPaused, case .active = self.state else { return }
                    self.verifyAndRepairVirtualOrder(expectedGen: expectedGen, reason: "post-resume")
                    self.canvasWindow?.syncToPhysicalScreen()
                    self.cursorGuard.refreshBounds()
                    self.cursorOverlay.refreshBounds()
                    self.cursorGuard.rescueIfOnPhysical(initialActivation: true)
                }
            }
            return
        }

        evaluateAutoSplit()
    }

    // MARK: - Permission Watcher (runs only while a permission is missing)

    private func updatePermissionWatcher() {
        let needsPoll = !hasScreenRecording || !hasAccessibility
        if needsPoll && permissionTimer == nil {
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let sr = Permissions.hasScreenRecording
                    let ax = Permissions.hasAccessibility
                    if sr != self.hasScreenRecording {
                        self.hasScreenRecording = sr
                        if sr, case .needsScreenRecording = self.state {
                            self.state = .inactive
                            self.evaluateAutoSplit()
                        }
                    }
                    if ax != self.hasAccessibility {
                        self.hasAccessibility = ax
                        if ax, case .active = self.state {
                            self.strandedWindowApps = []
                            self.gatherWindows()
                        }
                    }
                    if self.hasScreenRecording && self.hasAccessibility {
                        self.permissionTimer?.invalidate()
                        self.permissionTimer = nil
                    }
                }
            }
        } else if !needsPoll, let timer = permissionTimer {
            timer.invalidate()
            permissionTimer = nil
        }
    }
}

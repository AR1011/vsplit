import AppKit
import Combine
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import os.lock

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
    /// Latest live compositor stats updated every second without triggering SwiftUI re-renders when all UI windows are closed.
    public private(set) var latestStats: CompositorStats = .empty
    @Published public private(set) var activeCompositorBackend: CompositorBackend = .direct
    @Published public private(set) var paneTargetRefreshRates: [Double] = []
    @Published public private(set) var hasScreenRecording: Bool = false
    @Published public private(set) var hasAccessibility: Bool = false
    /// Names of user apps currently trapped behind CanvasWindow on the parked physical monitor when Accessibility isn't granted
    /// or automatic window migration is disabled.
    @Published public private(set) var strandedWindowApps: [String] = []
    /// Transient operation error (e.g. infeasible layout selected while another split remains active).
    @Published public private(set) var lastOperationError: String?
    /// Latest update check result (shared between Settings and the optional Menu Bar badge).
    @Published public private(set) var updateStatus: UpdateCheckResult?
    @Published public private(set) var checkingUpdates: Bool = false
    @Published public private(set) var updateInstallState: UpdateInstallState = .idle
    @Published public var config: VSplitConfig

    /// Optional factory provided by the UI layer to install a SwiftUI stats overlay on the CanvasWindow.
    public var overlayViewFactory: ((SplitManager) -> NSView)?
    /// Optional predicate provided by the UI layer reporting whether any SwiftUI window displaying live `stats` is visible.
    /// When `false` and `showStatsOverlay` is off, `latestStats` still updates for diagnostics/logging without waking SwiftUI.
    public var hasVisibleStatsUI: (() -> Bool)?

    /// Optional simulated physical display ID used only in CLI test/benchmark modes.
    public var simulatedPhysicalID: CGDirectDisplayID?
    /// Unfocused pane refresh ceiling used when `config.adaptivePanePacing` is enabled (default 60 Hz; overridable in CLI benchmarks).
    public var unfocusedPaneCapHz: Double = 60.0

    private let env: SplitRuntimeEnvironment
    private let virtualDisplays: any VirtualDisplayManaging
    private let topology: any DisplayTopologyManaging
    private let cursorGuard = CursorGuard()
    private let cursorOverlay = CursorOverlayTracker()

    private var captures: [any PaneCaptureControlling] = []
    private var compositor: DisplayCompositor?
    private var canvasWindow: (any CanvasWindowControlling)?

    /// Tracks the target physical monitor during both `.activating` and `.active` so switching monitors or
    /// aborting mid-activation always restores the previous display's origin cleanly.
    private var trackedPhysicalID: CGDirectDisplayID?
    private var trackedPhysicalUUID: String?
    /// Tracks which physical monitor UUID has actually completed initial Space evacuation in the current split session.
    private var evacuatedPhysicalUUID: String?

    private var generation: UInt64 = 0
    /// Incremented whenever the capture/compositor pipeline starts or stops, isolating callbacks across pipeline restarts.
    private var pipelineToken: UInt64 = 0
    private var suppressReconfigUntil: Date = .distantPast
    private var reconfigDebounce: DispatchWorkItem?
    private var suppressedReconfigWork: DispatchWorkItem?
    private var pendingSuppressedReconfig = false
    private var wakeWork: DispatchWorkItem?
    private var lockPromotionWork: DispatchWorkItem?
    private var pendingLockPromotion = false
    private var firstFrameWatchdog: DispatchWorkItem?
    private var firstPresentedFlashed = false
    private var captureRecoveryWork: DispatchWorkItem?
    private var pendingStoppedPanes: Set<Int> = []
    private var paneFailureCounts: [Int: Int] = [:]
    private var lastCaptureErrorWindowStart: Date = .distantPast
    private var captureRetryCount = 0
    private var pendingStallRecovery = false
    private var stallRecoveryAttempts = 0
    private var stallCooldownWork: DispatchWorkItem?
    private static let maxCaptureRetries = 4
    private static let maxConsecutivePaneFailures = 4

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
    private var missionControlKeyMonitor: Any?
    private var activePaneIndex: Int = 0
    private var paneFocusToken: UInt64 = 0
    private var paneFocusWork: DispatchWorkItem?
    private let auditQueue = DispatchQueue(label: "dev.vsplit.audit", qos: .utility)
    private var auditInFlight = false
    private var missionControlHoldUntil: Date = .distantPast
    private var auditFastUntil: Date = .distantPast
    private var lastAuditTickAt: Date = .distantPast
    private var lastAppRescuePID: pid_t = 0
    private var lastAppRescueAt: Date = .distantPast
    private var trailingAppRescueWork: DispatchWorkItem?
    private var pointerDragging = false
    private var dragGraceToken: UInt64 = 0
    private var dragGraceWork: DispatchWorkItem?
    private var captureRecoveryToken: UInt64 = 0
    /// Per-pane monotonic generation token checked in `cap.onFrame` so a stopping stream can never overwrite
    /// frames belonging to its surgical replacement.
    private let livePaneTokens = OSAllocatedUnfairLock(initialState: [UInt64]())
    private var nextPaneToken: UInt64 = 0
    private static let captureQueueDepth = 5
    private var lastMissionControlActive = false
    private var lastStallRecoveryAt: Date = .distantPast
    private let metricsSampler = SystemMetricsSampler()
    private var lastPerfHeartbeatAt: Date = .distantPast
    private var lastPerfSpikeAt: Date = .distantPast
    private var activeActivityToken: NSObjectProtocol?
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
        self.env = .live
        self.virtualDisplays = VirtualDisplaySet()
        self.topology = DisplayTopology()
        self.config = config
        self.isShutDown = true
        self.physicalDisplays = previewDisplays
        self.selectedDisplayUUID = selectedUUID ?? previewDisplays.first?.uuid
        self.state = state
        self.stats = stats
        self.latestStats = stats
        self.activeCompositorBackend = config.useDirectSurfaceCompositor ? .direct : .metal
        if case .active(let info) = state {
            self.paneTargetRefreshRates = info.panes.map(\.refreshRate)
        }
        self.hasScreenRecording = hasScreenRecording
        self.hasAccessibility = hasAccessibility
    }

    public init(config: VSplitConfig = VSplitConfig.load(), environment: SplitRuntimeEnvironment? = nil) {
        let environment = environment ?? .live
        self.env = environment
        self.virtualDisplays = environment.makeVirtualDisplaySet()
        self.topology = environment.makeTopology()
        self.config = config
        self.hasScreenRecording = environment.hasScreenRecording()
        self.hasAccessibility = environment.hasAccessibility()
        self.activeCompositorBackend = config.useDirectSurfaceCompositor ? .direct : .metal
        self.cursorGuard.enabled = config.cursorGuardEnabled
        self.cursorGuard.onWarp = { [weak self] warpedPoint in
            self?.cursorOverlay.refreshPosition(explicitCGPoint: warpedPoint)
        }
        self.cursorOverlay.onPointerSample = { [weak self] cocoa in
            self?.cursorGuard.checkPointer(cocoaLocation: cocoa, notifyOnWarp: false)
        }
        self.cursorOverlay.onActivePaneChange = { [weak self] newPane in
            self?.handleActivePaneChanged(newPane)
        }
        self.cursorOverlay.onDragStateChange = { [weak self] dragging in
            self?.handlePointerDragStateChanged(dragging)
        }
        refreshDisplays()
        if environment.registerSystemObservers {
            registerSystemObservers()
            updatePermissionWatcher()
            if config.checkUpdatesOnLaunch {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    guard let self, !self.isShutDown else { return }
                    self.checkForUpdates()
                }
            }
        }
    }

    private func persistConfigIfNeeded() {
        if env.persistConfig {
            config.save()
        }
    }

    /// True while waiting for display wake to finish promoting the physical display for the Lock Screen.
    public var isPendingLockPromotion: Bool { pendingLockPromotion }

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
        suppressedReconfigWork?.cancel()
        wakeWork?.cancel()
        lockPromotionWork?.cancel()
        firstFrameWatchdog?.cancel()
        captureRecoveryWork?.cancel()
        captureRecoveryWork = nil
        stallCooldownWork?.cancel()
        stallCooldownWork = nil
        pendingStoppedPanes.removeAll()
        WindowGather.cancelPendingMigrations()
        permissionTimer?.invalidate()
        permissionTimer = nil
        activeMonitorTimer?.invalidate()
        activeMonitorTimer = nil
        if let m = missionControlKeyMonitor {
            NSEvent.removeMonitor(m)
            missionControlKeyMonitor = nil
        }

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
        hasScreenRecording = env.hasScreenRecording()
        hasAccessibility = env.hasAccessibility()
        if env.registerSystemObservers {
            updatePermissionWatcher()
        }
        let list = env.enumeratePhysicalDisplays(simulatedPhysicalID)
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
            persistConfigIfNeeded()
            // Only tear down an active split if it belongs to this monitor.
            if trackedPhysicalUUID == target.uuid || state.activeInfo?.physical.uuid == target.uuid {
                deactivate(restoreOrigin: true, clearStandby: true)
            }
            return
        }
        activate(display: target, layout: layout, saveProfile: true)
    }

    /// Returns true if `layout` can produce at least 2 valid virtual panes on `display` under the current config.
    public func isLayoutFeasible(_ layout: SplitLayout, for display: PhysicalDisplay) -> Bool {
        if !layout.isSplit { return true }
        let targetCanvasPxW = config.matchNativePanelPixels
            ? min(display.pixelWidth, display.nativePixelWidth)
            : display.pixelWidth
        let targetCanvasPxH = config.matchNativePanelPixels
            ? min(display.pixelHeight, display.nativePixelHeight)
            : display.pixelHeight
        let effectiveHz = config.virtualRefreshCap.maxHz.map { min(display.refreshRate, $0) } ?? display.refreshRate
        let specs = SplitPlanner.plan(
            pointWidth: display.pointWidth,
            pointHeight: display.pointHeight,
            canvasPixelWidth: targetCanvasPxW,
            canvasPixelHeight: targetCanvasPxH,
            scale: display.backingScale,
            refreshRate: effectiveHz,
            physicalSizeMM: display.sizeInMillimeters,
            layout: layout
        )
        return specs.count >= 2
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

        hasScreenRecording = env.hasScreenRecording()
        if !hasScreenRecording {
            Log.warn("activate: Screen Recording permission not granted")
            if state.isActive || state.isActivating || trackedPhysicalID != nil {
                deactivate(restoreOrigin: true, clearStandby: true)
            }
            env.requestScreenRecording()
            if env.registerSystemObservers {
                updatePermissionWatcher()
            }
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
            lastOperationError = nil
            Log.info("activate: already active on '\(display.name)' with \(layout.shortTitle)")
            return
        }

        let targetCanvasPxW = config.matchNativePanelPixels
            ? min(display.pixelWidth, display.nativePixelWidth)
            : display.pixelWidth
        let targetCanvasPxH = config.matchNativePanelPixels
            ? min(display.pixelHeight, display.nativePixelHeight)
            : display.pixelHeight
        let effectiveVirtualHz = config.virtualRefreshCap.maxHz.map { min(display.refreshRate, $0) } ?? display.refreshRate

        // Validate layout feasibility BEFORE tearing down any existing session or persisting the profile.
        let specs = SplitPlanner.plan(
            pointWidth: display.pointWidth,
            pointHeight: display.pointHeight,
            canvasPixelWidth: targetCanvasPxW,
            canvasPixelHeight: targetCanvasPxH,
            scale: display.backingScale,
            refreshRate: effectiveVirtualHz,
            physicalSizeMM: display.sizeInMillimeters,
            layout: layout
        )
        guard specs.count >= 2 else {
            let msg = "Display \(display.name) is too small for \(layout.shortTitle)."
            if state.isActive || state.isActivating {
                // Keep the running session fully operational and surface a transient error banner instead.
                lastOperationError = msg
            } else {
                state = .error(msg)
            }
            return
        }
        lastOperationError = nil

        // If switching to a DIFFERENT physical display while one is already split, restore the previous display first.
        if let prevID = trackedPhysicalID, let prevUUID = trackedPhysicalUUID, prevUUID != display.uuid {
            Log.info("activate: switching target monitor from \(prevID) to \(display.displayID); restoring previous monitor first")
            stopCaptureAndCanvas()
            virtualDisplays.destroyAll()
            topology.restorePhysicalOrigin(displayID: prevID, forceClear: false)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            evacuatedPhysicalUUID = nil
        }

        // Evacuate pre-existing Spaces/Full-Screen apps from `display` onto V0 whenever this monitor has not
        // yet completed initial Space evacuation in the current split session.
        let shouldEvacuateSpaces = (evacuatedPhysicalUUID != display.uuid && simulatedPhysicalID != display.displayID)

        generation &+= 1
        let gen = generation
        captureRetryCount = 0
        paneFailureCounts.removeAll()
        pendingStallRecovery = false
        stallRecoveryAttempts = 0
        trackedPhysicalID = display.displayID
        trackedPhysicalUUID = display.uuid
        state = .activating(displayUUID: display.uuid, displayName: display.name, layout: layout)
        Log.info("activating \(layout.shortTitle) on '\(display.name)' (id=\(display.displayID) \(display.resolutionSummary) virtHz=\(Int(effectiveVirtualHz.rounded())) direct=\(config.useDirectSurfaceCompositor) sync=\(config.displaySyncEnabled) adaptive=\(config.adaptivePanePacing) cursor=\(config.lowLatencyCursor) matchNative=\(config.matchNativePanelPixels) tenBit=\(config.tenBitColor))")

        stopCaptureAndCanvas()

        // Snapshot the physical monitor's full mode BEFORE creating virtual displays so we can detect and
        // repair any macOS auto-mirroring or mode downgrade (e.g. when creating 3 virtual displays).
        topology.capturePhysicalModeIfNeeded(for: display, updateExisting: modeChanged)

        // Ensure WindowServer is awake while reconfiguring displays, and release the assertion promptly.
        if env.enableActivityAssertion {
            var wakeID: IOPMAssertionID = 0
            if IOPMAssertionDeclareUserActivity("VSplit: configure displays" as CFString, kIOPMUserActiveLocal, &wakeID) == kIOReturnSuccess,
               wakeID != 0 {
                IOPMAssertionRelease(wakeID)
            }
        }

        suppressReconfigUntil = Date().addingTimeInterval(2.5)

        let physCS = env.displayColorSpace(display.displayID)
        let useWideGamut = config.tenBitColor || physCS.isWideGamutRGB

        guard virtualDisplays.createHandles(
            specs: specs,
            wideGamut: useWideGamut,
            onTerminated: { [weak self] terminatedID in
                Task { @MainActor [weak self] in
                    self?.handleVirtualDisplayTerminated(terminatedID, expectedGen: gen)
                }
            }
        ) != nil else {
            // Roll back cleanly so any previous parked monitor is restored instead of stranded.
            virtualDisplays.destroyAll()
            topology.restorePhysicalOrigin(displayID: display.displayID, forceClear: false)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            evacuatedPhysicalUUID = nil
            state = .error("Could not create virtual displays.")
            return
        }

        virtualDisplays.waitUntilReady(minDelay: env.timing.readyMinDelay, timeout: env.timing.readyTimeout) { [weak self] in
            Task { @MainActor [weak self] in
                self?.finishActivation(
                    display: display,
                    layout: layout,
                    specs: specs,
                    saveProfile: saveProfile,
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
        lockPromotionWork?.cancel()
        lockPromotionWork = nil
        pendingLockPromotion = false
        captureRetryCount = 0
        pendingStallRecovery = false
        stallRecoveryAttempts = 0
        lastOperationError = nil
        suppressReconfigUntil = Date().addingTimeInterval(1.5)

        stopCaptureAndCanvas()
        // Destroy virtual displays BEFORE restoring the physical monitor's origin so WindowServer doesn't collide
        // the physical display with V0 at (0, 0).
        virtualDisplays.destroyAll()
        if restoreOrigin, let pid = prevPhysicalID {
            topology.restorePhysicalOrigin(displayID: pid, forceClear: true)
        }
        trackedPhysicalID = nil
        trackedPhysicalUUID = nil
        evacuatedPhysicalUUID = nil
        strandedWindowApps = []
        paneTargetRefreshRates = []
        latestStats = .empty
        stats = .empty

        if clearStandby {
            state = .inactive
        }
        Log.info("split deactivated (restoreOrigin=\(restoreOrigin))")
        if !isShutDown {
            DispatchQueue.main.asyncAfter(deadline: .now() + env.timing.postDeactivateRefreshDelay) { [weak self] in
                self?.refreshDisplays()
            }
        }
    }

    /// Moves any application windows off the parked physical monitor onto their matching virtual panes.
    public func gatherWindows() {
        guard case .active(let info) = state else { return }
        WindowGather.migrateWindowsAsync(fromPhysical: info.physical.displayID, into: virtualDisplays.handles)
    }

    /// One-click recovery (also bound to ⌃⌥⇧R): re-applies the active split arrangement, restores full physical
    /// display mode if shifted, re-syncs the canvas window & cursor trackers, rescues any stranded app windows,
    /// optionally restarts ScreenCaptureKit streams, and flashes the active seams briefly.
    public func realignDisplays(restartCapture: Bool = false) {
        guard !isSystemPaused, case .active(let info) = state else { return }
        let vds = virtualDisplays.handles
        guard !vds.isEmpty else { return }
        Log.info("realign: re-enforcing topology and canvas for '\(info.physical.name)' (restartCapture=\(restartCapture))")
        suppressReconfigUntil = Date().addingTimeInterval(1.5)
        for vd in vds { vd.selectBestMode() }
        if !topology.applySplitArrangement(physical: info.physical, virtuals: vds) {
            Log.warn("realign: topology arrangement returned failure for '\(info.physical.name)'")
        }
        if restartCapture {
            captureRetryCount = 0
            _ = restartPipelineForActiveSession(info)
        } else {
            canvasWindow?.syncToPhysicalScreen()
            cursorGuard.refreshBounds()
            cursorOverlay.refreshBounds()
            compositor?.forceRedraw()
            compositor?.triggerSeamFlash()
        }
        if env.enableCursorTrackers {
            cursorGuard.rescueIfOnPhysical(initialActivation: false)
        }
        if env.hasAccessibility() && env.registerSystemObservers {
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
        persistConfigIfNeeded()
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
        persistConfigIfNeeded()

        cursorGuard.enabled = config.cursorGuardEnabled
        if old.showSeamDivider != config.showSeamDivider {
            compositor?.setShowSeamDivider(config.showSeamDivider)
        }
        if old.showStatsOverlay != config.showStatsOverlay {
            updateCanvasOverlayAttachment()
        }
        if (old.matchNativePanelPixels != config.matchNativePanelPixels
            || old.tenBitColor != config.tenBitColor
            || old.virtualRefreshCap != config.virtualRefreshCap),
           case .active(let info) = state, !isSystemPaused {
            // Rebuilding virtual displays ensures native pixel cap, refresh cap, and wide-gamut Display P3 primaries update cleanly.
            activate(display: info.physical, layout: info.layout, saveProfile: false, force: true)
        } else if (old.useDirectSurfaceCompositor != config.useDirectSurfaceCompositor
            || old.lowLatencyCursor != config.lowLatencyCursor
            || (!config.useDirectSurfaceCompositor && (
                old.displaySyncEnabled != config.displaySyncEnabled
                || old.decoupledCursorLayer != config.decoupledCursorLayer
                || old.directColorScanout != config.directColorScanout
            ))),
           case .active(let info) = state, !isSystemPaused {
            // Rebuilding the compositor gives CanvasWindow a clean switch between Direct IOSurface CALayer,
            // CAMetalDisplayLink, and immediate Metal present.
            _ = restartPipelineForActiveSession(info)
        } else if old.adaptivePanePacing != config.adaptivePanePacing,
                  case .active = state, !isSystemPaused {
            applyAdaptivePanePacing()
        }
    }

    /// Pushes the latest sampled stats into `@Published var stats` (called when opening Menu Bar or Settings UI).
    public func syncPublishedStats() {
        if stats != latestStats {
            stats = latestStats
        }
    }

    public func toggleStatsOverlay() {
        updateConfig { $0.showStatsOverlay.toggle() }
        if config.showStatsOverlay {
            syncPublishedStats()
        }
    }

    /// Manually checks GitHub Releases for a newer version of VSplit and publishes `updateStatus`.
    public func checkForUpdates() {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        updateInstallState = .idle
        Task {
            let res = await UpdateChecker.checkNow()
            await MainActor.run {
                self.updateStatus = res
                self.checkingUpdates = false
            }
        }
    }

    /// Downloads, cryptographically verifies (SHA-256 + pinned Developer ID Team ID + Gatekeeper notarization),
    /// safely tears down any active split, atomically swaps VSplit.app, and relaunches.
    public func installAvailableUpdate() {
        guard case .updateAvailable(let latest, _, _, let zipURL?, let shaURL?) = updateStatus,
              UpdateChecker.canSelfUpdate else { return }
        updateInstallState = .downloading
        Task {
            let res = await UpdateChecker.downloadVerifyAndInstall(
                expectedVersion: latest,
                zipURL: zipURL,
                sha256URL: shaURL,
                onState: { [weak self] st in
                    Task { @MainActor [weak self] in self?.updateInstallState = st }
                },
                prepareForExit: { [weak self] in
                    self?.shutdown()
                }
            )
            await MainActor.run {
                switch res {
                case .success:
                    NSApp.terminate(nil)
                case .failure(let err):
                    self.updateInstallState = .failed(err.localizedDescription)
                }
            }
        }
    }

    // MARK: - Activation Completion

    private func finishActivation(
        display: PhysicalDisplay,
        layout: SplitLayout,
        specs: [SplitPaneSpec],
        saveProfile: Bool,
        shouldEvacuateSpaces: Bool,
        gen: UInt64
    ) {
        guard gen == generation else { return }
        let virtuals = virtualDisplays.handles
        guard virtuals.count == specs.count else { return }
        guard !isSystemPaused else {
            Log.info("finishActivation: system paused mid-activation; deferring cleanly to standby")
            virtualDisplays.destroyAll()
            topology.restorePhysicalOrigin(displayID: display.displayID, forceClear: false)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            evacuatedPhysicalUUID = nil
            state = .standby(displayUUID: display.uuid, displayName: display.name, layout: layout)
            return
        }

        guard env.isDisplayOnline(display.displayID) else {
            Log.warn("finishActivation: physical display \(display.displayID) vanished during startup")
            virtualDisplays.destroyAll()
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            evacuatedPhysicalUUID = nil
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
                DispatchQueue.main.asyncAfter(deadline: .now() + env.timing.spaceEvacuationDelay) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.completeActivationAfterEvacuation(
                            display: display,
                            layout: layout,
                            specs: specs,
                            saveProfile: saveProfile,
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
            saveProfile: saveProfile,
            gen: gen
        )
    }

    private func completeActivationAfterEvacuation(
        display: PhysicalDisplay,
        layout: SplitLayout,
        specs: [SplitPaneSpec],
        saveProfile: Bool,
        gen: UInt64
    ) {
        guard gen == generation else { return }
        let virtuals = virtualDisplays.handles
        guard virtuals.count == specs.count else { return }
        guard !isSystemPaused else {
            Log.info("completeActivation: system paused mid-evacuation; restoring physical display cleanly")
            virtualDisplays.destroyAll()
            topology.restorePhysicalOrigin(displayID: display.displayID, forceClear: false)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            evacuatedPhysicalUUID = nil
            state = .standby(displayUUID: display.uuid, displayName: display.name, layout: layout)
            return
        }

        guard env.isDisplayOnline(display.displayID) else {
            Log.warn("completeActivation: physical display \(display.displayID) vanished during startup")
            virtualDisplays.destroyAll()
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            evacuatedPhysicalUUID = nil
            state = .standby(displayUUID: display.uuid, displayName: display.name, layout: layout)
            return
        }

        suppressReconfigUntil = Date().addingTimeInterval(2.0)
        guard topology.applySplitArrangement(physical: display, virtuals: virtuals) else {
            Log.error("finishActivation: topology arrangement failed; rolling back cleanly")
            virtualDisplays.destroyAll()
            topology.restorePhysicalOrigin(displayID: display.displayID, forceClear: false)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            evacuatedPhysicalUUID = nil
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
            topology.restorePhysicalOrigin(displayID: display.displayID, forceClear: false)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            evacuatedPhysicalUUID = nil
            state = .error("Failed to initialize Metal compositor.")
            return
        }

        evacuatedPhysicalUUID = display.uuid
        state = .active(info)
        lastOperationError = nil

        // Persist profile only after the split is active, preserving any existing autoSplit preference.
        if saveProfile {
            let existingAutoSplit = config.profiles[display.uuid]?.autoSplit ?? true
            config.profiles[display.uuid] = DisplayProfile(
                displayName: display.name,
                autoSplit: existingAutoSplit,
                layout: layout
            )
            persistConfigIfNeeded()
        }

        // CursorGuard & CursorOverlay are already started inside startCaptureAndCanvas().
        startActiveMonitorTimer(gen: gen)

        if config.gatherWindowsOnActivate && env.hasAccessibility() && env.registerSystemObservers {
            DispatchQueue.main.asyncAfter(deadline: .now() + env.timing.postActivationVerifyDelay) { [weak self] in
                guard let self, self.generation == gen else { return }
                self.gatherWindows()
            }
            // Second pass catches slow apps (e.g. Electron/Chrome) finishing window relocation after topology change.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, self.generation == gen else { return }
                self.gatherWindows()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + env.timing.postActivationVerifyDelay) { [weak self] in
            guard let self, self.generation == gen, !self.isSystemPaused else { return }
            self.verifyAndRepairVirtualOrder(expectedGen: gen, reason: "post-activation 0.35s")
            self.canvasWindow?.syncToPhysicalScreen()
            if self.env.enableCursorTrackers {
                self.cursorGuard.rescueIfOnPhysical(initialActivation: true)
            }
        }

        // Second check at +1.1s catches WindowServer asynchronously restoring a stale cached clamshell order.
        DispatchQueue.main.asyncAfter(deadline: .now() + env.timing.postActivationSecondVerifyDelay) { [weak self] in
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
        let vds = virtualDisplays.handles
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
        if env.enableCursorTrackers {
            cursorGuard.refreshBounds()
            cursorOverlay.refreshBounds()
            cursorGuard.rescueIfOnPhysical(initialActivation: false)
        }
    }

    private func updateCompositorActivityToken(active: Bool) {
        guard env.enableActivityAssertion else { return }
        if active {
            if activeActivityToken == nil {
                activeActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    reason: "VSplit active virtual display compositor"
                )
            }
        } else if let token = activeActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            activeActivityToken = nil
        }
    }

    private func startCaptureAndCanvas(
        info: ActiveSplitInfo,
        virtuals: [any VirtualDisplayHandle],
        gen: UInt64
    ) -> Bool {
        let display = info.physical
        let physColorSpace = env.displayColorSpace(display.displayID)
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

        pipelineToken &+= 1
        let pipeTok = pipelineToken
        paneFailureCounts.removeAll()
        firstPresentedFlashed = false
        lastPerfHeartbeatAt = .distantPast
        lastPerfSpikeAt = .distantPast
        _ = metricsSampler.sample()
        let expectedPaneMask: UInt64 = info.panes.count >= 64
            ? UInt64.max
            : ((UInt64(1) << UInt64(info.panes.count)) - 1)

        let canvasW = info.panes.map { $0.canvasRectPx.maxX }.max() ?? CGFloat(display.pixelWidth)
        let canvasH = info.panes.map { $0.canvasRectPx.maxY }.max() ?? CGFloat(display.pixelHeight)

        guard let comp = env.makeCompositor(
            display,
            CGSize(width: canvasW, height: canvasH),
            info.panes.map(\.canvasRectPx),
            layerColorSpace,
            config
        ) else {
            return false
        }
        activeCompositorBackend = config.useDirectSurfaceCompositor ? .direct : .metal

        comp.onStats = { [weak self] newStats in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.pipelineToken == pipeTok else { return }
                self.latestStats = newStats
                let uiNeedsStats = self.config.showStatsOverlay || (self.hasVisibleStatsUI?() ?? true)
                if uiNeedsStats && self.stats != newStats {
                    self.stats = newStats
                }
                self.logPerformanceMetricsIfNeeded(newStats)
            }
        }
        // Cancel the blackout watchdog ONLY after every pane has actually resolved a texture and presented to screen.
        comp.onPanesPresented = { [weak self] presentedMask in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.pipelineToken == pipeTok else { return }
                self.pendingStallRecovery = false
                self.stallRecoveryAttempts = 0
                if !self.firstPresentedFlashed && presentedMask != 0 {
                    self.firstPresentedFlashed = true
                    self.compositor?.triggerSeamFlash()
                }
                if (presentedMask & expectedPaneMask) == expectedPaneMask {
                    self.firstFrameWatchdog?.cancel()
                    self.firstFrameWatchdog = nil
                    self.captureRetryCount = 0
                }
            }
        }
        comp.onPipelineStall = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.pipelineToken == pipeTok, !self.isSystemPaused else { return }
                self.handlePipelineStall(expectedGen: gen, expectedPipeTok: pipeTok)
            }
        }
        self.compositor = comp

        let window = env.makeCanvasWindow(display.displayID, comp)
        self.canvasWindow = window
        updateCanvasOverlayAttachment()
        window.syncToPhysicalScreen()
        window.attachDisplayLinkIfSupported(to: comp)
        comp.clearToBlack()

        // Presentation-aware blackout watchdog: prevents trapping a clamshell user behind a blank CanvasWindow
        // if ScreenCaptureKit OR CAMetalLayer fails to present every pane within 7s.
        firstFrameWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.pipelineToken == pipeTok, !self.isSystemPaused,
                      case .active(let active) = self.state else { return }
                Log.error("watchdog: not all panes presented within 7s on '\(active.physical.name)'; deactivating to prevent blackout")
                self.deactivate(restoreOrigin: true, clearStandby: true)
                self.state = .error("Screen capture or Metal presentation stalled on one or more panes. Check Screen Recording permission in System Settings and restart VSplit.")
            }
        }
        firstFrameWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + env.timing.firstFrameWatchdogTimeout, execute: watchdog)

        // Start CursorGuard BEFORE CursorOverlay so the external driver's initial projection already has live bounds.
        if env.enableCursorTrackers {
            cursorGuard.start(
                physicalID: display.displayID,
                virtualIDs: info.virtualDisplayIDs,
                externalDriver: config.lowLatencyCursor
            )
        }

        // Start unified low-latency cursor tracker when enabled (captures run with showsCursor = false).
        if env.enableCursorTrackers && config.lowLatencyCursor {
            let canvasSize = CGSize(width: canvasW, height: canvasH)
            if config.useDirectSurfaceCompositor {
                window.clearCursorLayer()
                cursorOverlay.onShapeChange = { [weak comp] snap in
                    comp?.updateCursorShape(snap)
                }
                cursorOverlay.onPositionChange = { [weak comp] proj in
                    comp?.updateCursorPosition(proj)
                }
                if let directComp = comp as? DirectSurfaceCompositor {
                    directComp.setJustInTimeCursorSampler(cursorOverlay.makeJustInTimeSampler())
                }
            } else if config.decoupledCursorLayer {
                comp.clearMetalCursor()
                cursorOverlay.onShapeChange = { [weak window] snap in
                    window?.updateCursorShape(snap)
                }
                cursorOverlay.onPositionChange = { [weak window] proj in
                    window?.updateCursorPosition(proj, canvasSizePx: canvasSize)
                }
            } else {
                window.clearCursorLayer()
                cursorOverlay.onShapeChange = { [weak comp] snap in
                    comp?.updateCursorShape(snap)
                }
                cursorOverlay.onPositionChange = { [weak comp] proj in
                    comp?.updateCursorPosition(proj)
                }
            }
            cursorOverlay.start(virtualIDs: info.virtualDisplayIDs, paneRectsPx: info.panes.map(\.canvasRectPx))
        } else {
            window.clearCursorLayer()
            cursorOverlay.stop()
        }

        var streams: [any PaneCaptureControlling] = []
        let captureColorSpace: CFString? = canonicalName
        let captureQueueDepth = Self.captureQueueDepth
        livePaneTokens.withLock { $0 = Array(repeating: 0, count: virtuals.count) }
        activePaneIndex = env.enableCursorTrackers ? preferredPaneIndexUnderCursor(virtualIDs: info.virtualDisplayIDs) : 0
        for vd in virtuals {
            let cap = makePaneCapture(
                vd: vd,
                comp: comp,
                canonicalName: captureColorSpace,
                queueDepth: captureQueueDepth,
                gen: gen,
                pipeTok: pipeTok,
                initialThrottledFPS: desiredCaptureThrottle(for: vd.spec.index, paneRefreshRate: vd.spec.refreshRate)
            )
            cap.start()
            streams.append(cap)
        }
        self.captures = streams
        refreshPaneTargetRefreshRates()
        updateCompositorActivityToken(active: true)
        return true
    }

    private func makePaneCapture(
        vd: any VirtualDisplayHandle,
        comp: DisplayCompositor,
        canonicalName: CFString?,
        queueDepth: Int,
        gen: UInt64,
        pipeTok: UInt64,
        initialThrottledFPS: Double?
    ) -> any PaneCaptureControlling {
        let cap = env.makePaneCapture(
            vd,
            config,
            canonicalName,
            queueDepth,
            initialThrottledFPS
        )
        nextPaneToken &+= 1
        let myPaneToken = nextPaneToken
        let pIdx = vd.spec.index
        livePaneTokens.withLock { tokens in
            if pIdx >= tokens.count {
                tokens.append(contentsOf: Array(repeating: 0, count: pIdx - tokens.count + 1))
            }
            tokens[pIdx] = myPaneToken
        }
        let tokenLock = livePaneTokens
        cap.onFrame = { [weak comp] index, pb, capturedSec in
            let isCurrent = tokenLock.withLock { tokens in
                index >= 0 && index < tokens.count && tokens[index] == myPaneToken
            }
            guard isCurrent else { return }
            comp?.submitFrame(paneIndex: index, pixelBuffer: pb, capturedSec: capturedSec)
        }
        // One-shot callback per PaneCapture instance: zero steady-state main-thread traffic.
        cap.onFirstCompleteFrame = { [weak self, weak cap] paneIndex in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.pipelineToken == pipeTok else { return }
                guard let cap, paneIndex >= 0, paneIndex < self.captures.count, self.captures[paneIndex] === cap else { return }
                self.paneFailureCounts.removeValue(forKey: paneIndex)
            }
        }
        cap.onPermissionDenied = { [weak self, weak cap] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.pipelineToken == pipeTok else { return }
                guard let cap, self.captures.contains(where: { $0 === cap }) else { return }
                Log.warn("Screen Recording denied during capture; deactivating")
                self.deactivate(restoreOrigin: true, clearStandby: true)
                self.hasScreenRecording = false
                if self.env.registerSystemObservers {
                    self.updatePermissionWatcher()
                }
                self.state = .needsScreenRecording
            }
        }
        cap.onStopped = { [weak self, weak cap] paneIndex, err in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.pipelineToken == pipeTok, !self.isSystemPaused else { return }
                // Ignore callbacks from an already-replaced PaneCapture instance.
                guard let cap, paneIndex >= 0, paneIndex < self.captures.count, self.captures[paneIndex] === cap else { return }
                Log.warn("pane[\(paneIndex)] capture stopped (\(err?.localizedDescription ?? "timeout")); scheduling surgical recovery")
                self.scheduleCaptureRecovery(paneIndex: paneIndex, expectedGen: gen, expectedPipeTok: pipeTok)
            }
        }
        cap.onConfigRestoreFailed = { [weak self, weak cap] paneIndex in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.pipelineToken == pipeTok, !self.isSystemPaused else { return }
                guard let cap, paneIndex >= 0, paneIndex < self.captures.count, self.captures[paneIndex] === cap else { return }
                Log.warn("pane[\(paneIndex)] native FPS restore failed after retries; scheduling surgical capture replacement")
                self.scheduleCaptureRecovery(paneIndex: paneIndex, expectedGen: gen, expectedPipeTok: pipeTok)
            }
        }
        return cap
    }

    /// Persistent, escalating stall recovery:
    /// - Deferred while Mission Control is active or during cooldown (never silently dropped).
    /// - Attempt 1: canvas sync + redraw + capture-stream refresh (zero flash).
    /// - Attempt 2: full compositor + CanvasWindow rebuild (keeping virtual displays alive).
    /// - Attempt 3+: clean deactivation so a permanently broken pipeline never traps the user.
    private func handlePipelineStall(expectedGen: UInt64, expectedPipeTok: UInt64) {
        guard generation == expectedGen, pipelineToken == expectedPipeTok, !isSystemPaused else { return }
        if lastMissionControlActive {
            pendingStallRecovery = true
            Log.warn("compositor: drawable timeout during Mission Control; deferring recovery until Mission Control ends")
            return
        }
        let cooldown = env.timing.stallRecoveryCooldown
        let elapsed = Date().timeIntervalSince(lastStallRecoveryAt)
        if elapsed < cooldown {
            pendingStallRecovery = true
            stallCooldownWork?.cancel()
            let wait = max(0.01, (cooldown + 0.01) - elapsed)
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.pendingStallRecovery else { return }
                    self.handlePipelineStall(expectedGen: expectedGen, expectedPipeTok: expectedPipeTok)
                }
            }
            stallCooldownWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
            return
        }
        pendingStallRecovery = false
        stallCooldownWork?.cancel()
        stallCooldownWork = nil
        lastStallRecoveryAt = Date()
        stallRecoveryAttempts += 1

        guard case .active(let curInfo) = state else { return }
        if stallRecoveryAttempts == 1 {
            Log.warn("compositor: persistent drawable timeout (stage 1/2); refreshing canvas & capture streams")
            canvasWindow?.syncToPhysicalScreen()
            compositor?.forceRedraw()
            restartCaptureStreamsOnly(info: curInfo, gen: expectedGen, pipeTok: expectedPipeTok)
        } else if stallRecoveryAttempts == 2 {
            Log.warn("compositor: persistent drawable timeout (stage 2/2); rebuilding Metal compositor & CanvasWindow")
            _ = restartPipelineForActiveSession(curInfo)
        } else {
            Log.error("compositor: drawable stall persisted across rebuild; deactivating cleanly to prevent blackout")
            deactivate(restoreOrigin: true, clearStandby: true)
            state = .error("Display compositor stalled repeatedly. Restored your physical display safely.")
        }
    }

    private func restartCaptureStreamsOnly(info: ActiveSplitInfo, gen: UInt64, pipeTok: UInt64) {
        guard generation == gen, pipelineToken == pipeTok, let comp = compositor else { return }
        let vds = virtualDisplays.handles
        guard !vds.isEmpty else { return }
        // Cancel any pending surgical recovery and bump its token so an obsolete task cannot stop fresh streams.
        captureRecoveryToken &+= 1
        captureRecoveryWork?.cancel()
        captureRecoveryWork = nil
        pendingStoppedPanes.removeAll()
        comp.invalidateSurfaceCache()

        let physCS = env.displayColorSpace(info.physical.displayID)
        let canonicalName: CFString = (config.tenBitColor || physCS.isWideGamutRGB)
            ? CGColorSpace.displayP3
            : CGColorSpace.sRGB
        let captureColorSpace: CFString? = canonicalName
        let captureQueueDepth = Self.captureQueueDepth
        for cap in captures { cap.stop() }
        var fresh: [any PaneCaptureControlling] = []
        for vd in vds {
            let cap = makePaneCapture(
                vd: vd,
                comp: comp,
                canonicalName: captureColorSpace,
                queueDepth: captureQueueDepth,
                gen: gen,
                pipeTok: pipeTok,
                initialThrottledFPS: desiredCaptureThrottle(for: vd.spec.index, paneRefreshRate: vd.spec.refreshRate)
            )
            cap.start()
            fresh.append(cap)
        }
        captures = fresh
        refreshPaneTargetRefreshRates()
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
        updateCompositorActivityToken(active: false)
        pipelineToken &+= 1
        paneFocusToken &+= 1
        dragGraceToken &+= 1
        captureRecoveryToken &+= 1
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        captureRecoveryWork?.cancel()
        captureRecoveryWork = nil
        trailingAppRescueWork?.cancel()
        trailingAppRescueWork = nil
        lastAppRescuePID = 0
        lastAppRescueAt = .distantPast
        stallCooldownWork?.cancel()
        stallCooldownWork = nil
        pendingStoppedPanes.removeAll()
        paneFailureCounts.removeAll()
        WindowGather.cancelPendingMigrations()
        activeMonitorTimer?.invalidate()
        activeMonitorTimer = nil
        if let m = missionControlKeyMonitor {
            NSEvent.removeMonitor(m)
            missionControlKeyMonitor = nil
        }
        missionControlHoldUntil = .distantPast
        auditFastUntil = .distantPast
        lastMissionControlActive = false
        // Stop cursor trackers BEFORE clearing focus/drag timers so teardown never schedules zombie grace work.
        cursorGuard.stop()
        cursorOverlay.stop()
        paneFocusWork?.cancel()
        paneFocusWork = nil
        dragGraceWork?.cancel()
        dragGraceWork = nil
        pointerDragging = false
        livePaneTokens.withLock { $0.removeAll() }
        for cap in captures { cap.stop() }
        captures.removeAll()
        compositor?.stop()
        compositor = nil
        canvasWindow?.hideAndClose()
        canvasWindow = nil
    }

    @discardableResult
    private func restartPipelineForActiveSession(_ info: ActiveSplitInfo) -> Bool {
        let gen = generation
        stopCaptureAndCanvas()
        guard !virtualDisplays.handles.isEmpty,
              startCaptureAndCanvas(info: info, virtuals: virtualDisplays.handles, gen: gen) else {
            Log.error("restartPipeline: failed to recreate Metal compositor/canvas for '\(info.physical.name)'; rolling back cleanly")
            virtualDisplays.destroyAll()
            topology.restorePhysicalOrigin(displayID: info.physical.displayID, forceClear: true)
            trackedPhysicalID = nil
            trackedPhysicalUUID = nil
            evacuatedPhysicalUUID = nil
            strandedWindowApps = []
            paneTargetRefreshRates = []
            latestStats = .empty
            stats = .empty
            state = .error("Failed to restart split rendering on \(info.physical.name). Physical display restored.")
            return false
        }
        // CursorGuard & CursorOverlay are already started inside startCaptureAndCanvas().
        startActiveMonitorTimer(gen: gen)
        return true
    }

    private func desiredCaptureThrottle(for paneIndex: Int, paneRefreshRate: Double) -> Double? {
        guard paneRefreshRate > 61.0 else { return nil }
        if lastMissionControlActive {
            return 60.0
        }
        if config.adaptivePanePacing && !pointerDragging && paneIndex != activePaneIndex {
            return min(paneRefreshRate, max(15.0, unfocusedPaneCapHz))
        }
        return nil
    }

    private func handlePointerDragStateChanged(_ dragging: Bool) {
        // Always cancel any pending drag-grace expiry BEFORE early returns so a stale grace timer can never
        // clear a newer drag after Mission Control or config changes.
        dragGraceToken &+= 1
        dragGraceWork?.cancel()
        dragGraceWork = nil

        guard config.adaptivePanePacing, !isSystemPaused, !lastMissionControlActive, case .active = state else {
            pointerDragging = dragging
            return
        }
        if dragging {
            guard !pointerDragging else { return }
            pointerDragging = true
            // Immediately promote all panes to native refresh rate so cross-seam window drags stay locked at 120+ Hz.
            applyAdaptivePanePacing()
        } else {
            guard pointerDragging else { return }
            // Brief 0.5s grace period after drop so window-snap animations finish at full native refresh rate.
            let expectedToken = dragGraceToken
            let expectedPipe = pipelineToken
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.dragGraceToken == expectedToken, self.pipelineToken == expectedPipe else { return }
                    self.dragGraceWork = nil
                    self.pointerDragging = false
                    if !self.isSystemPaused && !self.lastMissionControlActive {
                        self.applyAdaptivePanePacing()
                    }
                }
            }
            dragGraceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }

    private func refreshPaneTargetRefreshRates() {
        let updated = captures.enumerated().map { idx, cap in
            desiredCaptureThrottle(for: idx, paneRefreshRate: cap.refreshRate) ?? cap.refreshRate
        }
        if paneTargetRefreshRates != updated {
            paneTargetRefreshRates = updated
        }
    }

    private func handleActivePaneChanged(_ newPane: Int) {
        // Always cancel any in-flight demotion timer FIRST and update activePaneIndex immediately so rapid
        // A -> B -> A seam sweeps within 300 ms can never leave the active pane A stuck throttled at 60 Hz.
        paneFocusToken &+= 1
        let hadPendingFocus = (paneFocusWork != nil)
        paneFocusWork?.cancel()
        paneFocusWork = nil

        let changed = (newPane != activePaneIndex)
        activePaneIndex = newPane

        guard config.adaptivePanePacing, !isSystemPaused, !lastMissionControlActive, case .active = state else {
            return
        }
        guard changed || hadPendingFocus else { return }

        // Immediately promote the newly entered pane to native refresh rate (0 ms lag), while delaying background
        // pane demotion by 300 ms so quick mouse sweeps never thrash SCStream.updateConfiguration.
        if newPane >= 0 && newPane < captures.count && captures[newPane].refreshRate > 61.0 {
            captures[newPane].setThrottledFPS(nil)
            if newPane < paneTargetRefreshRates.count {
                paneTargetRefreshRates[newPane] = captures[newPane].refreshRate
            }
        }
        let expectedToken = paneFocusToken
        let expectedPipe = pipelineToken
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.paneFocusToken == expectedToken, self.pipelineToken == expectedPipe,
                      !self.isSystemPaused, !self.lastMissionControlActive else { return }
                self.paneFocusWork = nil
                self.applyAdaptivePanePacing()
            }
        }
        paneFocusWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + env.timing.paneFocusHysteresisDelay, execute: work)
    }

    private func applyAdaptivePanePacing() {
        guard !isSystemPaused else { return }
        for (idx, cap) in captures.enumerated() {
            cap.setThrottledFPS(desiredCaptureThrottle(for: idx, paneRefreshRate: cap.refreshRate))
        }
        refreshPaneTargetRefreshRates()
    }

    // MARK: - Event-Driven Stranded-Window & Mission Control Guard (0 Hz Idle)

    private func startActiveMonitorTimer(gen: UInt64) {
        activeMonitorTimer?.invalidate()
        activeMonitorTimer = nil
        if let m = missionControlKeyMonitor {
            NSEvent.removeMonitor(m)
            missionControlKeyMonitor = nil
        }
        missionControlHoldUntil = .distantPast
        lastMissionControlActive = false
        guard env.registerSystemObservers else { return }

        // Early Mission Control, Space-switch, and trackpad gesture hints: wakes fast 0.35s auditing
        // on demand so steady-state idle desktops incur 0 Hz timer wakeups and 0 WindowServer lock traffic.
        let hintMask: NSEvent.EventTypeMask = [.keyDown, .beginGesture, .swipe]
        missionControlKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: hintMask) { [weak self] event in
            if event.type == .keyDown {
                let code = event.keyCode
                let ctrl = event.modifierFlags.contains(.control)
                let isMissionControlKey = (code == 99 || code == 160) // F3 / Mission Control key
                    || (ctrl && (code == 126 || code == 125)) // Ctrl+Up / Ctrl+Down
                let isSpaceSwitchKey = ctrl && (code == 123 || code == 124) // Ctrl+Left / Ctrl+Right
                if isMissionControlKey {
                    Task { @MainActor [weak self] in
                        self?.engageMissionControlThrottle(holdSeconds: 0.85, reason: "shortcut")
                    }
                } else if isSpaceSwitchKey {
                    Task { @MainActor [weak self] in
                        self?.engageMissionControlThrottle(holdSeconds: 0.45, reason: "space-switch")
                    }
                }
            } else {
                // Trackpad gesture started (e.g. 3-finger swipe up into Mission Control): burst-audit for 2.5s.
                Task { @MainActor [weak self] in
                    self?.scheduleAuditBurst(duration: 2.5)
                }
            }
        }

        // Run one initial 2.5s post-activation burst to verify clean state, then suspend to 0 Hz when idle.
        scheduleAuditBurst(duration: 2.5)
    }

    private func scheduleAuditBurst(duration: TimeInterval) {
        guard !isSystemPaused, case .active = state else { return }
        let until = Date().addingTimeInterval(duration)
        if until > auditFastUntil {
            auditFastUntil = until
        }
        guard activeMonitorTimer == nil else { return }
        let gen = generation
        let pipeTok = pipelineToken
        let t = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.runActiveMonitorTick(expectedGen: gen, expectedPipeTok: pipeTok)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        activeMonitorTimer = t
    }

    private func engageMissionControlThrottle(holdSeconds: TimeInterval, reason: String) {
        guard !isSystemPaused, case .active(let info) = state else { return }
        let now = Date()
        let newUntil = now.addingTimeInterval(holdSeconds)
        if newUntil > missionControlHoldUntil {
            missionControlHoldUntil = newUntil
        }
        scheduleAuditBurst(duration: 3.0)
        applyMissionControlState(active: true, info: info, trigger: reason)
    }

    private func logPerformanceMetricsIfNeeded(_ s: CompositorStats) {
        guard env.registerSystemObservers, !isSystemPaused else { return }
        let maxPaneFPS = s.paneFPS.max() ?? 0
        let isActive = s.compositeFPS >= 1.0
            || maxPaneFPS >= 1.0
            || s.cursorCommitsPerSec >= 1.0
            || s.maxCommitMs >= 8.0
            || s.p95LatencyMs >= 25.0
        guard isActive else { return }

        let now = Date()
        let isLagSpike = s.p95LatencyMs >= 25.0
            || s.maxLatencyMs >= 45.0
            || s.maxCommitMs >= 10.0
            || s.droppedFrames > 0
            || s.coalescedFrames >= 15

        let shouldLogSpike = isLagSpike && now.timeIntervalSince(lastPerfSpikeAt) >= 4.0
        let shouldLogHeartbeat = !shouldLogSpike && now.timeIntervalSince(lastPerfHeartbeatAt) >= 15.0
        guard shouldLogSpike || shouldLogHeartbeat else { return }

        if shouldLogSpike {
            lastPerfSpikeAt = now
        }
        lastPerfHeartbeatAt = now

        // Offload IOKit GPU sampling and file I/O off @MainActor so perf telemetry never stalls live cursor updates.
        let sampler = metricsSampler
        let backendRaw = s.backend.rawValue
        let compFPS = s.compositeFPS
        let paneStr = s.paneFPS.map { String(Int($0.rounded())) }.joined(separator: ",")
        let targetStr = paneTargetRefreshRates.map { String(Int($0.rounded())) }.joined(separator: ",")
        let med = s.medianLatencyMs
        let p95 = s.p95LatencyMs
        let maxLat = s.maxLatencyMs
        let maxCommit = s.maxCommitMs
        let coalesced = s.coalescedFrames
        let dropped = s.droppedFrames
        let curRate = s.cursorCommitsPerSec
        let mcFlag = lastMissionControlActive
        auditQueue.async {
            let sys = sampler.sample()
            let msg = String(
                format: "backend=%@ comp=%.1ffps panes=[%@] targetHz=[%@] lat=%.1f/%.1f/%.1fms commitMax=%.1fms coalesced=%d drop=%d cur=%.0f/s mc=%@ %@",
                backendRaw,
                compFPS,
                paneStr,
                targetStr,
                med,
                p95,
                maxLat,
                maxCommit,
                coalesced,
                dropped,
                curRate,
                mcFlag ? "true" : "false",
                sys.compactLogSummary
            )
            if shouldLogSpike {
                Log.warn("perf-spike: \(msg)")
            } else {
                Log.info("perf: \(msg)")
            }
        }
    }

    private func applyMissionControlState(active: Bool, info: ActiveSplitInfo, trigger: String, detail: String? = nil) {
        guard active != lastMissionControlActive else { return }
        lastMissionControlActive = active
        if active {
            let detailSuffix = detail.map { " \($0)" } ?? ""
            Log.info("mission control: active (\(trigger)\(detailSuffix)); pacing capture at 60 fps")
            paneFocusToken &+= 1
            paneFocusWork?.cancel()
            paneFocusWork = nil
            dragGraceToken &+= 1
            dragGraceWork?.cancel()
            dragGraceWork = nil
            WindowGather.cancelPendingMigrations()
            cursorOverlay.wakePolling()
            compositor?.setTransientVSync(true)
            applyAdaptivePanePacing()
        } else {
            Log.info("mission control: ended; restoring native \(Int(info.physical.refreshRate.rounded())) Hz")
            scheduleAuditBurst(duration: 2.0)
            compositor?.setTransientVSync(false)
            if env.enableCursorTrackers {
                activePaneIndex = preferredPaneIndexUnderCursor(virtualIDs: info.virtualDisplayIDs)
            }
            applyAdaptivePanePacing()
            canvasWindow?.syncToPhysicalScreen()
            cursorGuard.refreshBounds()
            cursorOverlay.refreshBounds()
            compositor?.forceRedraw()
            if pendingStallRecovery {
                handlePipelineStall(expectedGen: generation, expectedPipeTok: pipelineToken)
            }
        }
    }

    private func runActiveMonitorTick(expectedGen: UInt64, expectedPipeTok: UInt64, force: Bool = false) {
        // Stale async callbacks from a prior pipeline MUST return immediately without touching the active timer.
        guard generation == expectedGen, pipelineToken == expectedPipeTok else { return }
        guard !isSystemPaused, case .active(let info) = state else {
            activeMonitorTimer?.invalidate()
            activeMonitorTimer = nil
            return
        }
        guard !auditInFlight else { return }

        // Event-driven 0 Hz idle mode: once Mission Control has ended and the burst window expires, suspend the
        // fast 0.35s repeating timer completely (stranded-window badges refresh on app switch / terminate / gather).
        let now = Date()
        let wantsActive = force || lastMissionControlActive || now < auditFastUntil
        if !wantsActive {
            activeMonitorTimer?.invalidate()
            activeMonitorTimer = nil
            return
        }
        lastAuditTickAt = now
        auditInFlight = true
        let physicalID = info.physical.displayID

        // Execute CGWindowListCopyWindowInfo off @MainActor so WindowServer IPC never stalls UI or cursor updates.
        auditQueue.async { [weak self] in
            let audit = WindowGather.auditPhysicalDisplay(physicalID)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.auditInFlight = false
                guard self.generation == expectedGen, self.pipelineToken == expectedPipeTok,
                      !self.isSystemPaused, case .active(let curInfo) = self.state else { return }
                self.handleAuditResult(audit, info: curInfo)
            }
        }
    }

    private func handleAuditResult(_ audit: WindowGather.PhysicalDisplayAudit, info: ActiveSplitInfo) {
        let effectiveMC = audit.missionControlActive || Date() < missionControlHoldUntil
        applyMissionControlState(active: effectiveMC, info: info, trigger: "window-audit", detail: audit.missionControlTrigger)

        // Don't move windows mid-Mission-Control animation; rescue them as soon as Mission Control exits.
        guard !effectiveMC else { return }

        if audit.strandedApps.isEmpty {
            if !strandedWindowApps.isEmpty { strandedWindowApps = [] }
            return
        }

        if config.gatherWindowsOnActivate && env.hasAccessibility() {
            let pids = Set(audit.strandedApps.map(\.pid))
            let paneIdx = preferredPaneIndexUnderCursor(virtualIDs: info.virtualDisplayIDs)
            WindowGather.migrateWindowsAsync(
                fromPhysical: info.physical.displayID,
                into: virtualDisplays.handles,
                onlyPIDs: pids,
                preferredPaneIndex: paneIdx
            )
            // Keep strandedWindowApps accurate until the next audit confirms rescue succeeded.
        } else {
            let names = audit.strandedApps.map(\.name)
            if strandedWindowApps != names {
                strandedWindowApps = names
            }
        }
    }

    /// Returns the index of the virtual pane currently containing the mouse pointer (defaults to 0),
    /// using the same two-pass inclusive bottom/right edge matching as `CursorCanvasProjector`.
    private func preferredPaneIndexUnderCursor(virtualIDs: [CGDirectDisplayID]) -> Int {
        guard !virtualIDs.isEmpty else { return 0 }
        let cocoa = NSEvent.mouseLocation
        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        let cg = CGPoint(x: cocoa.x, y: primaryH - cocoa.y)
        let bounds = virtualIDs.map { CGDisplayBounds($0) }
        if let idx = bounds.firstIndex(where: { $0.width > 0 && $0.height > 0 && $0.contains(cg) }) {
            return idx
        }
        if let idx = bounds.firstIndex(where: { b in
            b.width > 0 && b.height > 0
                && cg.x >= b.minX && cg.x <= b.maxX
                && cg.y >= b.minY && cg.y <= b.maxY
        }) {
            return idx
        }
        return 0
    }

    private func rescueActivatedOrLaunchedApp(pid: pid_t, bypassDebounce: Bool = false) {
        guard !isSystemPaused, !lastMissionControlActive, case .active(let info) = state else { return }
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        let now = Date()
        if !bypassDebounce && pid == lastAppRescuePID && now.timeIntervalSince(lastAppRescueAt) < 0.5 {
            return
        }
        lastAppRescuePID = pid
        lastAppRescueAt = now
        let expectedGen = generation
        let expectedPipeTok = pipelineToken
        let physicalID = info.physical.displayID
        if config.gatherWindowsOnActivate && env.hasAccessibility() {
            // Fast (<0.2 ms) zero-AX off-main pre-check: avoid firing Accessibility IPC on normal app switches
            // when the activated app has zero windows overlapping the parked physical display.
            auditQueue.async { [weak self] in
                guard WindowGather.hasStrandedWindow(forPID: pid, physicalID: physicalID) else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.generation == expectedGen, self.pipelineToken == expectedPipeTok,
                          !self.isSystemPaused, !self.lastMissionControlActive,
                          case .active(let curInfo) = self.state else { return }
                    let paneIdx = self.preferredPaneIndexUnderCursor(virtualIDs: curInfo.virtualDisplayIDs)
                    WindowGather.migrateWindowsAsync(
                        fromPhysical: curInfo.physical.displayID,
                        into: self.virtualDisplays.handles,
                        onlyPIDs: [pid],
                        preferredPaneIndex: paneIdx
                    )
                }
            }
        } else {
            // If a stranded-window badge is already shown, run a coalesced audit so closing/moving windows clears it;
            // otherwise skip full-system audit unless this PID actually has a window overlapping the parked display.
            let hasExistingBadge = !strandedWindowApps.isEmpty
            auditQueue.async { [weak self] in
                guard hasExistingBadge || WindowGather.hasStrandedWindow(forPID: pid, physicalID: physicalID) else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.generation == expectedGen, self.pipelineToken == expectedPipeTok else { return }
                    self.runActiveMonitorTick(expectedGen: expectedGen, expectedPipeTok: expectedPipeTok, force: true)
                }
            }
        }
    }

    /// Coalesces simultaneous multi-pane SCK stops into a single recovery wave and surgically restarts ONLY
    /// the stopped `PaneCapture`(s) in-place (~80 ms) with zero CanvasWindow/Metal flash.
    /// Per-pane failure counters only reset once that specific pane delivers a real frame.
    private func scheduleCaptureRecovery(paneIndex: Int, expectedGen: UInt64, expectedPipeTok: UInt64) {
        guard generation == expectedGen, pipelineToken == expectedPipeTok, !isSystemPaused else { return }
        let consecutive = (paneFailureCounts[paneIndex] ?? 0) + 1
        paneFailureCounts[paneIndex] = consecutive
        if consecutive > Self.maxConsecutivePaneFailures {
            pendingStoppedPanes.removeAll()
            captureRecoveryWork?.cancel()
            captureRecoveryWork = nil
            Log.error("pane[\(paneIndex)] failed \(consecutive) consecutive times without producing a frame; deactivating cleanly")
            deactivate(restoreOrigin: true, clearStandby: true)
            state = .error("Screen capture stopped repeatedly on pane \(paneIndex + 1). Re-enable split or check Screen Recording permission.")
            return
        }

        pendingStoppedPanes.insert(paneIndex)
        guard captureRecoveryWork == nil else { return }

        let now = Date()
        if now.timeIntervalSince(lastCaptureErrorWindowStart) > env.timing.captureRetryWindow {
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

        let delay: Double = captureRetryCount == 1
            ? env.timing.captureRetryFirstDelay
            : Double(captureRetryCount - 1) * env.timing.captureRetryStepDelay
        let expectedRecTok = captureRecoveryToken
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Validate generation, pipelineToken, AND recovery token BEFORE mutating any shared recovery state.
                guard self.generation == expectedGen, self.pipelineToken == expectedPipeTok,
                      self.captureRecoveryToken == expectedRecTok, !self.isSystemPaused,
                      case .active(let info) = self.state else { return }
                self.captureRecoveryWork = nil
                let stoppedIndices = self.pendingStoppedPanes
                self.pendingStoppedPanes.removeAll()
                guard self.env.isDisplayOnline(info.physical.displayID) else {
                    self.handleTargetPhysicalUnplugged(info: info)
                    return
                }
                guard let comp = self.compositor else {
                    self.restartPipelineForActiveSession(info)
                    return
                }
                let physCS = self.env.displayColorSpace(info.physical.displayID)
                let canonicalName: CFString = (self.config.tenBitColor || physCS.isWideGamutRGB)
                    ? CGColorSpace.displayP3
                    : CGColorSpace.sRGB
                let captureColorSpace: CFString? = canonicalName
                let captureQueueDepth = Self.captureQueueDepth
                let vds = self.virtualDisplays.handles
                var restarted = 0
                comp.invalidateSurfaceCache()
                for idx in stoppedIndices.sorted() {
                    guard idx >= 0, idx < self.captures.count, idx < vds.count else { continue }
                    self.captures[idx].stop()
                    let replacement = self.makePaneCapture(
                        vd: vds[idx],
                        comp: comp,
                        canonicalName: captureColorSpace,
                        queueDepth: captureQueueDepth,
                        gen: expectedGen,
                        pipeTok: expectedPipeTok,
                        initialThrottledFPS: self.desiredCaptureThrottle(for: idx, paneRefreshRate: vds[idx].spec.refreshRate)
                    )
                    self.captures[idx] = replacement
                    replacement.start()
                    restarted += 1
                }
                self.refreshPaneTargetRefreshRates()
                Log.info("surgically recovered \(restarted) capture stream(s) \(stoppedIndices.sorted()) for '\(info.physical.name)' (wave \(self.captureRetryCount)/\(Self.maxCaptureRetries))")
            }
        }
        captureRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleVirtualDisplayTerminated(_ terminatedID: CGDirectDisplayID, expectedGen: UInt64) {
        guard generation == expectedGen, !isSystemPaused, case .active(let info) = state else { return }
        if !env.isDisplayOnline(info.physical.displayID) {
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
                let bundleID = app?.bundleIdentifier ?? ""
                guard pid != 0 else { return }
                Task { @MainActor [weak self] in
                    if bundleID == "com.apple.dock" || bundleID == "com.apple.exposelauncher" {
                        self?.scheduleAuditBurst(duration: 3.0)
                    }
                    self?.rescueActivatedOrLaunchedApp(pid: pid)
                    // Single cancellable trailing check catches delayed/un-minimized windows without stacking timers.
                    self?.trailingAppRescueWork?.cancel()
                    let trailing = DispatchWorkItem { [weak self] in
                        MainActor.assumeIsolated {
                            self?.trailingAppRescueWork = nil
                            self?.rescueActivatedOrLaunchedApp(pid: pid, bypassDebounce: true)
                        }
                    }
                    self?.trailingAppRescueWork = trailing
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: trailing)
                }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.strandedWindowApps.isEmpty, case .active = self.state, !self.isSystemPaused else { return }
                    self.runActiveMonitorTick(expectedGen: self.generation, expectedPipeTok: self.pipelineToken, force: true)
                }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier ?? 0
                let bundleID = app?.bundleIdentifier ?? ""
                guard pid != 0 else { return }
                Task { @MainActor [weak self] in
                    if bundleID == "com.apple.exposelauncher" {
                        self?.scheduleAuditBurst(duration: 3.0)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        self?.rescueActivatedOrLaunchedApp(pid: pid, bypassDebounce: true)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) { [weak self] in
                        self?.rescueActivatedOrLaunchedApp(pid: pid, bypassDebounce: true)
                    }
                }
            }
        )
        workspaceObservers.append(
            wnc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, case .active = self.state, !self.isSystemPaused else { return }
                    self.scheduleAuditBurst(duration: 2.5)
                    self.canvasWindow?.syncToPhysicalScreen()
                    self.cursorGuard.refreshBounds()
                    self.cursorOverlay.refreshBounds()
                    self.compositor?.forceRedraw()
                    if let front = NSWorkspace.shared.frontmostApplication {
                        self.rescueActivatedOrLaunchedApp(pid: front.processIdentifier, bypassDebounce: true)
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

        let relevant: CGDisplayChangeSummaryFlags = [
            .addFlag, .removeFlag, .enabledFlag, .disabledFlag, .setModeFlag, .movedFlag
        ]
        guard !flags.isDisjoint(with: relevant) else { return }

        if Date() < suppressReconfigUntil {
            if case .active = state, !isSystemPaused {
                canvasWindow?.syncToPhysicalScreen()
                cursorGuard.refreshBounds()
                cursorOverlay.refreshBounds()
            }
            // Never lose a fast physical plug-in/removal during suppression (e.g. unplug -> reconnect within 1.5s).
            let hotplugFlags: CGDisplayChangeSummaryFlags = [.addFlag, .removeFlag, .enabledFlag, .disabledFlag]
            if !flags.isDisjoint(with: hotplugFlags) && !DisplayEnumerator.isVSplitVirtual(displayID) {
                pendingSuppressedReconfig = true
                suppressedReconfigWork?.cancel()
                let wait = max(0.15, suppressReconfigUntil.timeIntervalSinceNow + 0.15)
                let work = DispatchWorkItem { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.pendingSuppressedReconfig else { return }
                        self.pendingSuppressedReconfig = false
                        self.processSettledDisplayChange()
                    }
                }
                suppressedReconfigWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
            }
            return
        }

        pendingSuppressedReconfig = false
        suppressedReconfigWork?.cancel()
        suppressedReconfigWork = nil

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

    public func handlePauseEvent(_ reason: SystemPauseReason) {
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

        // Stop capture streams, Metal compositor (releasing cached IOSurfaces & stats timer), CursorGuard/CursorOverlay,
        // pending AX migrations, and detach CanvasWindow while preserving virtual displays and active session state.
        stopCaptureAndCanvas()

        // During Lock Screen or Fast User Switching, temporarily promote the physical monitor to (0,0) if a
        // virtual display was primary so loginwindow displays the password prompt on the physical monitor.
        // If the display is currently asleep, record `pendingLockPromotion` so we retry as soon as it wakes while locked.
        if reason == .screenLock || reason == .sessionResign {
            if !displayAsleep && !sleeping {
                suppressReconfigUntil = Date().addingTimeInterval(2.0)
                let promoted = topology.promotePhysicalForLockIfNeeded(
                    physicalID: info.physical.displayID,
                    virtuals: virtualDisplays.handles
                )
                pendingLockPromotion = !promoted
            } else {
                pendingLockPromotion = true
            }
        }
    }

    private func attemptDeferredLockPromotion(attemptsRemaining: Int) {
        guard screenLocked || sessionInactive,
              pendingLockPromotion,
              !sleeping,
              !displayAsleep,
              case .active(let info) = state else {
            return
        }
        suppressReconfigUntil = Date().addingTimeInterval(2.0)
        if topology.promotePhysicalForLockIfNeeded(
            physicalID: info.physical.displayID,
            virtuals: virtualDisplays.handles
        ) {
            pendingLockPromotion = false
            return
        }
        guard attemptsRemaining > 1 else { return }
        lockPromotionWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.attemptDeferredLockPromotion(attemptsRemaining: attemptsRemaining - 1)
            }
        }
        lockPromotionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + env.timing.lockPromotionRetryDelay, execute: work)
    }

    public func handleResumeEvent(_ reason: SystemResumeReason) {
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
            pendingLockPromotion = false
            lockPromotionWork?.cancel()
            lockPromotionWork = nil
        case .screenSaverStop:
            screenSaverActive = false
        case .sessionActive:
            sessionInactive = false
            pendingLockPromotion = false
            lockPromotionWork?.cancel()
            lockPromotionWork = nil
        }

        if isSystemPaused {
            Log.info("resume event (\(reason.rawValue)) received, still paused (sleep=\(sleeping) dispSleep=\(displayAsleep) lock=\(screenLocked) saver=\(screenSaverActive) fus=\(sessionInactive))")
            // Sleep -> Lock -> Display Wake while still locked: promote physical monitor now that it is awake so
            // loginwindow's password prompt appears on the physical monitor instead of a hidden virtual display.
            if (reason == .displayWake || reason == .systemWake) && (screenLocked || sessionInactive) && pendingLockPromotion {
                attemptDeferredLockPromotion(attemptsRemaining: 3)
            }
            return
        }

        wakeWork?.cancel()
        let delay: Double = (reason == .systemWake || reason == .displayWake)
            ? env.timing.wakeResumeDelay
            : env.timing.unlockResumeDelay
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
                    scheduleResumeCheck(reason: "\(reason) (retry)", delay: env.timing.wakeMissingRetryDelay, retryIfMissing: false)
                    return
                }
                Log.info("physical monitor '\(info.physical.name)' was unplugged while paused")
                handleTargetPhysicalUnplugged(info: info)
                return
            }

            let allVirtualsAlive = info.virtualDisplayIDs.allSatisfy { env.isDisplayActive($0) }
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
                for vd in virtualDisplays.handles { vd.selectBestMode() }
                if topology.wasPromotedForLock {
                    suppressReconfigUntil = Date().addingTimeInterval(1.5)
                    topology.applySplitArrangement(physical: updated, virtuals: virtualDisplays.handles)
                }
                captureRetryCount = 0
                guard restartPipelineForActiveSession(info) else { return }
                let expectedGen = generation
                DispatchQueue.main.asyncAfter(deadline: .now() + env.timing.postResumeVerifyDelay) { [weak self] in
                    guard let self, self.generation == expectedGen, !self.isSystemPaused, case .active = self.state else { return }
                    self.verifyAndRepairVirtualOrder(expectedGen: expectedGen, reason: "post-resume")
                    self.canvasWindow?.syncToPhysicalScreen()
                    if self.env.enableCursorTrackers {
                        self.cursorGuard.refreshBounds()
                        self.cursorOverlay.refreshBounds()
                        self.cursorGuard.rescueIfOnPhysical(initialActivation: true)
                    }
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
                        if ax, self.config.gatherWindowsOnActivate, case .active = self.state {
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

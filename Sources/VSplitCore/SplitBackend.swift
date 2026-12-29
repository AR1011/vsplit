import AppKit
import CoreGraphics
import CoreVideo
import Foundation

/// Lightweight protocol representing a live or mocked virtual display.
public protocol VirtualDisplayHandle: AnyObject {
    var spec: SplitPaneSpec { get }
    var slot: Int { get }
    var displayID: CGDirectDisplayID { get }
    func selectBestMode()
}

/// Manages creation, readiness waiting, and teardown of virtual display sets.
public protocol VirtualDisplayManaging: AnyObject {
    var handles: [any VirtualDisplayHandle] { get }
    @discardableResult
    func createHandles(
        specs: [SplitPaneSpec],
        wideGamut: Bool,
        onTerminated: ((CGDirectDisplayID) -> Void)?
    ) -> [any VirtualDisplayHandle]?
    func destroyAll()
    func waitUntilReady(minDelay: Double, timeout: Double, completion: @escaping () -> Void)
}

/// Manages physical/virtual display arrangement, lock-screen promotion, and restoration.
public protocol DisplayTopologyManaging: AnyObject {
    var wasPromotedForLock: Bool { get }
    func capturePhysicalModeIfNeeded(for physical: PhysicalDisplay, updateExisting: Bool)
    @discardableResult
    func beginSpaceEvacuation(physical: PhysicalDisplay, onto primaryVirtual: any VirtualDisplayHandle) -> Bool
    @discardableResult
    func applySplitArrangement(physical: PhysicalDisplay, virtuals: [any VirtualDisplayHandle]) -> Bool
    func areVirtualsOrderedCorrectly(
        virtuals: [any VirtualDisplayHandle],
        physicalID: CGDirectDisplayID,
        expectedPhysicalSize: CGSize?
    ) -> Bool
    @discardableResult
    func promotePhysicalForLockIfNeeded(physicalID: CGDirectDisplayID, virtuals: [any VirtualDisplayHandle]) -> Bool
    @discardableResult
    func restorePhysicalOrigin(displayID: CGDirectDisplayID, forceClear: Bool) -> Bool
}

/// Controls a single virtual pane capture stream (real ScreenCaptureKit or test mock).
public protocol PaneCaptureControlling: AnyObject {
    var paneIndex: Int { get }
    var refreshRate: Double { get }
    var onFrame: ((Int, CVPixelBuffer, Double) -> Void)? { get set }
    var onFirstCompleteFrame: ((Int) -> Void)? { get set }
    var onPermissionDenied: (() -> Void)? { get set }
    var onStopped: ((Int, Error?) -> Void)? { get set }
    var onConfigRestoreFailed: ((Int) -> Void)? { get set }
    func start()
    func stop()
    func setThrottledFPS(_ fps: Double?)
}

/// Controls the physical monitor canvas overlay window (real `CanvasWindow` or test mock).
@MainActor
public protocol CanvasWindowControlling: AnyObject {
    func syncToPhysicalScreen()
    func setOverlayView(_ view: NSView?)
    func updateCursorShape(_ snapshot: CursorShapeSnapshot)
    func updateCursorPosition(_ projected: CursorCanvasProjector.ProjectedCursor, canvasSizePx: CGSize)
    func clearCursorLayer()
    func attachDisplayLinkIfSupported(to compositor: any DisplayCompositor)
    func hideAndClose()
}

/// System pause triggers observed by `SplitManager`.
public enum SystemPauseReason: String, Sendable {
    case systemSleep = "system sleep"
    case displaySleep = "display sleep"
    case screenLock = "screen lock"
    case screenSaverStart = "screen saver"
    case sessionResign = "Fast User Switching"
}

/// System resume triggers observed by `SplitManager`.
public enum SystemResumeReason: String, Sendable {
    case systemWake = "system wake"
    case displayWake = "display wake"
    case screenUnlock = "screen unlock"
    case screenSaverStop = "screen saver end"
    case sessionActive = "session active"
}

/// Timing parameters for `SplitManager` lifecycle operations. Production uses `.live`;
/// deterministic async unit tests can inject shortened intervals so full lifecycles complete in milliseconds.
public struct SplitTiming: Sendable {
    public var readyMinDelay: Double
    public var readyTimeout: Double
    public var spaceEvacuationDelay: Double
    public var firstFrameWatchdogTimeout: Double
    public var stallRecoveryCooldown: Double
    public var captureRetryFirstDelay: Double
    public var captureRetryStepDelay: Double
    public var captureRetryWindow: Double
    public var wakeResumeDelay: Double
    public var unlockResumeDelay: Double
    public var wakeMissingRetryDelay: Double
    public var lockPromotionRetryDelay: Double
    public var postActivationVerifyDelay: Double
    public var postActivationSecondVerifyDelay: Double
    public var postResumeVerifyDelay: Double
    public var postDeactivateRefreshDelay: Double
    public var paneFocusHysteresisDelay: Double

    public init(
        readyMinDelay: Double = 0.25,
        readyTimeout: Double = 4.0,
        spaceEvacuationDelay: Double = 0.35,
        firstFrameWatchdogTimeout: Double = 7.0,
        stallRecoveryCooldown: Double = 6.0,
        captureRetryFirstDelay: Double = 0.08,
        captureRetryStepDelay: Double = 0.5,
        captureRetryWindow: Double = 15.0,
        wakeResumeDelay: Double = 1.2,
        unlockResumeDelay: Double = 0.5,
        wakeMissingRetryDelay: Double = 2.0,
        lockPromotionRetryDelay: Double = 0.4,
        postActivationVerifyDelay: Double = 0.35,
        postActivationSecondVerifyDelay: Double = 1.1,
        postResumeVerifyDelay: Double = 0.35,
        postDeactivateRefreshDelay: Double = 0.5,
        paneFocusHysteresisDelay: Double = 0.30
    ) {
        self.readyMinDelay = readyMinDelay
        self.readyTimeout = readyTimeout
        self.spaceEvacuationDelay = spaceEvacuationDelay
        self.firstFrameWatchdogTimeout = firstFrameWatchdogTimeout
        self.stallRecoveryCooldown = stallRecoveryCooldown
        self.captureRetryFirstDelay = captureRetryFirstDelay
        self.captureRetryStepDelay = captureRetryStepDelay
        self.captureRetryWindow = captureRetryWindow
        self.wakeResumeDelay = wakeResumeDelay
        self.unlockResumeDelay = unlockResumeDelay
        self.wakeMissingRetryDelay = wakeMissingRetryDelay
        self.lockPromotionRetryDelay = lockPromotionRetryDelay
        self.postActivationVerifyDelay = postActivationVerifyDelay
        self.postActivationSecondVerifyDelay = postActivationSecondVerifyDelay
        self.postResumeVerifyDelay = postResumeVerifyDelay
        self.postDeactivateRefreshDelay = postDeactivateRefreshDelay
        self.paneFocusHysteresisDelay = paneFocusHysteresisDelay
    }

    public static let live = SplitTiming()
}

/// Injectable runtime environment allowing `SplitManager` to run against live macOS APIs in production
/// or deterministic mocks in `vsplit-selftest` without touching real displays, permissions, or disk config.
@MainActor
public struct SplitRuntimeEnvironment {
    public var hasScreenRecording: () -> Bool
    public var hasAccessibility: () -> Bool
    public var requestScreenRecording: () -> Void
    public var enumeratePhysicalDisplays: (CGDirectDisplayID?) -> [PhysicalDisplay]
    public var isDisplayOnline: (CGDirectDisplayID) -> Bool
    public var isDisplayActive: (CGDirectDisplayID) -> Bool
    public var displayColorSpace: (CGDirectDisplayID) -> CGColorSpace
    public var makeVirtualDisplaySet: () -> any VirtualDisplayManaging
    public var makeTopology: () -> any DisplayTopologyManaging
    public var makeCompositor: (
        _ physical: PhysicalDisplay,
        _ canvasSizePx: CGSize,
        _ paneRectsPx: [CGRect],
        _ layerColorSpace: CGColorSpace?,
        _ config: VSplitConfig
    ) -> (any DisplayCompositor)?
    public var makeCanvasWindow: (
        _ physicalID: CGDirectDisplayID,
        _ compositor: any DisplayCompositor
    ) -> any CanvasWindowControlling
    public var makePaneCapture: (
        _ vd: any VirtualDisplayHandle,
        _ config: VSplitConfig,
        _ canonicalName: CFString?,
        _ queueDepth: Int,
        _ initialThrottledFPS: Double?
    ) -> any PaneCaptureControlling
    public var registerSystemObservers: Bool
    public var enableCursorTrackers: Bool
    public var enableActivityAssertion: Bool
    public var persistConfig: Bool
    public var timing: SplitTiming

    public init(
        hasScreenRecording: @escaping () -> Bool,
        hasAccessibility: @escaping () -> Bool,
        requestScreenRecording: @escaping () -> Void,
        enumeratePhysicalDisplays: @escaping (CGDirectDisplayID?) -> [PhysicalDisplay],
        isDisplayOnline: @escaping (CGDirectDisplayID) -> Bool,
        isDisplayActive: @escaping (CGDirectDisplayID) -> Bool,
        displayColorSpace: @escaping (CGDirectDisplayID) -> CGColorSpace,
        makeVirtualDisplaySet: @escaping () -> any VirtualDisplayManaging,
        makeTopology: @escaping () -> any DisplayTopologyManaging,
        makeCompositor: @escaping (PhysicalDisplay, CGSize, [CGRect], CGColorSpace?, VSplitConfig) -> (any DisplayCompositor)?,
        makeCanvasWindow: @escaping (CGDirectDisplayID, any DisplayCompositor) -> any CanvasWindowControlling,
        makePaneCapture: @escaping (any VirtualDisplayHandle, VSplitConfig, CFString?, Int, Double?) -> any PaneCaptureControlling,
        registerSystemObservers: Bool = true,
        enableCursorTrackers: Bool = true,
        enableActivityAssertion: Bool = true,
        persistConfig: Bool = true,
        timing: SplitTiming = .live
    ) {
        self.hasScreenRecording = hasScreenRecording
        self.hasAccessibility = hasAccessibility
        self.requestScreenRecording = requestScreenRecording
        self.enumeratePhysicalDisplays = enumeratePhysicalDisplays
        self.isDisplayOnline = isDisplayOnline
        self.isDisplayActive = isDisplayActive
        self.displayColorSpace = displayColorSpace
        self.makeVirtualDisplaySet = makeVirtualDisplaySet
        self.makeTopology = makeTopology
        self.makeCompositor = makeCompositor
        self.makeCanvasWindow = makeCanvasWindow
        self.makePaneCapture = makePaneCapture
        self.registerSystemObservers = registerSystemObservers
        self.enableCursorTrackers = enableCursorTrackers
        self.enableActivityAssertion = enableActivityAssertion
        self.persistConfig = persistConfig
        self.timing = timing
    }

    public static let live = SplitRuntimeEnvironment(
        hasScreenRecording: { Permissions.hasScreenRecording },
        hasAccessibility: { Permissions.hasAccessibility },
        requestScreenRecording: { Permissions.requestScreenRecording() },
        enumeratePhysicalDisplays: { DisplayEnumerator.physicalDisplays(includingSimulated: $0) },
        isDisplayOnline: { CGDisplayIsOnline($0) != 0 },
        isDisplayActive: { CGDisplayIsActive($0) != 0 },
        displayColorSpace: { CGDisplayCopyColorSpace($0) },
        makeVirtualDisplaySet: { VirtualDisplaySet() },
        makeTopology: { DisplayTopology() },
        makeCompositor: { physical, canvasSizePx, paneRectsPx, layerColorSpace, config in
            if config.useDirectSurfaceCompositor {
                return DirectSurfaceCompositor(
                    canvasSizePx: canvasSizePx,
                    paneRectsPx: paneRectsPx,
                    refreshRate: physical.refreshRate,
                    displaySyncEnabled: config.displaySyncEnabled,
                    showSeamDivider: config.showSeamDivider
                )
            }
            return MetalCompositor(
                physicalDisplayID: physical.displayID,
                canvasSizePx: canvasSizePx,
                paneRectsPx: paneRectsPx,
                refreshRate: physical.refreshRate,
                colorSpace: layerColorSpace,
                displaySyncEnabled: config.displaySyncEnabled,
                tenBit: config.tenBitColor,
                showSeamDivider: config.showSeamDivider
            )
        },
        makeCanvasWindow: { physicalID, compositor in
            CanvasWindow(physicalDisplayID: physicalID, compositor: compositor)
        },
        makePaneCapture: { vd, config, canonicalName, queueDepth, initialThrottledFPS in
            let needsScaling = (vd.spec.captureWidth != vd.spec.pixelWidth || vd.spec.captureHeight != vd.spec.pixelHeight)
            return PaneCapture(
                paneIndex: vd.spec.index,
                displayID: vd.displayID,
                pixelWidth: vd.spec.captureWidth,
                pixelHeight: vd.spec.captureHeight,
                needsScaling: needsScaling,
                refreshRate: vd.spec.refreshRate,
                tenBit: config.tenBitColor,
                showsCursor: !config.lowLatencyCursor,
                colorSpaceName: canonicalName,
                queueDepth: queueDepth,
                initialThrottledFPS: initialThrottledFPS
            )
        },
        registerSystemObservers: true,
        enableCursorTrackers: true,
        enableActivityAssertion: true,
        persistConfig: true,
        timing: .live
    )
}

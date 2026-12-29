import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics
import CVirtualDisplay
import Foundation
import IOKit.pwr_mgt
import SwiftUI
import VSplitCore
import VSplitUI

// MARK: - Global Carbon Hotkeys (requires no Accessibility permission)

final class GlobalHotKeys {
    private var handlerRef: EventHandlerRef?
    private var refs: [EventHotKeyRef] = []
    private let onToggleSplit: () -> Void
    private let onToggleStats: () -> Void
    private let onRealign: () -> Void
    private let onSelectLayout: (SplitLayout) -> Void

    init(
        onToggleSplit: @escaping () -> Void,
        onToggleStats: @escaping () -> Void,
        onRealign: @escaping () -> Void,
        onSelectLayout: @escaping (SplitLayout) -> Void
    ) {
        self.onToggleSplit = onToggleSplit
        self.onToggleStats = onToggleStats
        self.onRealign = onRealign
        self.onSelectLayout = onSelectLayout
        install()
    }

    deinit {
        for r in refs { UnregisterEventHotKey(r) }
        if let h = handlerRef { RemoveEventHandler(h) }
    }

    private static let hotKeySignature = OSType(0x5653_504C) // 'VSPL'

    private func install() {
        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData, let event else { return OSStatus(eventNotHandledErr) }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard err == noErr else { return err }
                guard hkID.signature == GlobalHotKeys.hotKeySignature else { return OSStatus(eventNotHandledErr) }
                let me = Unmanaged<GlobalHotKeys>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    switch hkID.id {
                    case 1: me.onToggleSplit()
                    case 2: me.onToggleStats()
                    case 3: me.onSelectLayout(.single)
                    case 4: me.onSelectLayout(.even2)
                    case 5: me.onSelectLayout(.even3)
                    case 6: me.onSelectLayout(.quad2x2)
                    case 7: me.onRealign()
                    default: break
                    }
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &handlerRef
        )
        guard status == noErr else {
            Log.warn("hotkeys: InstallEventHandler failed (\(status))")
            return
        }

        let mods = UInt32(controlKey | optionKey | shiftKey)
        let signature = Self.hotKeySignature

        let bindings: [(id: UInt32, key: Int, label: String)] = [
            (1, kVK_ANSI_V, "Ctrl+Opt+Shift+V"),
            (2, kVK_ANSI_S, "Ctrl+Opt+Shift+S"),
            (3, kVK_ANSI_1, "Ctrl+Opt+Shift+1"),
            (4, kVK_ANSI_2, "Ctrl+Opt+Shift+2"),
            (5, kVK_ANSI_3, "Ctrl+Opt+Shift+3"),
            (6, kVK_ANSI_4, "Ctrl+Opt+Shift+4"),
            (7, kVK_ANSI_R, "Ctrl+Opt+Shift+R"),
        ]
        for b in bindings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: signature, id: b.id)
            let st = RegisterEventHotKey(UInt32(b.key), mods, hkID, GetApplicationEventTarget(), 0, &ref)
            if st == noErr, let ref {
                refs.append(ref)
            } else {
                Log.warn("hotkeys: failed to register \(b.label) (status \(st)); another app may own this shortcut")
            }
        }
    }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var manager: SplitManager!
    private var statusItem: NSStatusItem!
    private var panelController: StatusPanelController!
    private var settingsController: SettingsWindowController!
    private var hotKeys: GlobalHotKeys?
    private var stateCancellable: AnyCancellable?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard: avoid two VSplit instances fighting over virtual displays and topology.
        if let bundleID = Bundle.main.bundleIdentifier {
            let myPID = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != myPID && !$0.isTerminated }
            if !others.isEmpty {
                Log.info("VSplit is already running (pid=\(others[0].processIdentifier)); exiting duplicate instance")
                NSApp.terminate(nil)
                return
            }
        }

        Log.info("VSplit v\(UpdateChecker.currentVersion) starting (pid=\(ProcessInfo.processInfo.processIdentifier), \(SystemMetricsSampler.hardwareSummary()), macOS \(ProcessInfo.processInfo.operatingSystemVersionString))")

        installMainMenu()

        manager = SplitManager()
        manager.overlayViewFactory = { mgr in
            PassthroughHostingView(rootView: StatsOverlayView(manager: mgr))
        }

        settingsController = SettingsWindowController(manager: manager)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateStatusIcon(active: false)

        let actions = MenuBarActions(
            openSettings: { [weak self] in self?.settingsController.show() },
            quit: { NSApp.terminate(nil) }
        )
        panelController = StatusPanelController(item: statusItem, manager: manager, actions: actions)
        panelController.shouldHideOnDismiss = { [weak self] in
            !(self?.settingsController.isVisible ?? false)
        }
        manager.hasVisibleStatsUI = { [weak self] in
            (self?.panelController.isVisible ?? false) || (self?.settingsController.isVisible ?? false)
        }

        stateCancellable = manager.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newState in
                self?.updateStatusIcon(active: newState.isActive)
            }

        hotKeys = GlobalHotKeys(
            onToggleSplit: { [weak self] in self?.manager.toggleSplit() },
            onToggleStats: { [weak self] in self?.manager.toggleStatsOverlay() },
            onRealign: { [weak self] in self?.manager.realignDisplays(restartCapture: true) },
            onSelectLayout: { [weak self] layout in
                guard let self else { return }
                let target = self.manager.state.activeInfo?.physical ?? self.manager.selectedDisplay
                self.manager.applyLayout(layout, to: target)
            }
        )

        installSignalHandlers()

        // Evaluate auto-split rules shortly after launch once WindowServer and NSScreen settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.manager.evaluateAutoSplit()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.info("VSplit terminating; cleaning up virtual displays")
        manager?.shutdown()
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let prefs = NSMenuItem(title: "Settings…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        prefs.target = self
        appMenu.addItem(prefs)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit VSplit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func openSettingsFromMenu() {
        settingsController?.show()
    }

    private func installSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let sInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sInt.setEventHandler { NSApp.terminate(nil) }
        sInt.resume()
        sigIntSource = sInt

        let sTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sTerm.setEventHandler { NSApp.terminate(nil) }
        sTerm.resume()
        sigTermSource = sTerm
    }

    private func updateStatusIcon(active: Bool) {
        guard let button = statusItem.button else { return }
        button.image = Self.makeMenuBarIcon(active: active)
        button.image?.isTemplate = true
        button.toolTip = active ? "VSplit — Split Active" : "VSplit"
    }

    /// Crisp vector template icon showing an ultrawide frame divided vertically.
    private static func makeMenuBarIcon(active: Bool) -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            NSColor.labelColor.setStroke()
            NSColor.labelColor.setFill()

            let frame = NSRect(x: 1.5, y: 4.0, width: 17.0, height: 10.5)
            let outline = NSBezierPath(roundedRect: frame, xRadius: 2.2, yRadius: 2.2)
            outline.lineWidth = 1.4
            outline.stroke()

            // Center split divider
            let midX = frame.midX
            let div = NSBezierPath()
            div.move(to: NSPoint(x: midX, y: frame.minY + 0.5))
            div.line(to: NSPoint(x: midX, y: frame.maxY - 0.5))
            div.lineWidth = 1.4
            div.stroke()

            if active {
                let leftFill = NSRect(x: frame.minX + 2.0, y: frame.minY + 2.0, width: (frame.width / 2) - 3.2, height: frame.height - 4.0)
                let rightFill = NSRect(x: midX + 1.2, y: frame.minY + 2.0, width: (frame.width / 2) - 3.2, height: frame.height - 4.0)
                NSBezierPath(roundedRect: leftFill, xRadius: 0.9, yRadius: 0.9).fill()
                NSColor.labelColor.withAlphaComponent(0.55).setFill()
                NSBezierPath(roundedRect: rightFill, xRadius: 0.9, yRadius: 0.9).fill()
            }

            // Minimal monitor stand
            let stand = NSBezierPath()
            stand.move(to: NSPoint(x: 7.5, y: 2.0))
            stand.line(to: NSPoint(x: 12.5, y: 2.0))
            stand.lineWidth = 1.4
            stand.lineCapStyle = .round
            stand.stroke()

            return true
        }
        img.isTemplate = true
        return img
    }
}

// MARK: - CLI Diagnostic & Self-Test Modes

private enum CLIMode {
    static func handleIfNeeded() -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let first = args.first, first.hasPrefix("-") else { return false }

        switch first {
        case "--help", "-h":
            print("""
            VSplit — Split a single ultrawide monitor into independent macOS virtual displays.

            Usage:
              VSplit                               Launch the menu bar app
              VSplit --list-displays               Print connected physical displays & permissions
              VSplit --test-split <layout> [opts]  Run a timed live split test and print FPS/latency stats
                --duration <sec>                   Test duration in seconds (default: 6)
                --simulate-ultrawide <WxH@Hz>      Create a simulated ultrawide target (e.g. 5120x1440@60 or 7680x2160@120)
                --hidpi                            Run the simulated ultrawide at 2x Retina HiDPI
                --animate                          Show an animated window on each virtual display to drive capture FPS
                --vsync                            Enable VSync on CAMetalLayer during the test
                --synthetic-benchmark              Verify virtual displays + topology + Metal compositor without ScreenCaptureKit
            """)
            return true

        case "--list-displays":
            printDisplays()
            return true

        case "--test-split":
            setbuf(stdout, nil)
            let layoutStr = args.count > 1 ? args[1] : "50/50"
            guard let layout = SplitLayout.parse(layoutStr), layout.isSplit else {
                fputs("Invalid layout: \(layoutStr)\n", stderr)
                exit(2)
            }
            var duration: Double = 6.0
            var simSpec: (w: Int, h: Int, hz: Double)?
            var simHiDPI = false
            var animate = false
            var vsync = false
            var directSurface = true
            var decoupledCursor = true
            var adaptivePacingHz: Double? = nil
            var directScanout = false
            var cap60Hz = false
            var cursorTest = false
            var syntheticBench = false
            var i = 2
            while i < args.count {
                switch args[i] {
                case "--duration":
                    guard i + 1 < args.count, let d = Double(args[i + 1]), d.isFinite, d > 0 else {
                        fputs("Invalid --duration value\n", stderr)
                        exit(2)
                    }
                    duration = d
                    i += 1
                case "--simulate-ultrawide":
                    guard i + 1 < args.count, let parsed = parseSimSpec(args[i + 1]) else {
                        fputs("Invalid --simulate-ultrawide value (expected WxH or WxH@Hz, e.g. 5120x1440@120)\n", stderr)
                        exit(2)
                    }
                    simSpec = parsed
                    i += 1
                case "--hidpi":
                    simHiDPI = true
                case "--animate":
                    animate = true
                case "--vsync":
                    vsync = true
                case "--direct-surface":
                    directSurface = true
                case "--metal-compositor":
                    directSurface = false
                case "--metal-cursor":
                    decoupledCursor = false
                case "--layer-cursor":
                    decoupledCursor = true
                case "--adaptive-60hz":
                    adaptivePacingHz = 60.0
                case "--adaptive-30hz":
                    adaptivePacingHz = 30.0
                case "--direct-scanout":
                    directScanout = true
                case "--cap-60hz":
                    cap60Hz = true
                case "--cursor-test":
                    cursorTest = true
                case "--synthetic-benchmark":
                    syntheticBench = true
                default:
                    fputs("Unknown argument: \(args[i])\n", stderr)
                    exit(2)
                }
                i += 1
            }
            if syntheticBench {
                runSyntheticBenchmark(layout: layout, duration: duration, simSpec: simSpec, simHiDPI: simHiDPI, vsync: vsync)
            } else {
                runTestSplit(
                    layout: layout,
                    duration: duration,
                    simSpec: simSpec,
                    simHiDPI: simHiDPI,
                    animate: animate,
                    vsync: vsync,
                    directSurface: directSurface,
                    decoupledCursor: decoupledCursor,
                    adaptivePacingHz: adaptivePacingHz,
                    directScanout: directScanout,
                    cap60Hz: cap60Hz,
                    cursorTest: cursorTest
                )
            }
            return true

        default:
            return false
        }
    }

    private static func parseSimSpec(_ str: String) -> (Int, Int, Double)? {
        let parts = str.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2, !parts[0].isEmpty else { return nil }
        let dims = parts[0].lowercased().split(separator: "x", omittingEmptySubsequences: false)
        guard dims.count == 2,
              let w = Int(dims[0]), let h = Int(dims[1]),
              w >= 640, h >= 480, w <= 16384, h <= 16384 else { return nil }
        let hz: Double
        if parts.count == 2 {
            guard !parts[1].isEmpty, let parsedHz = Double(parts[1]), parsedHz.isFinite else { return nil }
            hz = parsedHz
        } else {
            hz = 60.0
        }
        guard hz >= 24.0 && hz <= 480.0 else { return nil }
        return (w, h, hz)
    }

    private static func printDisplays() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        print("Screen Recording permission: \(Permissions.hasScreenRecording ? "GRANTED" : "NOT GRANTED")")
        print("Accessibility permission:    \(Permissions.hasAccessibility ? "GRANTED" : "NOT GRANTED")")
        let displays = DisplayEnumerator.physicalDisplays()
        print("Physical displays (\(displays.count)):")
        for d in displays {
            let tag = d.isBuiltIn ? "built-in" : (d.isUltrawide ? "ULTRAWIDE" : "external")
            print("  id=\(d.displayID) [\(tag)] \"\(d.name)\" \(d.resolutionSummary) (\(d.pointSummary), aspect=\(String(format: "%.2f", d.aspectRatio)), origin=(\(Int(d.bounds.minX)),\(Int(d.bounds.minY))), uuid=\(d.uuid))")
        }
    }

    private static func runSyntheticBenchmark(
        layout: SplitLayout,
        duration: Double,
        simSpec: (w: Int, h: Int, hz: Double)?,
        simHiDPI: Bool,
        vsync: Bool
    ) {
        Log.echoToStderr = true
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let spec = simSpec ?? (w: 7680, h: 2160, hz: 120.0)
        let scale = simHiDPI ? 2 : 1
        let pointW = spec.w / scale
        let pointH = spec.h / scale

        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue.global(qos: .userInteractive)
        desc.name = "Simulated Ultrawide"
        desc.maxPixelsWide = UInt32(spec.w)
        desc.maxPixelsHigh = UInt32(spec.h)
        desc.sizeInMillimeters = CGSize(width: 1396, height: 393)
        desc.vendorID = 0x5654
        desc.productID = 0x9999
        desc.serialNum = 0x0001
        var wakeAssertion: IOPMAssertionID = 0
        if IOPMAssertionDeclareUserActivity("VSplit benchmark wake" as CFString, kIOPMUserActiveLocal, &wakeAssertion) == kIOReturnSuccess,
           wakeAssertion != 0 {
            IOPMAssertionRelease(wakeAssertion)
        }

        guard let simDisplay = CGVirtualDisplay(descriptor: desc) else {
            fputs("ERROR: CGVirtualDisplay init failed for simulated ultrawide\n", stderr)
            exit(1)
        }
        let s = CGVirtualDisplaySettings()
        s.hiDPI = simHiDPI ? 1 : 0
        var simModes = [CGVirtualDisplayMode(width: UInt32(pointW), height: UInt32(pointH), refreshRate: spec.hz)]
        if abs(spec.hz - 60.0) >= 1.0 {
            simModes.append(CGVirtualDisplayMode(width: UInt32(pointW), height: UInt32(pointH), refreshRate: 60.0))
        }
        s.modes = simModes
        guard simDisplay.apply(s) else {
            fputs("ERROR: applySettings failed for simulated ultrawide\n", stderr)
            exit(1)
        }
        let simID = simDisplay.displayID
        print("Created simulated physical ultrawide id=\(simID) \(spec.w)x\(spec.h) @\(scale)x \(Int(spec.hz))Hz")

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            var ids = [CGDirectDisplayID](repeating: 0, count: 16)
            var cnt: UInt32 = 0
            CGGetOnlineDisplayList(16, &ids, &cnt)
            for id in ids.prefix(Int(cnt)) {
                print("  online display id=\(id) active=\(CGDisplayIsActive(id)) asleep=\(CGDisplayIsAsleep(id)) mirrors=\(CGDisplayMirrorsDisplay(id)) vendor=0x\(String(CGDisplayVendorNumber(id), radix: 16)) bounds=\(CGDisplayBounds(id))")
            }

            // Explicitly pick high refresh mode on the simulated physical monitor too.
            let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
            if let modes = CGDisplayCopyAllDisplayModes(simID, opts) as? [CGDisplayMode],
               let best = modes.first(where: { $0.width == pointW && $0.height == pointH && $0.pixelWidth == spec.w && abs($0.refreshRate - spec.hz) < 1.5 }) {
                var cfg: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&cfg) == .success {
                    CGConfigureDisplayWithDisplayMode(cfg, simID, best, nil)
                    CGCompleteDisplayConfiguration(cfg, .forSession)
                }
            }

            let list = DisplayEnumerator.physicalDisplays(includingSimulated: simID)
            guard let target = list.first(where: { $0.displayID == simID }) else {
                fputs("ERROR: simulated ultrawide id=\(simID) not found in DisplayEnumerator (found \(list.map(\.displayID)))\n", stderr)
                _ = simDisplay
                exit(1)
            }
            print("Enumerated target: \"\(target.name)\" \(target.resolutionSummary) (\(target.pointSummary)) ultrawide=\(target.isUltrawide)")

            let panes = SplitPlanner.plan(
                pointWidth: target.pointWidth,
                pointHeight: target.pointHeight,
                canvasPixelWidth: target.pixelWidth,
                canvasPixelHeight: target.pixelHeight,
                scale: target.backingScale,
                refreshRate: target.refreshRate,
                physicalSizeMM: target.sizeInMillimeters,
                layout: layout
            )
            let vset = VirtualDisplaySet()
            guard let virtuals = vset.create(specs: panes) else {
                fputs("ERROR: failed to create split virtual displays\n", stderr)
                _ = simDisplay
                exit(1)
            }

            let topology = DisplayTopology()
            let cursorGuard = CursorGuard()

            vset.waitUntilReady(minDelay: 0.3, timeout: 4.0) {
                for vd in virtuals { vd.selectBestMode() }
                let topoOK = topology.applySplitArrangement(physical: target, virtuals: virtuals)
                print("Topology applied: \(topoOK)")
                print("  Physical parked bounds: \(CGDisplayBounds(target.displayID))")
                for vd in virtuals {
                    let m = CGDisplayCopyDisplayMode(vd.displayID)
                    print("  Virtual '\(vd.spec.name)' id=\(vd.displayID) bounds=\(CGDisplayBounds(vd.displayID)) mode=\(m?.width ?? 0)x\(m?.height ?? 0) px=\(m?.pixelWidth ?? 0)x\(m?.pixelHeight ?? 0) @\(Int((m?.refreshRate ?? 0).rounded()))Hz")
                }

                // Verify CursorGuard rescues cursor if placed on parked physical display.
                let pb = CGDisplayBounds(target.displayID)
                CGWarpMouseCursorPosition(CGPoint(x: pb.midX, y: pb.midY))
                cursorGuard.start(physicalID: target.displayID, virtualIDs: virtuals.map(\.displayID))
                let afterCursor = CGEvent(source: nil)?.location ?? .zero
                let rescued = virtuals.contains(where: { CGDisplayBounds($0.displayID).contains(afterCursor) })
                print("CursorGuard rescue test: cursor=\(afterCursor) insideVirtual=\(rescued)")

                // Spin up real MetalCompositor + CanvasWindow and feed zero-copy IOSurface BGRA frames at target Hz.
                guard let comp = MetalCompositor(
                    physicalDisplayID: target.displayID,
                    canvasSizePx: CGSize(width: target.pixelWidth, height: target.pixelHeight),
                    paneRectsPx: panes.map(\.canvasRectPx),
                    refreshRate: target.refreshRate,
                    colorSpace: CGDisplayCopyColorSpace(target.displayID),
                    displaySyncEnabled: vsync,
                    tenBit: false,
                    showSeamDivider: true
                ) else {
                    fputs("ERROR: MetalCompositor init failed\n", stderr)
                    exit(1)
                }

                let window = CanvasWindow(physicalDisplayID: target.displayID, compositor: comp)
                window.syncToPhysicalScreen()

                // Allocate one IOSurface-backed BGRA pixel buffer per pane.
                var paneBufs: [CVPixelBuffer] = []
                for p in panes {
                    var pbOut: CVPixelBuffer?
                    let attrs: [CFString: Any] = [
                        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                        kCVPixelBufferWidthKey: p.pixelWidth,
                        kCVPixelBufferHeightKey: p.pixelHeight,
                        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                        kCVPixelBufferMetalCompatibilityKey: true,
                    ]
                    CVPixelBufferCreate(nil, p.pixelWidth, p.pixelHeight, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOut)
                    if let buf = pbOut { paneBufs.append(buf) }
                }

                var samples: [CompositorStats] = []
                comp.onStats = { st in
                    samples.append(st)
                    print(String(
                        format: "metal-bench: composite=%.1f fps panes=[%@] glass-latency=%.2f ms (p95 %.2f ms) dropped=%d",
                        st.compositeFPS,
                        st.paneFPS.map { String(format: "%.1f", $0) }.joined(separator: ", "),
                        st.medianLatencyMs,
                        st.p95LatencyMs,
                        st.droppedFrames
                    ))
                }

                let targetHz = max(30.0, target.refreshRate)
                let feedTimer = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue.global(qos: .userInteractive))
                feedTimer.schedule(deadline: .now(), repeating: .nanoseconds(Int(1_000_000_000.0 / targetHz)), leeway: .microseconds(250))
                feedTimer.setEventHandler {
                    let t = CACurrentMediaTime()
                    for (idx, buf) in paneBufs.enumerated() {
                        comp.submitFrame(paneIndex: idx, pixelBuffer: buf, capturedSec: t)
                    }
                }
                feedTimer.resume()

                DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
                    feedTimer.cancel()
                    cursorGuard.stop()
                    comp.stop()
                    window.orderOut(nil)
                    window.close()
                    vset.destroyAll()
                    topology.restorePhysicalOrigin(displayID: target.displayID)

                    let valid = samples.filter { $0.compositeFPS > 0 }
                    if !valid.isEmpty {
                        let avgFPS = valid.map(\.compositeFPS).reduce(0, +) / Double(valid.count)
                        let avgMed = valid.map(\.medianLatencyMs).reduce(0, +) / Double(valid.count)
                        let avgP95 = valid.map(\.p95LatencyMs).reduce(0, +) / Double(valid.count)
                        print(String(format: "SUMMARY (%dx%d %@ vsync=%@): avg=%.1f fps, median=%.2f ms, p95=%.2f ms",
                                     target.pixelWidth, target.pixelHeight, layout.shortTitle, vsync ? "on" : "off",
                                     avgFPS, avgMed, avgP95))
                    }
                    withExtendedLifetime(simDisplay) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        }

        app.run()
    }

    private static func runTestSplit(
        layout: SplitLayout,
        duration: Double,
        simSpec: (w: Int, h: Int, hz: Double)?,
        simHiDPI: Bool,
        animate: Bool,
        vsync: Bool,
        directSurface: Bool,
        decoupledCursor: Bool,
        adaptivePacingHz: Double?,
        directScanout: Bool,
        cap60Hz: Bool,
        cursorTest: Bool
    ) {
        Log.echoToStderr = true
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        var simDisplay: CGVirtualDisplay?
        var simulatedID: CGDirectDisplayID?

        if let sim = simSpec {
            let scale = simHiDPI ? 2 : 1
            let pointW = sim.w / scale
            let pointH = sim.h / scale
            let desc = CGVirtualDisplayDescriptor()
            desc.queue = DispatchQueue.global(qos: .userInteractive)
            desc.name = "Simulated Ultrawide"
            desc.maxPixelsWide = UInt32(sim.w)
            desc.maxPixelsHigh = UInt32(sim.h)
            desc.sizeInMillimeters = CGSize(width: 1390, height: 390)
            desc.vendorID = 0x5654 // Distinct from VSplit's own 0x5653 so it acts like a physical monitor
            desc.productID = 0x9999
            desc.serialNum = 0x0001
            guard let vd = CGVirtualDisplay(descriptor: desc) else {
                fputs("Failed to create simulated ultrawide display\n", stderr)
                exit(1)
            }
            let s = CGVirtualDisplaySettings()
            s.hiDPI = simHiDPI ? 1 : 0
            s.modes = [CGVirtualDisplayMode(width: UInt32(pointW), height: UInt32(pointH), refreshRate: sim.hz)]
            guard vd.apply(s) else {
                fputs("Failed to apply settings to simulated ultrawide display\n", stderr)
                exit(1)
            }
            simDisplay = vd
            simulatedID = vd.displayID
            print("Created simulated physical ultrawide id=\(vd.displayID) \(sim.w)x\(sim.h) @\(scale)x \(Int(sim.hz))Hz")
            Thread.sleep(forTimeInterval: 0.7)
        }

        var cfg = VSplitConfig()
        cfg.useDirectSurfaceCompositor = directSurface
        cfg.displaySyncEnabled = vsync
        cfg.decoupledCursorLayer = decoupledCursor
        cfg.adaptivePanePacing = (adaptivePacingHz != nil)
        cfg.directColorScanout = directScanout
        cfg.virtualRefreshCap = cap60Hz ? .hz60 : .native
        cfg.showStatsOverlay = false
        cfg.gatherWindowsOnActivate = false

        @MainActor final class TestRunState {
            var testWindows: [NSWindow] = []
            var animTimer: Timer?
            var cursorTimer: Timer?
            var statsSamples: [CompositorStats] = []
            var startedAnim = false
            var startedCursor = false
            var cursorTick: Double = 0
        }

        DispatchQueue.main.async {
            let runState = TestRunState()
            let mgr = SplitManager(config: cfg)
            if let capHz = adaptivePacingHz {
                mgr.unfocusedPaneCapHz = capHz
            }
            mgr.simulatedPhysicalID = simulatedID
            mgr.refreshDisplays()

            guard let target = (simulatedID != nil
                                ? mgr.physicalDisplays.first(where: { $0.displayID == simulatedID })
                                : mgr.physicalDisplays.first) else {
                fputs("No target physical display found\n", stderr)
                _ = simDisplay
                exit(1)
            }

            print("Target display: \"\(target.name)\" id=\(target.displayID) \(target.resolutionSummary) (\(target.pointSummary))")
            mgr.activate(display: target, layout: layout, saveProfile: false)

            // Wait for activation, optionally spin up animated stress views on each virtual display.
            let poll = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { t in
                MainActor.assumeIsolated {
                    if case .active(let info) = mgr.state {
                        if animate && !runState.startedAnim {
                            runState.startedAnim = true
                            for vid in info.virtualDisplayIDs {
                                let b = CGDisplayBounds(vid)
                                let primaryH = CGDisplayBounds(CGMainDisplayID()).height
                                let rect = NSRect(x: b.minX + 40, y: primaryH - b.maxY + 40, width: min(600, b.width - 80), height: min(400, b.height - 80))
                                let w = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
                                w.title = "VSplit Load Test (\(vid))"
                                let v = AnimatedLoadView(frame: NSRect(origin: .zero, size: rect.size))
                                w.contentView = v
                                w.orderFrontRegardless()
                                runState.testWindows.append(w)
                            }
                            runState.animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { _ in
                                MainActor.assumeIsolated {
                                    for w in runState.testWindows { (w.contentView as? AnimatedLoadView)?.step() }
                                }
                            }
                        }
                        if cursorTest && !runState.startedCursor {
                            runState.startedCursor = true
                            let vBounds = info.virtualDisplayIDs.map { CGDisplayBounds($0) }
                            let union = vBounds.reduce(CGRect.null) { $0.union($1) }
                            runState.cursorTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in
                                MainActor.assumeIsolated {
                                    runState.cursorTick += 1
                                    let t = (sin(runState.cursorTick * 0.08) + 1.0) * 0.5
                                    let x = union.minX + 40 + t * max(1, union.width - 80)
                                    let y = union.midY + sin(runState.cursorTick * 0.13) * min(180, union.height * 0.25)
                                    CGWarpMouseCursorPosition(CGPoint(x: x, y: y))
                                    CGAssociateMouseAndMouseCursorPosition(1)
                                }
                            }
                        }
                        if mgr.stats.compositeFPS > 0 && runState.statsSamples.last != mgr.stats {
                            runState.statsSamples.append(mgr.stats)
                            let s = mgr.stats
                            print(String(
                                format: "stats: composite=%.1f fps panes=[%@] latency=%.2f ms (p95 %.2f ms) dropped=%d",
                                s.compositeFPS,
                                s.paneFPS.map { String(format: "%.1f", $0) }.joined(separator: ", "),
                                s.medianLatencyMs,
                                s.p95LatencyMs,
                                s.droppedFrames
                            ))
                        }
                    } else if case .needsScreenRecording = mgr.state {
                        fputs("ERROR: Screen Recording permission is not granted for this process.\n", stderr)
                        t.invalidate()
                        mgr.deactivate(restoreOrigin: true, clearStandby: true)
                        _ = simDisplay
                        exit(3)
                    } else if case .error(let msg) = mgr.state {
                        fputs("ERROR: \(msg)\n", stderr)
                        t.invalidate()
                        mgr.deactivate(restoreOrigin: true, clearStandby: true)
                        _ = simDisplay
                        exit(1)
                    }
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 1.5) {
                poll.invalidate()
                runState.animTimer?.invalidate()
                runState.cursorTimer?.invalidate()
                for w in runState.testWindows { w.close() }
                runState.testWindows.removeAll()

                if case .active(let info) = mgr.state {
                    print("\n=== Final Topology ===")
                    print("Physical parked bounds: \(CGDisplayBounds(info.physical.displayID))")
                    for vid in info.virtualDisplayIDs {
                        let m = CGDisplayCopyDisplayMode(vid)
                        print("Virtual \(vid): bounds=\(CGDisplayBounds(vid)) mode=\(m?.width ?? 0)x\(m?.height ?? 0)px=\(m?.pixelWidth ?? 0)x\(m?.pixelHeight ?? 0)@\(Int((m?.refreshRate ?? 0).rounded()))Hz")
                    }
                }
                if !runState.statsSamples.isEmpty {
                    let avgFPS = runState.statsSamples.map(\.compositeFPS).reduce(0, +) / Double(runState.statsSamples.count)
                    let avgLat = runState.statsSamples.map(\.medianLatencyMs).reduce(0, +) / Double(runState.statsSamples.count)
                    print(String(format: "Summary (%d samples): avg composite=%.1f fps, avg median latency=%.2f ms", runState.statsSamples.count, avgFPS, avgLat))
                }
                mgr.deactivate(restoreOrigin: true, clearStandby: true)
                _ = simDisplay
                simDisplay = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    NSApp.terminate(nil)
                }
            }
        }

        app.run()
    }
}

private final class AnimatedLoadView: NSView {
    private var tick: CGFloat = 0
    private let boxLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        boxLayer.backgroundColor = NSColor.systemOrange.cgColor
        boxLayer.cornerRadius = 16
        boxLayer.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull()]
        layer?.addSublayer(boxLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func step() {
        tick += 1
        let bg = NSColor(calibratedHue: (tick.truncatingRemainder(dividingBy: 360)) / 360.0, saturation: 0.55, brightness: 0.25, alpha: 1).cgColor
        let phase = (tick.truncatingRemainder(dividingBy: 120)) / 120.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = bg
        boxLayer.frame = CGRect(x: phase * max(0, bounds.width - 120), y: bounds.midY - 60, width: 120, height: 120)
        CATransaction.commit()
    }
}

// MARK: - Main Entry Point

// When relaunched by VSplit's 1-click self-updater, wait briefly for the old process to finish exiting
// before initializing the status bar item, global hotkeys, and virtual displays.
if let idx = CommandLine.arguments.firstIndex(of: "--wait-for-pid"),
   idx + 1 < CommandLine.arguments.count,
   let oldPID = pid_t(CommandLine.arguments[idx + 1]),
   oldPID > 1,
   oldPID != ProcessInfo.processInfo.processIdentifier {
    for _ in 0..<100 {
        if kill(oldPID, 0) != 0 && errno == ESRCH {
            break
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
}

if !CLIMode.handleIfNeeded() {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

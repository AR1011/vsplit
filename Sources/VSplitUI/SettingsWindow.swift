import AppKit
import SwiftUI
import VSplitCore

/// Hosts VSplit's native macOS Settings window.
@MainActor
public final class SettingsWindowController {
    private var window: NSWindow?
    private let manager: SplitManager

    public init(manager: SplitManager) {
        self.manager = manager
    }

    public var isVisible: Bool { window?.isVisible == true }

    public func show() {
        manager.refreshDisplays()
        manager.syncPublishedStats()
        if let window {
            ensureWindowOffParkedDisplay(window)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsRootView(manager: manager)
        let host = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: host)
        w.title = "VSplit Settings"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.minSize = NSSize(width: 440, height: 420)
        w.maxSize = NSSize(width: 680, height: 1100)
        w.setContentSize(NSSize(width: 520, height: 580))
        w.center()
        ensureWindowOffParkedDisplay(w)
        w.isReleasedWhenClosed = false
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }

    /// Prevents the reused Settings window from opening hidden behind CanvasWindow on the parked physical display.
    private func ensureWindowOffParkedDisplay(_ window: NSWindow) {
        guard let parkedID = manager.parkedPhysicalDisplayID else { return }
        let parkedCocoa = CanvasWindow.liveCocoaFrame(for: parkedID)
        if window.frame.intersects(parkedCocoa) {
            let safeScreen = NSScreen.screens.first { s in
                let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                return id != parkedID
            } ?? NSScreen.main
            if let vf = safeScreen?.visibleFrame {
                let x = vf.midX - window.frame.width / 2
                let y = vf.midY - window.frame.height / 2
                window.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
            }
        }
    }
}

public struct SettingsRootView: View {
    @ObservedObject var manager: SplitManager
    @State private var launchAtLogin: Bool
    @State private var loginItemError: String?
    @State private var customPaneCount: Int = 2
    @State private var customSplit1: Double = 0.60
    @State private var customSplit2: Double = 0.50
    @State private var customSplit4: Double = 0.52
    @State private var copiedDiagnostics: Bool = false
    private let previewMode: Bool

    public init(manager: SplitManager, previewLaunchAtLogin: Bool? = nil) {
        self.manager = manager
        self.previewMode = previewLaunchAtLogin != nil
        _launchAtLogin = State(initialValue: previewLaunchAtLogin ?? Permissions.launchAtLoginEnabled)
    }

    public var body: some View {
        Form {
            // Displays & Hot-Plug Automation
            Section {
                Toggle("Auto-split newly connected ultrawides", isOn: Binding(
                    get: { manager.config.autoSplitNewUltrawides },
                    set: { val in manager.updateConfig { $0.autoSplitNewUltrawides = val } }
                ))

                Picker("Default ultrawide layout", selection: Binding(
                    get: {
                        let current = manager.config.defaultUltrawideLayout
                        return SplitLayout.presets.filter(\.isSplit).contains(current) ? current : .even2
                    },
                    set: { val in manager.updateConfig { $0.defaultUltrawideLayout = val } }
                )) {
                    ForEach(SplitLayout.presets.filter(\.isSplit), id: \.id) { layout in
                        Text(layout.detailTitle).tag(layout)
                    }
                }

                ForEach(manager.physicalDisplays) { display in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(display.name).font(.system(size: 13, weight: .medium))
                            Text(display.resolutionSummary)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("Auto-split", isOn: Binding(
                            get: { manager.isAutoSplitEnabled(for: display) },
                            set: { on in manager.setAutoSplit(on, for: display) }
                        ))
                        .toggleStyle(VSplitSwitch())
                        .controlSize(.small)
                    }
                }
            } header: {
                Text("Displays & Hot-Plug")
            } footer: {
                Text("When you unplug your ultrawide, VSplit immediately removes its virtual displays so your windows return to your MacBook screen. Plugging it back in restores your layout automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Custom Split Ratio
            Section {
                Picker("Virtual displays", selection: $customPaneCount) {
                    Text("2 Monitors").tag(2)
                    Text("3 Monitors").tag(3)
                    Text("4 Monitors").tag(4)
                }
                .pickerStyle(.segmented)

                if customPaneCount == 2 {
                    HStack {
                        Text("Left \(Int((customSplit1 * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 72, alignment: .leading)
                        Slider(value: $customSplit1, in: 0.25...0.75, step: 0.05)
                        Text("Right \(Int(((1 - customSplit1) * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 76, alignment: .trailing)
                    }
                } else if customPaneCount == 3 {
                    HStack {
                        Text("Center \(Int((customSplit2 * 100).rounded()))%")
                            .monospacedDigit()
                            .frame(width: 82, alignment: .leading)
                        Slider(value: $customSplit2, in: 0.34...0.66, step: 0.02)
                        let side = Int((((1 - customSplit2) / 2) * 100).rounded())
                        Text("Sides \(side)%")
                            .monospacedDigit()
                            .frame(width: 70, alignment: .trailing)
                    }
                } else {
                    HStack {
                        let innerEach = Int(((customSplit4 / 2) * 100).rounded())
                        let outerEach = Int((((1 - customSplit4) / 2) * 100).rounded())
                        Text("Inner \(innerEach)%×2")
                            .monospacedDigit()
                            .frame(width: 82, alignment: .leading)
                        Slider(value: $customSplit4, in: 0.40...0.64, step: 0.04)
                        Text("Outer \(outerEach)%×2")
                            .monospacedDigit()
                            .frame(width: 82, alignment: .trailing)
                    }
                }

                HStack(spacing: 12) {
                    MiniSplitPreview(layout: customLayout, selected: true)
                        .frame(width: 110, height: 32)
                    Spacer()
                    let target = manager.selectedDisplay
                    let feasible = target.map { manager.isLayoutFeasible(customLayout, for: $0) } ?? false
                    VStack(alignment: .trailing, spacing: 2) {
                        Button("Apply Custom Split") {
                            manager.updateConfig { $0.customRatios = customLayout.normalizedRatios }
                            manager.applyLayout(customLayout)
                        }
                        .disabled(!feasible)
                        if let target {
                            Text("Target: \(target.name)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Custom Ratio")
            }

            // Performance & Metal Rendering
            Section {
                Toggle(isOn: Binding(
                    get: { manager.config.useDirectSurfaceCompositor },
                    set: { val in manager.updateConfig { $0.useDirectSurfaceCompositor = val } }
                )) {
                    Text("Zero-Metal direct IOSurface scanout")
                    Text("Binds each virtual display directly to a Core Animation hardware layer (0% VSplit GPU, -88 MB VRAM, zero drawable stalls).")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                Toggle(isOn: Binding(
                    get: { manager.config.adaptivePanePacing },
                    set: { val in manager.updateConfig { $0.adaptivePanePacing = val } }
                )) {
                    Text("Adaptive unfocused-pane pacing")
                    Text("Keeps the pane under your cursor at full native refresh rate while softly capping background panes to 60 Hz.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                Toggle(isOn: Binding(
                    get: { manager.config.lowLatencyCursor },
                    set: { val in manager.updateConfig { $0.lowLatencyCursor = val } }
                )) {
                    Text("Zero-latency cursor")
                    Text("Draws the pointer directly on the canvas instead of baking it into ScreenCaptureKit frames.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                if manager.config.lowLatencyCursor {
                    Toggle(isOn: Binding(
                        get: { manager.config.decoupledCursorLayer },
                        set: { val in manager.updateConfig { $0.decoupledCursorLayer = val } }
                    )) {
                        Text("Hardware cursor layer (zero idle GPU redraws)")
                        Text("Moves the pointer in an independent Core Animation layer so moving the mouse on a static desktop uses 0% GPU.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }

                Picker("Virtual display refresh rate", selection: Binding(
                    get: { manager.config.virtualRefreshCap },
                    set: { val in manager.updateConfig { $0.virtualRefreshCap = val } }
                )) {
                    ForEach(VirtualRefreshCap.allCases, id: \.self) { cap in
                        Text(cap.title).tag(cap)
                    }
                }

                Toggle(isOn: Binding(
                    get: { manager.config.matchNativePanelPixels },
                    set: { val in manager.updateConfig { $0.matchNativePanelPixels = val } }
                )) {
                    Text("Match native panel pixels on scaled HiDPI")
                    Text("Avoids oversampling scaled HiDPI modes beyond the monitor's physical pixels (~55% less GPU bandwidth).")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                Toggle(isOn: Binding(
                    get: { !manager.config.displaySyncEnabled },
                    set: { lowLatency in manager.updateConfig { $0.displaySyncEnabled = !lowLatency } }
                )) {
                    Text("Ultra-low latency Metal present")
                    Text("Presents frames without waiting for VSync (~4 ms vs ~14 ms). Turn off if you notice tearing.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                Toggle(isOn: Binding(
                    get: { manager.config.directColorScanout },
                    set: { val in manager.updateConfig { $0.directColorScanout = val } }
                )) {
                    Text("Direct color scanout (wide-gamut fast path)")
                    Text("Bypasses WindowServer color-matching shaders for lowest latency. Turn off for strict ICC color accuracy.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                Toggle(isOn: Binding(
                    get: { manager.config.tenBitColor },
                    set: { val in manager.updateConfig { $0.tenBitColor = val } }
                )) {
                    Text("10-bit wide color (Display P3)")
                    Text("Higher color precision for wide-gamut panels; uses slightly more GPU memory bandwidth.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                Toggle(isOn: Binding(
                    get: { manager.config.showSeamDivider },
                    set: { val in manager.updateConfig { $0.showSeamDivider = val } }
                )) {
                    Text("Show subtle seam divider")
                    Text("Draws a thin 2 px dark hairline between virtual monitors.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                Toggle(isOn: Binding(
                    get: { manager.config.cursorGuardEnabled },
                    set: { val in manager.updateConfig { $0.cursorGuardEnabled = val } }
                )) {
                    Text("Cursor guard")
                    Text("Prevents the pointer from drifting onto the parked physical display. Hold ⌃⌥⇧ to bypass.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                Toggle(isOn: Binding(
                    get: { manager.config.gatherWindowsOnActivate },
                    set: { val in manager.updateConfig { $0.gatherWindowsOnActivate = val } }
                )) {
                    Text("Move existing windows into panes on activation")
                    Text("Requires Accessibility permission.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            } header: {
                Text("Performance & Behavior")
            }

            // Permissions & General
            Section {
                SettingsPermissionRow(
                    title: "Screen Recording",
                    detail: "Required to capture virtual displays with ScreenCaptureKit.",
                    granted: manager.hasScreenRecording
                ) {
                    Permissions.requestScreenRecording()
                    Permissions.openScreenRecordingSettings()
                }

                SettingsPermissionRow(
                    title: "Accessibility",
                    detail: "Recommended. Automatically rescues Finder, Chrome, and existing windows off the parked physical monitor.",
                    granted: manager.hasAccessibility
                ) {
                    Permissions.requestAccessibility()
                    Permissions.openAccessibilitySettings()
                }

                Toggle("Launch VSplit at login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { on in
                        do {
                            try Permissions.setLaunchAtLogin(on)
                            launchAtLogin = Permissions.launchAtLoginEnabled
                            loginItemError = nil
                        } catch {
                            loginItemError = error.localizedDescription
                            launchAtLogin = Permissions.launchAtLoginEnabled
                        }
                    }
                ))

                if let err = loginItemError {
                    Text(err).font(.caption).foregroundStyle(.orange)
                }

                LabeledContent("Toggle Split / Stats / Re-align") {
                    Text("⌃⌥⇧V · ⌃⌥⇧S · ⌃⌥⇧R").monospaced()
                }
                LabeledContent("Quick Layouts (1 / 2 / 3 / 2×2)") {
                    Text("⌃⌥⇧1 – ⌃⌥⇧4").monospaced()
                }

                Toggle("Check for updates on launch", isOn: Binding(
                    get: { manager.config.checkUpdatesOnLaunch },
                    set: { val in manager.updateConfig { $0.checkUpdatesOnLaunch = val } }
                ))

                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Updates (v\(UpdateChecker.currentVersion))")
                            .font(.system(size: 12))
                        switch manager.updateInstallState {
                        case .downloading:
                            Text("Downloading update…")
                                .font(.system(size: 11)).foregroundStyle(Color.accentColor)
                        case .verifying:
                            Text("Verifying signature & notarization…")
                                .font(.system(size: 11)).foregroundStyle(Color.accentColor)
                        case .installing:
                            Text("Installing and relaunching…")
                                .font(.system(size: 11)).foregroundStyle(Color.accentColor)
                        case .failed(let msg):
                            Text(msg)
                                .font(.system(size: 11)).foregroundStyle(.orange)
                        case .idle:
                            if let status = manager.updateStatus {
                                switch status {
                                case .upToDate:
                                    Text("You're up to date.")
                                        .font(.system(size: 11)).foregroundStyle(.secondary)
                                case .updateAvailable(let latest, _, _, _, _):
                                    Text("VSplit \(latest) is available.")
                                        .font(.system(size: 11)).foregroundStyle(Color.accentColor)
                                case .failed(let msg):
                                    Text(msg)
                                        .font(.system(size: 11)).foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    Spacer()
                    if manager.updateInstallState == .downloading
                        || manager.updateInstallState == .verifying
                        || manager.updateInstallState == .installing {
                        ProgressView().controlSize(.small)
                    } else if case .updateAvailable(_, _, let pageURL, let zipURL, let shaURL) = manager.updateStatus {
                        if case .failed = manager.updateInstallState {
                            Button("Download…") { NSWorkspace.shared.open(pageURL) }
                        } else if zipURL != nil, shaURL != nil, UpdateChecker.canSelfUpdate {
                            Button("Install & Relaunch") {
                                manager.installAvailableUpdate()
                            }
                        } else {
                            Button("Download…") { NSWorkspace.shared.open(pageURL) }
                        }
                    } else if manager.checkingUpdates {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Check for Updates…") {
                            manager.checkForUpdates()
                        }
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Diagnostics")
                            .font(.system(size: 12))
                        Text("Copies redacted topology, modes, and recent log lines for bug reports.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(copiedDiagnostics ? "Copied!" : "Copy Diagnostics") {
                        let report = DiagnosticsExporter.generateReport(manager: manager)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                        copiedDiagnostics = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            copiedDiagnostics = false
                        }
                    }
                    Button("Reveal Log") {
                        NSWorkspace.shared.activateFileViewerSelecting([Log.logURL])
                    }
                }
            } header: {
                Text("Permissions & Startup")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(VSplitSwitch())
        .onAppear {
            if !previewMode {
                manager.refreshDisplays()
                launchAtLogin = Permissions.launchAtLoginEnabled
            }
            let r = manager.config.customRatios
            if r.count == 4 {
                customPaneCount = 4
                customSplit4 = min(max(r[1] + r[2], 0.40), 0.64)
            } else if r.count == 3 {
                customPaneCount = 3
                customSplit2 = min(max(r[1], 0.34), 0.66)
            } else if r.count == 2 {
                customPaneCount = 2
                customSplit1 = min(max(r[0], 0.25), 0.75)
            }
        }
    }

    private var customLayout: SplitLayout {
        if customPaneCount == 2 {
            return .custom([customSplit1, 1.0 - customSplit1])
        } else if customPaneCount == 3 {
            let side = (1.0 - customSplit2) / 2.0
            return .custom([side, customSplit2, side])
        } else {
            let outer = (1.0 - customSplit4) / 2.0
            let inner = customSplit4 / 2.0
            return .custom([outer, inner, inner, outer])
        }
    }
}

private struct SettingsPermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
                .font(.system(size: 15))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(granted ? "Allowed" : detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !granted {
                Button("Open Settings", action: action)
            }
        }
    }
}

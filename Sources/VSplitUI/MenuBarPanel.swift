import AppKit
import Combine
import SwiftUI
import VSplitCore

public struct MenuBarActions {
    public var openSettings: () -> Void
    public var quit: () -> Void

    public init(openSettings: @escaping () -> Void, quit: @escaping () -> Void) {
        self.openSettings = openSettings
        self.quit = quit
    }
}

final class StatusPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// Hosts the Control Center-style menu bar panel below the NSStatusItem without activating the app.
@MainActor
public final class StatusPanelController: NSObject, NSWindowDelegate {
    private let manager: SplitManager
    private let item: NSStatusItem
    private let panel: StatusPanel
    private var hosting: NSHostingView<AnyView>!
    private var globalMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []
    private var lastClosed = Date.distantPast
    public var shouldHideOnDismiss: () -> Bool = { true }

    public init(item: NSStatusItem, manager: SplitManager, actions inner: MenuBarActions) {
        self.manager = manager
        self.item = item
        self.panel = StatusPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        super.init()

        let wrapped = MenuBarActions(
            openSettings: { [weak self] in
                self?.close()
                NSApp.activate(ignoringOtherApps: true)
                inner.openSettings()
            },
            quit: { [weak self] in
                self?.close()
                inner.quit()
            }
        )

        hosting = NSHostingView(rootView: AnyView(MenuBarPanelView(manager: manager, actions: wrapped)))

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.close(restoreFocus: true) }

        let fx = NSVisualEffectView()
        fx.material = .popover
        fx.state = .active
        fx.blendingMode = .behindWindow
        fx.maskImage = Self.roundedMask(radius: 12)
        hosting.frame = fx.bounds
        hosting.autoresizingMask = [.width, .height]
        fx.addSubview(hosting)
        panel.contentView = fx

        if let button = item.button {
            button.target = self
            button.action = #selector(toggle)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        manager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    if self?.panel.isVisible == true {
                        self?.place()
                    }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in self?.close() }
            .store(in: &cancellables)
    }

    deinit {
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
        }
    }

    @objc public func toggle() {
        if panel.isVisible {
            close(restoreFocus: true)
            return
        }
        if Date().timeIntervalSince(lastClosed) < 0.25 { return }
        show()
    }

    public var isVisible: Bool { panel.isVisible }

    public func show() {
        manager.refreshDisplays()
        manager.syncPublishedStats()
        place()
        panel.makeKeyAndOrderFront(nil)
        item.button?.highlight(true)
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
    }

    public func close(restoreFocus: Bool = false) {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        item.button?.highlight(false)
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
        lastClosed = Date()
        if restoreFocus && NSApp.isActive && shouldHideOnDismiss() {
            NSApp.hide(nil)
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        close()
    }

    private func place() {
        guard let button = item.button, let bw = button.window else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        let br = bw.convertToScreen(button.convert(button.bounds, to: nil))
        let vis = (bw.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let x = min(max(br.minX - 8, vis.minX + 6), vis.maxX - size.width - 6)
        let availableH = max(240, br.minY - 5 - vis.minY)
        let h = min(size.height, availableH)
        panel.setFrame(NSRect(x: x, y: br.minY - 5 - h, width: size.width, height: h), display: true)
        panel.invalidateShadow()
    }

    private static func roundedMask(radius r: CGFloat) -> NSImage {
        let d = r * 2 + 1
        let img = NSImage(size: NSSize(width: d, height: d), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }
}

// MARK: - Menu Bar Panel Views

public struct MenuBarPanelView: View {
    @ObservedObject var manager: SplitManager
    let actions: MenuBarActions

    public init(manager: SplitManager, actions: MenuBarActions) {
        self.manager = manager
        self.actions = actions
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header (pinned)
            HStack {
                Text("VSplit").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(headlineText)
                    .font(.system(size: 11))
                    .foregroundStyle(headlineColor)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 8)

            // Body scrolls automatically on short displays (e.g. 540 pt tall 2x2 Quad panes) while keeping
            // Header and Settings/Quit footer pinned and accessible.
            ViewThatFits(in: .vertical) {
                panelContent
                ScrollView(.vertical, showsIndicators: true) {
                    panelContent
                }
            }

            Divider().padding(.horizontal, 14).padding(.vertical, 4)

            PanelRow(title: "Settings…", shortcut: "⌘,", keyEquivalent: ",", action: actions.openSettings)
            PanelRow(title: "Quit VSplit", shortcut: "⌘Q", keyEquivalent: "q", action: actions.quit)
        }
        .padding(.bottom, 5)
        .frame(width: 320)
    }

    @ViewBuilder
    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Primary display toggle
            if let display = manager.selectedDisplay {
                TargetDisplayHeader(manager: manager, display: display)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)

                if manager.physicalDisplays.count > 1 {
                    DisplaySwitcherStrip(manager: manager)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                }
            } else {
                Text("No physical displays detected.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }

            // Optional update-available badge (shown only after manual check or opt-in launch check)
            if case .updateAvailable(let latest, _, let pageURL, let zipURL, let shaURL) = manager.updateStatus {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("VSplit \(latest) available")
                            .font(.system(size: 11, weight: .semibold))
                        switch manager.updateInstallState {
                        case .downloading:
                            Text("Downloading…").font(.system(size: 10)).foregroundStyle(.secondary)
                        case .verifying:
                            Text("Verifying signature…").font(.system(size: 10)).foregroundStyle(.secondary)
                        case .installing:
                            Text("Installing & relaunching…").font(.system(size: 10)).foregroundStyle(.secondary)
                        case .failed(let msg):
                            Text(msg).font(.system(size: 10)).foregroundStyle(.orange).lineLimit(2)
                        case .idle:
                            Text("Signed & notarized update ready.")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    if manager.updateInstallState == .downloading
                        || manager.updateInstallState == .verifying
                        || manager.updateInstallState == .installing {
                        ProgressView().controlSize(.small)
                    } else if zipURL != nil, shaURL != nil, UpdateChecker.canSelfUpdate {
                        Button("Update") {
                            manager.installAvailableUpdate()
                        }
                        .controlSize(.small)
                    } else {
                        Button("Download") {
                            NSWorkspace.shared.open(pageURL)
                        }
                        .controlSize(.small)
                    }
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.10)))
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }

            // Permission or error banner
            if !manager.hasScreenRecording {
                PermissionWarningCard(
                    title: "Screen Recording required",
                    detail: "VSplit captures each virtual display and composites them onto your monitor. Quit and reopen VSplit after enabling.",
                    buttonTitle: "Open Settings"
                ) {
                    Permissions.requestScreenRecording()
                    Permissions.openScreenRecordingSettings()
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            } else if case .error(let msg) = manager.state {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(msg).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            } else if let opErr = manager.lastOperationError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(opErr).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            } else if case .standby(_, let name, let layout) = manager.state {
                HStack(spacing: 8) {
                    Image(systemName: "cable.connector").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Waiting for \(name)")
                            .font(.system(size: 11, weight: .medium))
                        Text("Will restore \(layout.shortTitle) automatically when reconnected.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }

            // Active status card
            if case .active(let info) = manager.state {
                ActiveSplitCard(manager: manager, info: info)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)

                if !manager.strandedWindowApps.isEmpty {
                    let previewNames = manager.strandedWindowApps.prefix(3).joined(separator: ", ")
                    let suffix = manager.strandedWindowApps.count > 3 ? " +\(manager.strandedWindowApps.count - 3)" : ""
                    if !manager.hasAccessibility {
                        PermissionWarningCard(
                            title: "Windows hidden on physical display",
                            detail: "\(previewNames)\(suffix) have windows behind the split canvas. Grant Accessibility so VSplit automatically brings them onto your split screens.",
                            buttonTitle: "Enable Accessibility"
                        ) {
                            Permissions.requestAccessibility()
                            Permissions.openAccessibilitySettings()
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                    } else if !manager.config.gatherWindowsOnActivate {
                        PermissionWarningCard(
                            title: "Windows hidden on physical display",
                            detail: "\(previewNames)\(suffix) have windows behind the split canvas.",
                            buttonTitle: "Gather Windows"
                        ) {
                            manager.gatherWindows()
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                    }
                }
            }

            Divider().padding(.horizontal, 14)

            // Layout presets
            SectionLabel("Layout")
            LayoutGrid(manager: manager)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
        }
    }

    private var headlineText: String {
        switch manager.state {
        case .inactive:
            return "Single display"
        case .activating:
            return "Activating…"
        case .active(let info):
            return "\(info.panes.count) displays · \(Int(info.physical.refreshRate.rounded())) Hz"
        case .standby:
            return "Standby"
        case .needsScreenRecording:
            return "Permission needed"
        case .error:
            return "Error"
        }
    }

    private var headlineColor: Color {
        switch manager.state {
        case .active: return .accentColor
        case .needsScreenRecording, .error: return .orange
        default: return .secondary
        }
    }
}

private struct TargetDisplayHeader: View {
    @ObservedObject var manager: SplitManager
    let display: PhysicalDisplay

    private var isSplitActiveOnDisplay: Bool {
        if let active = manager.state.activeInfo {
            return active.physical.uuid == display.uuid
        }
        if case .activating(let uuid, _, _) = manager.state {
            return uuid == display.uuid
        }
        return false
    }

    private var isActivatingThisDisplay: Bool {
        if case .activating(let uuid, _, _) = manager.state {
            return uuid == display.uuid
        }
        return false
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(isSplitActiveOnDisplay ? Color.accentColor : Color.primary.opacity(0.08))
                Image(systemName: isSplitActiveOnDisplay ? "rectangle.split.2x1.fill" : "display")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isSplitActiveOnDisplay ? Color.white : Color.secondary)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(display.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if display.isUltrawide {
                        Text("Ultrawide")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    }
                }
                Text(display.resolutionSummary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Spacer(minLength: 4)

            Toggle("", isOn: Binding(
                get: { isSplitActiveOnDisplay },
                set: { on in
                    if on {
                        let preferred = manager.savedLayout(for: display)
                        manager.activate(display: display, layout: preferred.isSplit ? preferred : .even2)
                    } else {
                        manager.deactivate(restoreOrigin: true, clearStandby: true)
                    }
                }
            ))
            .toggleStyle(VSplitSwitch())
            .controlSize(.mini)
            .labelsHidden()
            .disabled(isActivatingThisDisplay)
        }
    }
}

private struct DisplaySwitcherStrip: View {
    @ObservedObject var manager: SplitManager

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(manager.physicalDisplays) { d in
                    let selected = manager.selectedDisplay?.uuid == d.uuid
                    Button {
                        manager.selectedDisplayUUID = d.uuid
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: d.isBuiltIn ? "laptopcomputer" : "display")
                                .font(.system(size: 10))
                            Text(d.name)
                                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                        )
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

private struct ActiveSplitCard: View {
    @ObservedObject var manager: SplitManager
    let info: ActiveSplitInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(Color.green).frame(width: 7, height: 7)
                Text(paneSummary)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .monospacedDigit()
                Spacer()
                if manager.stats.compositeFPS > 0 {
                    Text(telemetryText)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            HStack(spacing: 5) {
                Button {
                    if Permissions.hasAccessibility {
                        manager.gatherWindows()
                    } else {
                        Permissions.requestAccessibility()
                        Permissions.openAccessibilitySettings()
                    }
                } label: {
                    Label("Gather", systemImage: "macwindow.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .help("Move stray windows onto the split displays")

                Button {
                    manager.realignDisplays(restartCapture: true)
                } label: {
                    Label("Re-align", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .help("Re-enforce display order, refresh capture streams, and rescue stranded windows (⌃⌥⇧R)")

                Button {
                    manager.toggleStatsOverlay()
                } label: {
                    Label(manager.config.showStatsOverlay ? "Hide HUD" : "HUD", systemImage: "gauge.with.dots.needle.67percent")
                        .frame(maxWidth: .infinity)
                }
                .help("Toggle live FPS and latency overlay (⌃⌥⇧S)")
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
    }

    private var paneSummary: String {
        let dims: String
        if info.panes.count <= 2 {
            dims = info.panes.map { "\($0.pixelWidth)×\($0.pixelHeight)" }.joined(separator: "  |  ")
        } else {
            dims = "\(info.panes.count) displays · \(info.layout.shortTitle)"
        }
        if let sel = manager.selectedDisplay, sel.uuid != info.physical.uuid {
            return "\(info.physical.name): \(dims)"
        }
        return dims
    }

    private var telemetryText: String {
        if manager.stats.medianLatencyMs > 0 {
            return String(format: "%.0f fps · %.1f ms", manager.stats.compositeFPS, manager.stats.medianLatencyMs)
        }
        return String(format: "%.0f fps", manager.stats.compositeFPS)
    }
}

private struct LayoutGrid: View {
    @ObservedObject var manager: SplitManager

    private let columns = [
        GridItem(.flexible(), spacing: 6),
        GridItem(.flexible(), spacing: 6),
        GridItem(.flexible(), spacing: 6),
    ]

    private var activeLayout: SplitLayout {
        if let info = manager.state.activeInfo,
           info.physical.uuid == manager.selectedDisplay?.uuid {
            return info.layout
        }
        return .single
    }

    var body: some View {
        LazyVGrid(columns: columns, spacing: 6) {
            ForEach(SplitLayout.presets, id: \.id) { layout in
                let feasible = manager.selectedDisplay.map { manager.isLayoutFeasible(layout, for: $0) } ?? false
                LayoutOptionTile(
                    layout: layout,
                    selected: activeLayout == layout,
                    disabled: !feasible
                ) {
                    manager.applyLayout(layout)
                }
            }
        }
    }
}

private struct LayoutOptionTile: View {
    let layout: SplitLayout
    let selected: Bool
    let disabled: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                MiniSplitPreview(layout: layout, selected: selected)
                    .frame(height: 24)
                Text(layout.shortTitle)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected
                          ? Color.accentColor.opacity(0.14)
                          : Color.primary.opacity(hover && !disabled ? 0.10 : 0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(selected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .onHover { hover = $0 }
        .help(layout.detailTitle)
    }
}

private struct PermissionWarningCard: View {
    let title: String
    let detail: String
    let buttonTitle: String
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(buttonTitle, action: action)
                .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.orange.opacity(0.10)))
    }
}

private struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 5)
    }
}

private struct PanelRow: View {
    let title: String
    var shortcut: String? = nil
    var keyEquivalent: KeyEquivalent? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let btn = Button(action: action) {
            HStack {
                Text(title).font(.system(size: 13))
                Spacer()
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(hover ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.horizontal, 5)

        if let keyEquivalent {
            btn.keyboardShortcut(keyEquivalent, modifiers: .command)
        } else {
            btn
        }
    }
}

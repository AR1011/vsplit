// Renders VSplit's README screenshots and diagrams offline from real VSplitUI views with synthetic data only.
// Draws via an offscreen NSHostingView (cacheDisplay) at 2x Retina in both dark and light appearances.
// Run: scripts/render-screenshots/render.sh
import AppKit
import CoreGraphics
import SwiftUI
import VSplitCore
import VSplitUI

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "docs/images"

enum Scheme: String, CaseIterable {
    case dark, light

    var cs: ColorScheme { self == .dark ? .dark : .light }
    var appearance: NSAppearance { NSAppearance(named: self == .dark ? .darkAqua : .aqua)! }
    /// Stand-in for translucent popover material (which cannot be captured offscreen).
    var menuBackground: Color { self == .dark ? Color(white: 0.165) : Color(white: 0.965) }
    /// Stand-in for native macOS grouped Settings window background.
    var windowBackground: Color { self == .dark ? Color(white: 0.145) : Color(white: 0.945) }
}

final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

@MainActor
func snapshot<V: View>(_ view: V, scheme: Scheme, size fixed: NSSize? = nil, scale: CGFloat = 2) -> NSBitmapImageRep {
    var out: NSBitmapImageRep!
    scheme.appearance.performAsCurrentDrawingAppearance {
        let wrapped = view
            .environment(\.colorScheme, scheme.cs)
            .environment(\.controlActiveState, .key)
            .environment(\.vsplitStillRender, true)
        let host = NSHostingView(rootView: wrapped)
        host.appearance = scheme.appearance
        let size = fixed ?? host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        let win = KeyWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        win.appearance = scheme.appearance
        win.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * scale).rounded()),
            pixelsHigh: Int((size.height * scale).rounded()),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        out = rep
    }
    return out
}

@MainActor
func write<V: View>(_ view: V, _ name: String, scheme: Scheme, size fixed: NSSize? = nil) {
    let rep = snapshot(view, scheme: scheme, size: fixed)
    let png = rep.representation(using: .png, properties: [:])!
    let url = URL(fileURLWithPath: "\(outDir)/\(name)-\(scheme.rawValue).png")
    try! png.write(to: url)
    print("wrote \(url.path) (\(Int(rep.size.width))x\(Int(rep.size.height)) pt @2x)")
}

@MainActor
func makePreviewManager() -> SplitManager {
    let ultrawide = PhysicalDisplay(
        displayID: 2,
        uuid: "preview-ultrawide-57",
        name: "Odyssey Neo G9 57\"",
        vendorID: 0x4C2D,
        modelID: 0x7330,
        serialNumber: 0x0001,
        isBuiltIn: false,
        bounds: CGRect(x: 0, y: 0, width: 3840, height: 1080),
        pointWidth: 3840,
        pointHeight: 1080,
        pixelWidth: 7680,
        pixelHeight: 2160,
        backingScale: 2,
        refreshRate: 120,
        sizeInMillimeters: CGSize(width: 1396, height: 393)
    )
    let macbook = PhysicalDisplay(
        displayID: 1,
        uuid: "preview-macbook-pro",
        name: "Built-in Retina",
        vendorID: 0x0610,
        modelID: 0xA050,
        serialNumber: 0,
        isBuiltIn: true,
        bounds: CGRect(x: 1164, y: 1080, width: 1512, height: 982),
        pointWidth: 1512,
        pointHeight: 982,
        pixelWidth: 3024,
        pixelHeight: 1964,
        backingScale: 2,
        refreshRate: 120,
        sizeInMillimeters: CGSize(width: 302, height: 196)
    )

    let panes = SplitPlanner.plan(
        pointWidth: ultrawide.pointWidth,
        pointHeight: ultrawide.pointHeight,
        canvasPixelWidth: ultrawide.pixelWidth,
        canvasPixelHeight: ultrawide.pixelHeight,
        scale: ultrawide.backingScale,
        refreshRate: ultrawide.refreshRate,
        physicalSizeMM: ultrawide.sizeInMillimeters,
        layout: .even2
    )
    let activeInfo = ActiveSplitInfo(
        physical: ultrawide,
        layout: .even2,
        panes: panes,
        virtualDisplayIDs: [10, 11],
        startedAt: Date().addingTimeInterval(-1420)
    )
    let stats = CompositorStats(
        compositeFPS: 120,
        paneFPS: [120, 120],
        medianLatencyMs: 3.8,
        p95LatencyMs: 5.1,
        droppedFrames: 0,
        resolutionPx: CGSize(width: 7680, height: 2160),
        refreshRate: 120
    )

    var cfg = VSplitConfig()
    cfg.autoSplitNewUltrawides = true
    cfg.defaultUltrawideLayout = .even2
    cfg.displaySyncEnabled = false
    cfg.tenBitColor = false
    cfg.showSeamDivider = false
    cfg.cursorGuardEnabled = true
    cfg.gatherWindowsOnActivate = true
    cfg.showStatsOverlay = false
    cfg.customRatios = [0.60, 0.40]
    cfg.profiles[ultrawide.uuid] = DisplayProfile(displayName: ultrawide.name, autoSplit: true, layout: .even2)
    cfg.profiles[macbook.uuid] = DisplayProfile(displayName: macbook.name, autoSplit: false, layout: .single)

    return SplitManager(
        previewDisplays: [ultrawide, macbook],
        selectedUUID: ultrawide.uuid,
        state: .active(activeInfo),
        stats: stats,
        config: cfg,
        hasScreenRecording: true,
        hasAccessibility: true
    )
}

MainActor.assumeIsolated {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)

    let manager = makePreviewManager()

    for scheme in Scheme.allCases {
        writeHero(scheme, manager: manager)
        writeDiagram(scheme)

        // Settings window preview (sized cleanly to show all sections without clipping any row)
        let settings = SettingsRootView(manager: manager, previewLaunchAtLogin: true)
            .frame(width: 540, height: 1168)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(scheme.windowBackground))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
            .padding(18)
        write(settings, "settings", scheme: scheme)
    }
}

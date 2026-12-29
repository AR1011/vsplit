import Foundation

/// Optional refresh-rate ceiling for VSplit virtual displays (keeps physical monitor at its native refresh rate
/// while reducing sustained WindowServer composition workload during Mission Control on 120-240 Hz displays).
public enum VirtualRefreshCap: String, Codable, CaseIterable, Equatable, Sendable {
    case native
    case hz120
    case hz60

    public var maxHz: Double? {
        switch self {
        case .native: return nil
        case .hz120: return 120.0
        case .hz60: return 60.0
        }
    }

    public var title: String {
        switch self {
        case .native: return "Match Physical Monitor"
        case .hz120: return "Max 120 Hz"
        case .hz60: return "Max 60 Hz"
        }
    }
}

/// Decodes a dictionary of display profiles entry-by-entry so one corrupted profile never discards the others.
private struct LossyProfileDictionary: Decodable {
    let values: [String: DisplayProfile]

    private struct DynamicKey: CodingKey {
        var stringValue: String
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicKey.self)
        var parsed: [String: DisplayProfile] = [:]
        for key in container.allKeys {
            if let profile = try? container.decode(DisplayProfile.self, forKey: key) {
                parsed[key.stringValue] = profile
            } else {
                Log.warn("config: skipping malformed display profile for key '\(key.stringValue)'")
            }
        }
        self.values = parsed
    }
}

/// Per-monitor saved split profile keyed by persistent display UUID.
public struct DisplayProfile: Codable, Equatable, Sendable {
    public var displayName: String
    public var autoSplit: Bool
    public var layout: SplitLayout

    public init(displayName: String, autoSplit: Bool = true, layout: SplitLayout = .even2) {
        self.displayName = displayName
        self.autoSplit = autoSplit
        self.layout = layout
    }
}

/// Persistent user configuration for VSplit, stored as JSON in ~/Library/Application Support/VSplit/config.json.
/// Implements forward- and backward-compatible decoding so newly added keys never discard saved display profiles.
public struct VSplitConfig: Codable, Equatable, Sendable {
    public var profiles: [String: DisplayProfile] = [:]
    /// Automatically split newly connected external monitors with ultrawide aspect ratio (>= 2.15:1).
    public var autoSplitNewUltrawides: Bool = true
    /// Default layout applied to newly auto-split ultrawide monitors.
    public var defaultUltrawideLayout: SplitLayout = .even2
    /// Custom ratios remembered for the Custom layout option (2, 3, or 4 columns).
    public var customRatios: [Double] = [0.5, 0.5]
    /// Zero-Metal direct IOSurface CALayer compositor: binds each virtual display's IOSurface directly to an opaque
    /// CALayer (0% VSplit GPU, -88 MB VRAM, zero nextDrawable() stalls, and per-pane independence).
    public var useDirectSurfaceCompositor: Bool = true
    /// Cap unfocused background virtual displays to 60 Hz while keeping the active/cursor pane at native refresh rate
    /// (cuts WindowServer + ScreenCaptureKit GPU load on multi-pane 120-240 Hz setups with zero lag on the active pane).
    public var adaptivePanePacing: Bool = false
    /// Opt-in: check GitHub Releases once on app launch and show a subtle "Update available" badge in the menu bar panel.
    public var checkUpdatesOnLaunch: Bool = false
    /// When false (default), CAMetalLayer presents immediately without waiting for VSync (~4 ms vs ~14 ms).
    public var displaySyncEnabled: Bool = false
    /// Capture and composite in 10-bit wide color (ARGB2101010) instead of 8-bit BGRA.
    public var tenBitColor: Bool = false
    /// Composite the mouse pointer directly on the canvas at live pointer coordinates instead of baking it into
    /// ScreenCaptureKit frames — cuts perceived mouse latency and prevents idle cursor moves from waking capture.
    public var lowLatencyCursor: Bool = true
    /// Render the low-latency cursor in an independent CALayer sublayer so moving the mouse on a static desktop
    /// performs zero Metal redraws. Turn off to composite the cursor inside the Metal render pass instead.
    public var decoupledCursorLayer: Bool = true
    /// Cap capture & Metal drawable pixels to the physical monitor's true native panel pixels on scaled HiDPI modes
    /// (saves ~55% GPU & ScreenCaptureKit memory bandwidth on scaled 49" monitors).
    public var matchNativePanelPixels: Bool = true
    /// Optional refresh rate ceiling for virtual displays (e.g., 60 Hz or 120 Hz) to cut WindowServer load.
    public var virtualRefreshCap: VirtualRefreshCap = .native
    /// Match CAMetalLayer directly to the physical monitor's ICC color profile so WindowServer skips full-screen
    /// color-matching shaders and promotes Direct-to-Display scanout on wide-gamut OLED panels.
    public var directColorScanout: Bool = false
    /// Draw a subtle 2 px hairline divider between virtual displays on the physical monitor.
    public var showSeamDivider: Bool = false
    /// Prevent the cursor from wandering onto the parked physical canvas display.
    public var cursorGuardEnabled: Bool = true
    /// Move existing windows from the physical monitor onto their matching virtual panes automatically (requires Accessibility).
    public var gatherWindowsOnActivate: Bool = true
    /// Show the live FPS / latency stats HUD over the split canvas.
    public var showStatsOverlay: Bool = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VSplitConfig()
        profiles = (try? c.decodeIfPresent(LossyProfileDictionary.self, forKey: .profiles))?.values ?? d.profiles
        autoSplitNewUltrawides = (try? c.decodeIfPresent(Bool.self, forKey: .autoSplitNewUltrawides)) ?? d.autoSplitNewUltrawides
        let decodedLayout = (try? c.decodeIfPresent(SplitLayout.self, forKey: .defaultUltrawideLayout)) ?? d.defaultUltrawideLayout
        defaultUltrawideLayout = decodedLayout.isSplit ? decodedLayout : d.defaultUltrawideLayout
        customRatios = (try? c.decodeIfPresent([Double].self, forKey: .customRatios)) ?? d.customRatios
        useDirectSurfaceCompositor = (try? c.decodeIfPresent(Bool.self, forKey: .useDirectSurfaceCompositor)) ?? d.useDirectSurfaceCompositor
        adaptivePanePacing = (try? c.decodeIfPresent(Bool.self, forKey: .adaptivePanePacing)) ?? d.adaptivePanePacing
        checkUpdatesOnLaunch = (try? c.decodeIfPresent(Bool.self, forKey: .checkUpdatesOnLaunch)) ?? d.checkUpdatesOnLaunch
        displaySyncEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .displaySyncEnabled)) ?? d.displaySyncEnabled
        tenBitColor = (try? c.decodeIfPresent(Bool.self, forKey: .tenBitColor)) ?? d.tenBitColor
        lowLatencyCursor = (try? c.decodeIfPresent(Bool.self, forKey: .lowLatencyCursor)) ?? d.lowLatencyCursor
        decoupledCursorLayer = (try? c.decodeIfPresent(Bool.self, forKey: .decoupledCursorLayer)) ?? d.decoupledCursorLayer
        matchNativePanelPixels = (try? c.decodeIfPresent(Bool.self, forKey: .matchNativePanelPixels)) ?? d.matchNativePanelPixels
        virtualRefreshCap = (try? c.decodeIfPresent(VirtualRefreshCap.self, forKey: .virtualRefreshCap)) ?? d.virtualRefreshCap
        directColorScanout = (try? c.decodeIfPresent(Bool.self, forKey: .directColorScanout)) ?? d.directColorScanout
        showSeamDivider = (try? c.decodeIfPresent(Bool.self, forKey: .showSeamDivider)) ?? d.showSeamDivider
        cursorGuardEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .cursorGuardEnabled)) ?? d.cursorGuardEnabled
        gatherWindowsOnActivate = (try? c.decodeIfPresent(Bool.self, forKey: .gatherWindowsOnActivate)) ?? d.gatherWindowsOnActivate
        showStatsOverlay = (try? c.decodeIfPresent(Bool.self, forKey: .showStatsOverlay)) ?? d.showStatsOverlay
    }

    public static var configURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("VSplit", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }

    public static func load(from url: URL = configURL) -> VSplitConfig {
        guard let data = try? Data(contentsOf: url) else { return VSplitConfig() }
        do {
            return try JSONDecoder().decode(VSplitConfig.self, from: data)
        } catch {
            Log.warn("config: failed to decode \(url.path): \(error); using defaults")
            return VSplitConfig()
        }
    }

    public func save(to url: URL = configURL) {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(self)
            try data.write(to: url, options: .atomic)
        } catch {
            Log.warn("config: failed to save \(url.path): \(error)")
        }
    }
}

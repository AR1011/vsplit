import Foundation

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
    /// When false (default), CAMetalLayer presents immediately without waiting for VSync (~4 ms vs ~14 ms).
    public var displaySyncEnabled: Bool = false
    /// Capture and composite in 10-bit wide color (ARGB2101010) instead of 8-bit BGRA.
    public var tenBitColor: Bool = false
    /// Composite the mouse pointer directly in Metal at live pointer coordinates instead of baking it into
    /// ScreenCaptureKit frames — cuts perceived mouse latency and prevents idle cursor moves from waking capture.
    public var lowLatencyCursor: Bool = true
    /// Cap capture & Metal drawable pixels to the physical monitor's true native panel pixels on scaled HiDPI modes
    /// (saves ~55% GPU & ScreenCaptureKit memory bandwidth on scaled 49" monitors).
    public var matchNativePanelPixels: Bool = true
    /// Match CAMetalLayer directly to the physical monitor's ICC color profile so WindowServer skips full-screen
    /// color-matching shaders and promotes Direct-to-Display scanout on wide-gamut OLED panels.
    public var directColorScanout: Bool = false
    /// Draw a subtle 2 px hairline divider between virtual displays on the physical monitor.
    public var showSeamDivider: Bool = false
    /// Prevent the cursor from wandering onto the parked physical canvas display.
    public var cursorGuardEnabled: Bool = true
    /// Move existing windows from the physical monitor onto their matching virtual panes on split activation (requires Accessibility).
    public var gatherWindowsOnActivate: Bool = true
    /// Show the live FPS / latency stats HUD over the split canvas.
    public var showStatsOverlay: Bool = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VSplitConfig()
        profiles = try c.decodeIfPresent([String: DisplayProfile].self, forKey: .profiles) ?? d.profiles
        autoSplitNewUltrawides = try c.decodeIfPresent(Bool.self, forKey: .autoSplitNewUltrawides) ?? d.autoSplitNewUltrawides
        let decodedLayout = try c.decodeIfPresent(SplitLayout.self, forKey: .defaultUltrawideLayout) ?? d.defaultUltrawideLayout
        defaultUltrawideLayout = decodedLayout.isSplit ? decodedLayout : d.defaultUltrawideLayout
        customRatios = try c.decodeIfPresent([Double].self, forKey: .customRatios) ?? d.customRatios
        displaySyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .displaySyncEnabled) ?? d.displaySyncEnabled
        tenBitColor = try c.decodeIfPresent(Bool.self, forKey: .tenBitColor) ?? d.tenBitColor
        lowLatencyCursor = try c.decodeIfPresent(Bool.self, forKey: .lowLatencyCursor) ?? d.lowLatencyCursor
        matchNativePanelPixels = try c.decodeIfPresent(Bool.self, forKey: .matchNativePanelPixels) ?? d.matchNativePanelPixels
        directColorScanout = try c.decodeIfPresent(Bool.self, forKey: .directColorScanout) ?? d.directColorScanout
        showSeamDivider = try c.decodeIfPresent(Bool.self, forKey: .showSeamDivider) ?? d.showSeamDivider
        cursorGuardEnabled = try c.decodeIfPresent(Bool.self, forKey: .cursorGuardEnabled) ?? d.cursorGuardEnabled
        gatherWindowsOnActivate = try c.decodeIfPresent(Bool.self, forKey: .gatherWindowsOnActivate) ?? d.gatherWindowsOnActivate
        showStatsOverlay = try c.decodeIfPresent(Bool.self, forKey: .showStatsOverlay) ?? d.showStatsOverlay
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

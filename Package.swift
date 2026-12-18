// swift-tools-version:6.0
import PackageDescription

let swift5Mode: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "vsplit",
    platforms: [.macOS(.v14)],
    targets: [
        // Private CoreGraphics virtual-display interfaces (undocumented SPI).
        .target(
            name: "CVirtualDisplay",
            path: "Sources/CVirtualDisplay"
        ),
        // Core display management, virtual displays, ScreenCaptureKit capture, Metal compositor, and config.
        .target(
            name: "VSplitCore",
            dependencies: ["CVirtualDisplay"],
            path: "Sources/VSplitCore",
            swiftSettings: swift5Mode
        ),
        // SwiftUI & AppKit Control Center-style menu bar panel, settings window, and overlays.
        .target(
            name: "VSplitUI",
            dependencies: ["VSplitCore"],
            path: "Sources/VSplitUI",
            swiftSettings: swift5Mode
        ),
        // Main macOS application executable (also supports CLI diagnostic / benchmark flags).
        .executableTarget(
            name: "VSplit",
            dependencies: ["VSplitCore", "VSplitUI"],
            path: "Sources/VSplit",
            swiftSettings: swift5Mode
        ),
        // Offline README screenshot & diagram renderer (renders real VSplitUI views in dark & light modes).
        .executableTarget(
            name: "render-screenshots",
            dependencies: ["VSplitCore", "VSplitUI"],
            path: "scripts/render-screenshots",
            exclude: ["render.sh"],
            swiftSettings: swift5Mode
        ),
        // Self-test executable (runs with Xcode Command Line Tools alone, no full Xcode/XCTest required).
        .executableTarget(
            name: "vsplit-selftest",
            dependencies: ["VSplitCore"],
            path: "Tests/vsplit-selftest",
            swiftSettings: swift5Mode
        ),
    ]
)

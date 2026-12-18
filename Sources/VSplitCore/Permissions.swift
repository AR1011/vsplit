import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ServiceManagement

/// Permission checks, requests, and System Settings links for VSplit.
public enum Permissions {
    /// True if Screen Recording permission is currently granted.
    public static var hasScreenRecording: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Prompts macOS for Screen Recording permission (registers the app in System Settings).
    @discardableResult
    public static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// True if Accessibility permission is currently granted (optional; used for migrating existing windows).
    public static var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    /// Prompts macOS for Accessibility permission.
    @discardableResult
    public static func requestAccessibility() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    public static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Current Launch at Login status via SMAppService.
    public static var launchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Enables or disables Launch at Login for the app bundle.
    public static func setLaunchAtLogin(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

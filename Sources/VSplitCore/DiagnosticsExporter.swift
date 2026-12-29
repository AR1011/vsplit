import CoreGraphics
import Foundation

/// Builds a privacy-redacted diagnostics report suitable for pasting into bug reports or GitHub issues.
/// Strips usernames, home directory paths, local hostnames, IPv4 addresses, Team IDs, open application names
/// in window-gather logs, and pseudonymizes display UUIDs consistently (`<uuid-1>`, `<uuid-2>`, ...).
public enum DiagnosticsExporter {

    /// Generates a complete redacted diagnostics bundle from the current `SplitManager` state and recent log tail.
    @MainActor
    public static func generateReport(
        manager: SplitManager,
        logLines: [String]? = nil,
        maxLogLines: Int = 120
    ) -> String {
        let pi = ProcessInfo.processInfo
        var out: [String] = []
        let sysMetrics = SystemMetricsSampler().sample()

        out.append("VSplit Diagnostics Report (redacted)")
        out.append("====================================")
        out.append("Version:      v\(UpdateChecker.currentVersion)")
        out.append("macOS:        \(pi.operatingSystemVersionString)")
        out.append("Hardware:     \(SystemMetricsSampler.hardwareSummary())")
        out.append("System:       \(sysMetrics.compactLogSummary)")
        out.append("Permissions:  ScreenRecording=\(manager.hasScreenRecording) Accessibility=\(manager.hasAccessibility)")
        out.append("State:        \(describeState(manager.state))")
        out.append("")

        let cfg = manager.config
        out.append("Configuration:")
        out.append("  compositor=\(cfg.useDirectSurfaceCompositor ? "DirectSurface" : "Metal") displaySync=\(cfg.displaySyncEnabled) adaptivePanePacing=\(cfg.adaptivePanePacing)")
        out.append("  lowLatencyCursor=\(cfg.lowLatencyCursor) decoupledCursorLayer=\(cfg.decoupledCursorLayer) cursorGuard=\(cfg.cursorGuardEnabled)")
        out.append("  matchNativePanelPixels=\(cfg.matchNativePanelPixels) tenBitColor=\(cfg.tenBitColor) directColorScanout=\(cfg.directColorScanout)")
        out.append("  virtualRefreshCap=\(cfg.virtualRefreshCap.rawValue) gatherWindows=\(cfg.gatherWindowsOnActivate) showSeamDivider=\(cfg.showSeamDivider)")
        out.append("")

        out.append("Physical Displays (\(manager.physicalDisplays.count)):")
        if manager.physicalDisplays.isEmpty {
            out.append("  (none detected)")
        } else {
            for (idx, d) in manager.physicalDisplays.enumerated() {
                let profileSummary: String
                if let p = cfg.profiles[d.uuid] {
                    profileSummary = "autoSplit=\(p.autoSplit) layout=\(p.layout.shortTitle)"
                } else {
                    profileSummary = "profile=none"
                }
                let origin = "(\(Int(d.bounds.minX.rounded())),\(Int(d.bounds.minY.rounded())))"
                let line = [
                    "  [\(idx)] id=\(d.displayID)",
                    "uuid=\(d.uuid)",
                    "name=\"\(d.name)\"",
                    "pt=\(d.pointWidth)x\(d.pointHeight)@\(d.backingScale)x",
                    "px=\(d.pixelWidth)x\(d.pixelHeight)",
                    "native=\(d.nativePixelWidth)x\(d.nativePixelHeight)",
                    "hz=\(Int(d.refreshRate.rounded()))",
                    "origin=\(origin)",
                    "builtIn=\(d.isBuiltIn)",
                    "main=\(d.displayID == CGMainDisplayID())",
                    "ultrawide=\(d.isUltrawide)",
                    profileSummary
                ].joined(separator: " ")
                out.append(line)
            }
        }
        out.append("")

        if case .active(let info) = manager.state {
            let liveStats = manager.latestStats
            out.append("Active Split Session:")
            out.append("  layout=\(info.layout.shortTitle) target=\"\(info.physical.name)\" (id=\(info.physical.displayID))")
            out.append("  backend=\(manager.activeCompositorBackend.rawValue) compositeFPS=\(String(format: "%.1f", liveStats.compositeFPS)) lat=\(String(format: "%.1f/%.1f/%.1f", liveStats.medianLatencyMs, liveStats.p95LatencyMs, liveStats.maxLatencyMs))ms commitMax=\(String(format: "%.1f", liveStats.maxCommitMs))ms coalesced=\(liveStats.coalescedFrames) dropped=\(liveStats.droppedFrames) cur=\(Int(liveStats.cursorCommitsPerSec.rounded()))/s")
            let targets = manager.paneTargetRefreshRates
            for (idx, pane) in info.panes.enumerated() {
                let vid: CGDirectDisplayID = idx < info.virtualDisplayIDs.count ? info.virtualDisplayIDs[idx] : 0
                let targetHz = idx < targets.count ? targets[idx] : pane.refreshRate
                let measuredFPS = idx < liveStats.paneFPS.count ? String(format: "%.1f", liveStats.paneFPS[idx]) : "-"
                let liveModeDesc = describeLiveDisplayMode(vid)
                let paneLine = [
                    "  pane[\(idx)] id=\(vid)",
                    "name=\"\(pane.name)\"",
                    "pt=\(pane.pointWidth)x\(pane.pointHeight)@\(pane.scale)x",
                    "px=\(pane.pixelWidth)x\(pane.pixelHeight)",
                    "cap=\(pane.captureWidth)x\(pane.captureHeight)",
                    "targetHz=\(Int(targetHz.rounded()))",
                    "fps=\(measuredFPS)\(liveModeDesc)"
                ].joined(separator: " ")
                out.append(paneLine)
            }
            out.append("")
        }

        let rawLogs = logLines ?? Log.readTailLines(limit: maxLogLines)
        out.append("Recent Log Tail (\(rawLogs.count) lines):")
        if rawLogs.isEmpty {
            out.append("  (no log entries)")
        } else {
            out.append(contentsOf: rawLogs)
        }

        return redact(out.joined(separator: "\n"))
    }

    private static func describeState(_ state: SplitState) -> String {
        switch state {
        case .inactive:
            return "inactive"
        case .activating(let uuid, let name, let layout):
            return "activating(uuid=\(uuid), name=\"\(name)\", layout=\(layout.shortTitle))"
        case .active(let info):
            return "active(display=\"\(info.physical.name)\", layout=\(info.layout.shortTitle), panes=\(info.panes.count))"
        case .standby(let uuid, let name, let layout):
            return "standby(uuid=\(uuid), name=\"\(name)\", layout=\(layout.shortTitle))"
        case .needsScreenRecording:
            return "needsScreenRecording"
        case .error(let msg):
            return "error(\(msg))"
        }
    }

    private static func describeLiveDisplayMode(_ displayID: CGDirectDisplayID) -> String {
        guard displayID != 0, CGDisplayIsActive(displayID) != 0 else { return "" }
        let b = CGDisplayBounds(displayID)
        var parts = [" liveBounds=(\(Int(b.minX.rounded())),\(Int(b.minY.rounded())) \(Int(b.width.rounded()))x\(Int(b.height.rounded())))"]
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            parts.append("liveMode=\(mode.width)x\(mode.height)/\(mode.pixelWidth)px@\(Int(mode.refreshRate.rounded()))Hz")
        }
        return " " + parts.joined(separator: " ")
    }

    /// Redacts sensitive local user, host, network, Team ID, app-name, and UUID tokens while preserving
    /// stable pseudonymized UUID tags (`<uuid-1>`, `<uuid-2>`, ...) so identical displays stay correlatable.
    public static func redact(
        _ input: String,
        username: String? = nil,
        fullName: String? = nil,
        homeDirectory: String? = nil,
        hostNames: [String]? = nil
    ) -> String {
        var result = input

        // 1. Replace explicit home directory paths first before generic /Users/<name> matching.
        let home = homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        if !home.isEmpty && home != "/" {
            result = result.replacingOccurrences(of: home, with: "/Users/<redacted>")
        }
        result = replacingRegex(
            in: result,
            pattern: #"/Users/[A-Za-z0-9._-]+"#,
            with: "/Users/<redacted>"
        )

        // 2. Redact open application names logged by WindowGather so user activity isn't leaked.
        result = replacingRegex(
            in: result,
            pattern: #"(window gather: (?:moved|exiting full-screen for) ')[^']*(')"#,
            with: "$1<app>$2"
        )

        // 3. Redact Apple Developer Team IDs if logged by updater verification.
        result = replacingRegex(
            in: result,
            pattern: #"\bTeam [A-Z0-9]{10}\b"#,
            with: "Team <redacted>"
        )

        // 4. Pseudonymize standard UUID strings consistently (display-1/uuid-1 mapping).
        result = pseudonymizeUUIDs(in: result)

        // 5. Redact IPv4 addresses.
        result = replacingRegex(
            in: result,
            pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
            with: "<ip>"
        )

        // 6. Redact local hostnames and user names (skipping very short strings < 3 chars to avoid mangling logs).
        let effectiveHosts = hostNames ?? [
            ProcessInfo.processInfo.hostName,
            Host.current().localizedName ?? ""
        ]
        for host in effectiveHosts.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where host.count >= 3 {
            let escaped = NSRegularExpression.escapedPattern(for: host)
            result = replacingRegex(in: result, pattern: "(?i)\(escaped)", with: "<host>")
        }

        let namesToScrub = [
            username ?? NSUserName(),
            fullName ?? NSFullUserName()
        ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for name in namesToScrub where name.count >= 3 {
            let escaped = NSRegularExpression.escapedPattern(for: name)
            result = replacingRegex(in: result, pattern: "(?i)\\b\(escaped)\\b", with: "<user>")
        }

        return result
    }

    private static func replacingRegex(in text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func pseudonymizeUUIDs(in text: String) -> String {
        let pattern = #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var mapping: [String: String] = [:]
        var nextIndex = 1
        var output = ""
        var lastLocation = 0

        for match in matches {
            let range = match.range
            if range.location > lastLocation {
                output += nsText.substring(with: NSRange(location: lastLocation, length: range.location - lastLocation))
            }
            let raw = nsText.substring(with: range).uppercased()
            let alias: String
            if let existing = mapping[raw] {
                alias = existing
            } else {
                alias = "<uuid-\(nextIndex)>"
                mapping[raw] = alias
                nextIndex += 1
            }
            output += alias
            lastLocation = range.location + range.length
        }
        if lastLocation < nsText.length {
            output += nsText.substring(from: lastLocation)
        }
        return output
    }
}

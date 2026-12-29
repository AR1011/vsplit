import Foundation

/// Manual, user-triggered release check against GitHub Releases (`AR1011/vsplit`).
/// Uses an ephemeral URLSession (no disk cache/cookies) and strictly validates returned GitHub URLs.
/// Never runs automatically or in the background.
public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(current: String)
    case updateAvailable(latest: String, current: String, url: URL)
    case failed(String)
}

public enum UpdateChecker {
    private static let fallbackReleasesURL = URL(string: "https://github.com/AR1011/vsplit/releases/latest")!

    private struct GitHubRelease: Decodable {
        let tag_name: String
        let html_url: String
    }

    public static var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.5"
    }

    public static func checkNow() async -> UpdateCheckResult {
        let current = currentVersion
        guard let endpoint = URL(string: "https://api.github.com/repos/AR1011/vsplit/releases/latest") else {
            return .failed("Invalid update URL.")
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 8
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("VSplit/\(current)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                return .failed("GitHub returned HTTP \(http.statusCode).")
            }
            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            let latest = release.tag_name.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            if isNewer(latest, than: current) {
                let safeURL = validatedReleaseURL(release.html_url) ?? fallbackReleasesURL
                return .updateAvailable(latest: latest, current: current, url: safeURL)
            }
            return .upToDate(current: current)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Accepts only canonical `https://github.com/AR1011/vsplit/releases/...` URLs with no credentials,
    /// nonstandard ports, or path traversal segments.
    public static func validatedReleaseURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "github.com",
              components.port == nil,
              components.user == nil,
              components.password == nil else {
            return nil
        }
        let rawPath = components.path
        guard !rawPath.contains(".."), !rawPath.contains("//") else { return nil }
        let standardizedPath = url.standardized.path
        guard standardizedPath.hasPrefix("/AR1011/vsplit/releases/tag/")
                || standardizedPath == "/AR1011/vsplit/releases/latest" else {
            return nil
        }
        return url
    }

    /// SemVer comparison supporting optional leading `v`, `+build` metadata, and `-prerelease` suffixes.
    /// Stable releases rank higher than pre-releases with the same core `major.minor.patch`.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = parseSemVer(candidate)
        let b = parseSemVer(current)
        let n = max(a.core.count, b.core.count)
        for i in 0..<n {
            let va = i < a.core.count ? a.core[i] : 0
            let vb = i < b.core.count ? b.core[i] : 0
            if va != vb { return va > vb }
        }
        // Core versions equal: stable > pre-release; if both pre-release, compare lexicographically.
        switch (a.prerelease, b.prerelease) {
        case (nil, nil): return false
        case (nil, _?): return true
        case (_?, nil): return false
        case (let pa?, let pb?): return pa.compare(pb, options: .numeric) == .orderedDescending
        }
    }

    private static func parseSemVer(_ raw: String) -> (core: [Int], prerelease: String?) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        if let plus = s.firstIndex(of: "+") { s = String(s[..<plus]) }
        let prerelease: String?
        let coreStr: String
        if let dash = s.firstIndex(of: "-") {
            coreStr = String(s[..<dash])
            prerelease = String(s[s.index(after: dash)...])
        } else {
            coreStr = s
            prerelease = nil
        }
        let core = coreStr.split(separator: ".").map { Int($0) ?? 0 }
        return (core, prerelease)
    }
}

import Foundation

/// Manual, user-triggered release check against GitHub Releases (`AR1011/vsplit`).
/// Never runs automatically or in the background.
public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(current: String)
    case updateAvailable(latest: String, current: String, url: URL)
    case failed(String)
}

public enum UpdateChecker {
    private struct GitHubRelease: Decodable {
        let tag_name: String
        let html_url: String
    }

    public static var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.0"
    }

    public static func checkNow() async -> UpdateCheckResult {
        let current = currentVersion
        guard let endpoint = URL(string: "https://api.github.com/repos/AR1011/vsplit/releases/latest") else {
            return .failed("Invalid update URL.")
        }
        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 8
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("VSplit/\(current)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                return .failed("GitHub returned HTTP \(http.statusCode).")
            }
            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            let latest = release.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            if isNewer(latest, than: current), let url = URL(string: release.html_url) {
                return .updateAvailable(latest: latest, current: current, url: url)
            }
            return .upToDate(current: current)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Semver comparison (`0.2.0` > `0.1.2`).
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").compactMap { Int($0) }
        let b = current.split(separator: ".").compactMap { Int($0) }
        let n = max(a.count, b.count)
        for i in 0..<n {
            let va = i < a.count ? a[i] : 0
            let vb = i < b.count ? b[i] : 0
            if va != vb { return va > vb }
        }
        return false
    }
}

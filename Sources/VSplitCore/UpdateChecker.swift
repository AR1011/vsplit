import CryptoKit
import Foundation
import Security

/// Manual, user-triggered release check & cryptographically verified 1-click self-updater against GitHub Releases
/// (`AR1011/vsplit`). Uses an ephemeral URLSession (no disk cache/cookies), validates canonical GitHub URLs,
/// verifies SHA-256 + pinned Apple Developer ID Team ID (`SecStaticCodeCheckValidityWithErrors`) + Gatekeeper
/// notarization + anti-downgrade SemVer before swapping the running app bundle. Never runs in the background.
public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(current: String)
    case updateAvailable(latest: String, current: String, url: URL, zipURL: URL?, sha256URL: URL?)
    case failed(String)
}

public enum UpdateInstallState: Equatable, Sendable {
    case idle
    case downloading
    case verifying
    case installing
    case failed(String)
}

public enum UpdateChecker {
    private static let fallbackReleasesURL = URL(string: "https://github.com/AR1011/vsplit/releases/latest")!
    private static let maxZipBytes = 50 * 1024 * 1024
    private static let maxChecksumBytes = 64 * 1024

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int?
        }
        let tag_name: String
        let html_url: String
        let assets: [Asset]?
    }

    /// Enforces HTTPS-only redirects to trusted GitHub release asset hosts during update downloads.
    private final class GitHubRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let url = request.url,
                  url.scheme?.lowercased() == "https",
                  let host = url.host?.lowercased(),
                  (host == "github.com" || host == "objects.githubusercontent.com" || host == "release-assets.githubusercontent.com" || host.hasSuffix(".githubusercontent.com")) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    public static var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.7"
    }

    /// Returns true if the currently running VSplit.app is a Developer ID-signed `.app` bundle in a writable
    /// directory (e.g. `/Applications/VSplit.app`) so 1-click self-update is supported.
    public static var canSelfUpdate: Bool {
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension == "app",
              !isSymlink(appURL),
              runningTeamIdentifier() != nil else {
            return false
        }
        let parent = appURL.deletingLastPathComponent()
        return FileManager.default.isWritableFile(atPath: parent.path)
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
                let assets = release.assets ?? []
                let expectedZipName = "VSplit-\(latest).zip"
                let zipAsset = assets.first { $0.name == expectedZipName && ($0.size ?? 0) <= maxZipBytes }
                let sumAsset = assets.first { $0.name == "SHA256SUMS" && ($0.size ?? 0) <= maxChecksumBytes }
                let zipURL = zipAsset.flatMap { validatedDownloadURL($0.browser_download_url) }
                let shaURL = sumAsset.flatMap { validatedDownloadURL($0.browser_download_url) }
                return .updateAvailable(latest: latest, current: current, url: safeURL, zipURL: zipURL, sha256URL: shaURL)
            }
            return .upToDate(current: current)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Downloads, verifies (SHA-256 + pinned Developer ID Team ID + Gatekeeper notarization + anti-downgrade),
    /// prepares an atomic swap helper, and invokes `prepareForExit` right before swapping & relaunching.
    public static func downloadVerifyAndInstall(
        expectedVersion: String,
        zipURL: URL,
        sha256URL: URL,
        onState: @escaping @Sendable (UpdateInstallState) -> Void,
        prepareForExit: @escaping @MainActor () -> Void
    ) async -> Result<Void, Error> {
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension == "app", !isSymlink(appURL) else {
            return .failure(updateError("VSplit must be running from an installed .app bundle to self-update."))
        }
        guard let teamID = runningTeamIdentifier() else {
            return .failure(updateError("Self-update requires a Developer ID-signed build."))
        }
        let parentDir = appURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            return .failure(updateError("Cannot write to \(parentDir.path). Download the update manually."))
        }
        guard validatedDownloadURL(zipURL.absoluteString) != nil,
              validatedDownloadURL(sha256URL.absoluteString) != nil else {
            return .failure(updateError("Invalid release download URL."))
        }

        onState(.downloading)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        let delegate = GitHubRedirectDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vsplit-update-\(UUID().uuidString)", isDirectory: true)
        var handoffToHelper = false
        defer {
            if !handoffToHelper {
                try? FileManager.default.removeItem(at: stageDir)
            }
        }

        do {
            try FileManager.default.createDirectory(
                at: stageDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            let zipData = try await downloadBounded(url: zipURL, maxBytes: maxZipBytes, session: session)
            let sumData = try await downloadBounded(url: sha256URL, maxBytes: maxChecksumBytes, session: session)

            onState(.verifying)

            // 1. Verify exact SHA-256 against SHA256SUMS.
            let expectedZipName = zipURL.lastPathComponent
            guard let sumText = String(data: sumData, encoding: .utf8),
                  let expectedHash = parseSHA256(forFilename: expectedZipName, in: sumText) else {
                return .failure(updateError("SHA256SUMS did not contain a checksum for \(expectedZipName)."))
            }
            let actualHash = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
            guard actualHash == expectedHash else {
                return .failure(updateError("SHA-256 checksum mismatch for \(expectedZipName)."))
            }

            // 2. Extract ZIP into private 0700 staging dir via ditto (no shell).
            let zipPath = stageDir.appendingPathComponent(expectedZipName)
            try zipData.write(to: zipPath, options: .atomic)
            let extractDir = stageDir.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard runProcess("/usr/bin/ditto", ["-x", "-k", zipPath.path, extractDir.path]) == 0 else {
                return .failure(updateError("Failed to extract downloaded update archive."))
            }

            let stagedApp = extractDir.appendingPathComponent("VSplit.app", isDirectory: true)
            guard FileManager.default.fileExists(atPath: stagedApp.path), !isSymlink(stagedApp) else {
                return .failure(updateError("Downloaded archive did not contain a valid VSplit.app."))
            }

            // 3. Anti-downgrade & bundle identity check.
            guard let info = Bundle(url: stagedApp)?.infoDictionary,
                  (info["CFBundleIdentifier"] as? String) == "dev.vsplit.app",
                  let stagedVer = info["CFBundleShortVersionString"] as? String,
                  stagedVer == expectedVersion,
                  isNewer(stagedVer, than: currentVersion) else {
                return .failure(updateError("Downloaded app version or bundle identifier failed verification."))
            }

            // 4. Cryptographic Developer ID signature + pinned Team ID verification via Security.framework.
            try verifySignedApp(at: stagedApp, requiredTeamID: teamID)

            // 5. Gatekeeper / Apple Notarization assessment.
            guard runProcess("/usr/sbin/spctl", ["--assess", "--type", "execute", "--verbose", stagedApp.path]) == 0 else {
                return .failure(updateError("Downloaded app did not pass macOS Gatekeeper / notarization verification."))
            }

            onState(.installing)
            Log.info("updater: verified VSplit \(stagedVer) (Team \(teamID), SHA-256 ok, Gatekeeper ok); preparing atomic swap")

            // Cleanly tear down any active virtual display split BEFORE exiting so the physical monitor is restored.
            await MainActor.run {
                prepareForExit()
            }
            try? await Task.sleep(nanoseconds: 300_000_000)

            // 6. Launch detached atomic swap & relaunch helper (all paths passed strictly as argv, zero shell interpolation).
            let script = """
            PID="$1"; TARGET="$2"; STAGED="$3"; STAGE_DIR="$4"; BACKUP="${TARGET}.vsplit-prev"
            i=0
            while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 150 ]; do
              sleep 0.1
              i=$((i + 1))
            done
            rm -rf "$BACKUP"
            if mv "$TARGET" "$BACKUP"; then
              if mv "$STAGED" "$TARGET"; then
                rm -rf "$BACKUP" "$STAGE_DIR"
                open -n "$TARGET"
                exit 0
              else
                mv "$BACKUP" "$TARGET" 2>/dev/null || true
              fi
            fi
            rm -rf "$STAGE_DIR"
            exit 1
            """
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = [
                "-c",
                script,
                "vsplit-updater",
                String(ProcessInfo.processInfo.processIdentifier),
                appURL.path,
                stagedApp.path,
                stageDir.path,
            ]
            helper.standardInput = FileHandle.nullDevice
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            try helper.run()
            handoffToHelper = true
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    /// Parses a `shasum -a 256` file and returns the lowercase 64-hex digest matching `filename`.
    public static func parseSHA256(forFilename filename: String, in checksumText: String) -> String? {
        for rawLine in checksumText.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let hash = parts[0].lowercased()
            let name = String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "*"))
            if name == filename, hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) {
                return hash
            }
        }
        return nil
    }

    /// Accepts only canonical `https://github.com/AR1011/vsplit/releases/...` page URLs with no credentials,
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

    /// Accepts only canonical `https://github.com/AR1011/vsplit/releases/download/...` asset URLs.
    public static func validatedDownloadURL(_ raw: String) -> URL? {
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
        guard url.standardized.path.hasPrefix("/AR1011/vsplit/releases/download/") else {
            return nil
        }
        return url
    }

    private static func downloadBounded(url: URL, maxBytes: Int, session: URLSession) async throws -> Data {
        var req = URLRequest(url: url)
        req.timeoutInterval = 45
        req.setValue("VSplit/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw updateError("Download failed with HTTP \(http.statusCode).")
        }
        guard !data.isEmpty, data.count <= maxBytes else {
            throw updateError("Downloaded file size (\(data.count) bytes) exceeded safety limit.")
        }
        return data
    }

    private static func runningTeamIdentifier() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              (info[kSecCodeInfoIdentifier as String] as? String) == "dev.vsplit.app",
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.count == 10,
              team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        return team
    }

    private static func verifySignedApp(at appURL: URL, requiredTeamID: String) throws {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw updateError("Could not read code signature of downloaded app (OSStatus \(createStatus)).")
        }
        let reqString = "anchor apple generic and identifier \"dev.vsplit.app\" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(requiredTeamID)\""
        var requirement: SecRequirement?
        let reqStatus = SecRequirementCreateWithString(reqString as CFString, [], &requirement)
        guard reqStatus == errSecSuccess, let requirement else {
            throw updateError("Failed to construct code signing requirement.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate)
        var cfError: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(staticCode, flags, requirement, &cfError)
        guard status == errSecSuccess else {
            let detail = cfError?.takeRetainedValue().localizedDescription ?? "OSStatus \(status)"
            throw updateError("Code signature verification failed: \(detail)")
        }
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func runProcess(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }

    private static func updateError(_ message: String) -> NSError {
        NSError(domain: "dev.vsplit.updater", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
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

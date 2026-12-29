import Foundation
import os.lock

/// Thread-safe application logger that writes to ~/Library/Logs/VSplit.log (0600, auto-rotated at 4 MB)
/// and mirrors to stderr when attached.
public enum Log {
    private static let lock = OSAllocatedUnfairLock()
    private static var fileHandle: FileHandle?
    private static var bytesWritten: UInt64 = 0
    private static let maxLogBytes: UInt64 = 4 * 1024 * 1024
    private static var recent: [String] = []
    private static let maxRecent = 200
    public static var echoToStderr: Bool = isatty(STDERR_FILENO) != 0

    public static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("VSplit.log")
    }()

    /// Only accessed inside `lock`.
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    public static func info(_ message: String) { write(level: "INFO", message) }
    public static func warn(_ message: String) { write(level: "WARN", message) }
    public static func error(_ message: String) { write(level: "ERR ", message) }

    public static func recentLines() -> [String] {
        lock.withLock { recent }
    }

    private static func write(level: String, _ message: String) {
        lock.withLock {
            let ts = formatter.string(from: Date())
            let line = "\(ts) [\(level)] \(message)\n"
            recent.append(line.trimmingCharacters(in: .newlines))
            if recent.count > maxRecent {
                recent.removeFirst(recent.count - maxRecent)
            }
            guard let data = line.data(using: .utf8) else { return }
            if echoToStderr {
                FileHandle.standardError.write(data)
            }
            openOrRotateIfNeeded()
            if let fh = fileHandle {
                try? fh.write(contentsOf: data)
                bytesWritten += UInt64(data.count)
            }
        }
    }

    /// Must be called inside `lock`.
    private static func openOrRotateIfNeeded() {
        let fm = FileManager.default
        if fileHandle != nil && bytesWritten >= maxLogBytes {
            try? fileHandle?.close()
            fileHandle = nil
            let backup = logURL.deletingLastPathComponent().appendingPathComponent("VSplit.log.1")
            try? fm.removeItem(at: backup)
            try? fm.moveItem(at: logURL, to: backup)
            bytesWritten = 0
        }
        if fileHandle == nil {
            var st = stat()
            if lstat(logURL.path, &st) == 0 {
                // Refuse to follow symlinks or write to non-regular files at the log path.
                guard (st.st_mode & S_IFMT) == S_IFREG else {
                    return
                }
                chmod(logURL.path, 0o600)
                let size = UInt64(max(0, st.st_size))
                if size >= maxLogBytes {
                    let backup = logURL.deletingLastPathComponent().appendingPathComponent("VSplit.log.1")
                    try? fm.removeItem(at: backup)
                    try? fm.moveItem(at: logURL, to: backup)
                    fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
                    bytesWritten = 0
                } else {
                    bytesWritten = size
                }
            } else {
                fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
                bytesWritten = 0
            }
            fileHandle = try? FileHandle(forWritingTo: logURL)
            _ = try? fileHandle?.seekToEnd()
        }
    }
}

public enum VSplitConstants {
    /// Custom virtual display vendor ID ("VS" in ASCII = 0x5653) so we can unambiguously identify our displays.
    public static let virtualVendorID: UInt32 = 0x5653
    /// Base product ID for VSplit virtual displays (slot index is added).
    public static let virtualProductIDBase: UInt32 = 0x5000
    /// Base serial number for VSplit virtual displays (slot index is added).
    public static let virtualSerialBase: UInt32 = 0x0100
    /// Aspect ratio threshold above which a physical monitor is classified as ultrawide (e.g. 21:9 = 2.33, 32:9 = 3.55).
    public static let ultrawideAspectThreshold: Double = 2.15
    /// Minimum logical width (in points) for any single virtual display pane.
    public static let minPanePointWidth: Int = 320
}

@inline(__always)
public func nowNs() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}

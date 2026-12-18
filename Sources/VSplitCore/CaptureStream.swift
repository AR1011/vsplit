import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import ScreenCaptureKit

/// Captures one virtual display via ScreenCaptureKit as zero-copy IOSurface-backed pixel buffers.
/// All mutable lifecycle state (`cancelled`, `stream`, callbacks) is synchronized by `stateLock`.
public final class PaneCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let paneIndex: Int
    public let displayID: CGDirectDisplayID
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double
    public let tenBit: Bool
    public let showsCursor: Bool
    public let colorSpaceName: CFString

    private let stateLock = NSLock()
    private var _onFrame: ((Int, CVPixelBuffer, Double) -> Void)?
    private var _onPermissionDenied: (() -> Void)?
    private var _onStopped: ((Int, Error?) -> Void)?
    private var _stream: SCStream?
    private var _cancelled = false

    /// Invoked on the capture queue whenever a new complete frame arrives: (paneIndex, pixelBuffer, arrivalTimeSec).
    public var onFrame: ((Int, CVPixelBuffer, Double) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onFrame }
        set { stateLock.lock(); _onFrame = newValue; stateLock.unlock() }
    }

    /// Invoked on main queue if Screen Recording permission is denied (-3801).
    public var onPermissionDenied: (() -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onPermissionDenied }
        set { stateLock.lock(); _onPermissionDenied = newValue; stateLock.unlock() }
    }

    /// Invoked on main queue if the stream stops unexpectedly (e.g. display removal or SCK error).
    public var onStopped: ((Int, Error?) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onStopped }
        set { stateLock.lock(); _onStopped = newValue; stateLock.unlock() }
    }

    private let queue: DispatchQueue

    public init(
        paneIndex: Int,
        displayID: CGDirectDisplayID,
        pixelWidth: Int,
        pixelHeight: Int,
        refreshRate: Double,
        tenBit: Bool,
        showsCursor: Bool = true,
        colorSpaceName: CFString
    ) {
        self.paneIndex = paneIndex
        self.displayID = displayID
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.tenBit = tenBit
        self.showsCursor = showsCursor
        self.colorSpaceName = colorSpaceName
        self.queue = DispatchQueue(label: "dev.vsplit.sck.\(paneIndex)", qos: .userInteractive)
        super.init()
    }

    private var isCancelled: Bool {
        stateLock.lock()
        let v = _cancelled
        stateLock.unlock()
        return v
    }

    public func start() {
        stateLock.lock()
        _cancelled = false
        stateLock.unlock()
        Task { [weak self] in
            await self?.startAsync()
        }
    }

    public func stop() {
        stateLock.lock()
        _cancelled = true
        let activeStream = _stream
        _stream = nil
        _onFrame = nil
        _onPermissionDenied = nil
        _onStopped = nil
        stateLock.unlock()

        if let activeStream {
            try? activeStream.removeStreamOutput(self, type: .screen)
            Task { try? await activeStream.stopCapture() }
        }
    }

    private func startAsync() async {
        // Newly created virtual displays can take a few hundred milliseconds to appear in SCShareableContent.
        for attempt in 0..<25 {
            if isCancelled { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if isCancelled { return }
                if let scDisplay = content.displays.first(where: { $0.displayID == displayID }) {
                    try await startStream(scDisplay)
                    return
                }
                if attempt == 0 || attempt % 5 == 0 {
                    Log.info("sck[\(paneIndex)]: waiting for display \(displayID) in SCShareableContent (attempt \(attempt + 1), seen \(content.displays.map(\.displayID)))")
                }
            } catch {
                if isCancelled { return }
                let nsErr = error as NSError
                Log.warn("sck[\(paneIndex)]: SCShareableContent error (\(nsErr.domain) \(nsErr.code)): \(error.localizedDescription)")
                if nsErr.code == -3801 {
                    let cb = onPermissionDenied
                    DispatchQueue.main.async { cb?() }
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        if !isCancelled {
            Log.error("sck[\(paneIndex)]: timed out waiting for display \(displayID)")
            let cb = onStopped
            let idx = paneIndex
            DispatchQueue.main.async { cb?(idx, nil) }
        }
    }

    private func installStreamIfNotCancelled(_ s: SCStream) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if _cancelled { return false }
        _stream = s
        return true
    }

    private func startStream(_ display: SCDisplay) async throws {
        guard !isCancelled else { return }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = pixelWidth
        cfg.height = pixelHeight
        // Fill the texture edge-to-edge under both native-panel pixel capping and 1x fallback without 1 px black bars.
        cfg.scalesToFit = true
        if #available(macOS 14.0, *) {
            cfg.preservesAspectRatio = false
        }
        cfg.pixelFormat = tenBit ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = colorSpaceName
        // `.zero` delivers at the virtual display's native refresh rate without beat-frequency frame drops.
        cfg.minimumFrameInterval = .zero
        // Depth 6 avoids ScreenCaptureKit IOSurface pool starvation when 2-4 panes run at 120-240 Hz.
        cfg.queueDepth = 6
        cfg.showsCursor = showsCursor
        cfg.capturesAudio = false

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()

        if !installStreamIfNotCancelled(s) {
            try? s.removeStreamOutput(self, type: .screen)
            try? await s.stopCapture()
            return
        }
        Log.info("sck[\(paneIndex)]: capturing display \(displayID) at \(pixelWidth)x\(pixelHeight) native \(Int(refreshRate.rounded()))Hz (\(tenBit ? "10-bit" : "BGRA"))")
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        stateLock.lock()
        let cancelled = _cancelled
        let cb = _onFrame
        stateLock.unlock()
        guard !cancelled, let cb else { return }

        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sb) else {
            return
        }
        cb(paneIndex, pixelBuffer, CACurrentMediaTime())
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        stateLock.lock()
        let cancelled = _cancelled
        if _stream === stream { _stream = nil }
        let cb = _onStopped
        stateLock.unlock()

        guard !cancelled else { return }
        Log.warn("sck[\(paneIndex)]: stream stopped with error: \(error.localizedDescription)")
        let idx = paneIndex
        DispatchQueue.main.async { cb?(idx, error) }
    }
}

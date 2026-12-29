import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import ScreenCaptureKit
import os.lock

/// Captures one virtual display via ScreenCaptureKit as zero-copy IOSurface-backed pixel buffers.
/// All mutable lifecycle state (`cancelled`, `stream`, callbacks) is synchronized by `stateLock`.
public final class PaneCapture: NSObject, SCStreamOutput, SCStreamDelegate, PaneCaptureControlling, @unchecked Sendable {
    public let paneIndex: Int
    public let displayID: CGDirectDisplayID
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let needsScaling: Bool
    public let refreshRate: Double
    public let tenBit: Bool
    public let showsCursor: Bool
    public let colorSpaceName: CFString?
    public let queueDepth: Int

    private let stateLock = OSAllocatedUnfairLock()
    private var _onFrame: ((Int, CVPixelBuffer, Double) -> Void)?
    private var _onFirstCompleteFrame: ((Int) -> Void)?
    private var _onPermissionDenied: (() -> Void)?
    private var _onStopped: ((Int, Error?) -> Void)?
    private var _onConfigRestoreFailed: ((Int) -> Void)?
    private var _stream: SCStream?
    private var _desiredFPS: Double?
    private var _appliedFPS: Double?
    private var _reconcilingConfig = false
    private var _deliveredFirstFrame = false
    private var _cancelled = false

    /// Invoked on the capture queue whenever a new complete frame arrives: (paneIndex, pixelBuffer, arrivalTimeSec).
    public var onFrame: ((Int, CVPixelBuffer, Double) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onFrame }
        set { stateLock.lock(); _onFrame = newValue; stateLock.unlock() }
    }

    /// One-shot callback invoked on the main queue when this capture instance delivers its first complete frame.
    public var onFirstCompleteFrame: ((Int) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onFirstCompleteFrame }
        set { stateLock.lock(); _onFirstCompleteFrame = newValue; stateLock.unlock() }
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

    /// Invoked on main queue if restoring native refresh rate fails repeatedly after retries.
    public var onConfigRestoreFailed: ((Int) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onConfigRestoreFailed }
        set { stateLock.lock(); _onConfigRestoreFailed = newValue; stateLock.unlock() }
    }

    private let queue: DispatchQueue

    public init(
        paneIndex: Int,
        displayID: CGDirectDisplayID,
        pixelWidth: Int,
        pixelHeight: Int,
        needsScaling: Bool = true,
        refreshRate: Double,
        tenBit: Bool,
        showsCursor: Bool = true,
        colorSpaceName: CFString?,
        queueDepth: Int = 4,
        initialThrottledFPS: Double? = nil
    ) {
        self.paneIndex = paneIndex
        self.displayID = displayID
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.needsScaling = needsScaling
        self.refreshRate = refreshRate
        self.tenBit = tenBit
        self.showsCursor = showsCursor
        self.colorSpaceName = colorSpaceName
        self.queueDepth = max(3, min(8, queueDepth))
        self._desiredFPS = Self.normalizeFPS(initialThrottledFPS)
        self.queue = DispatchQueue(label: "dev.vsplit.sck.\(paneIndex)", qos: .userInteractive)
        super.init()
    }

    private static func normalizeFPS(_ fps: Double?) -> Double? {
        guard let fps, fps.isFinite, fps >= 1.0 else { return nil }
        return min(480.0, fps.rounded())
    }

    private var isCancelled: Bool {
        stateLock.lock()
        let v = _cancelled
        stateLock.unlock()
        return v
    }

    private var currentDesiredFPS: Double? {
        stateLock.lock()
        let v = _desiredFPS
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
        _desiredFPS = nil
        _appliedFPS = nil
        _reconcilingConfig = false
        _deliveredFirstFrame = false
        _onFrame = nil
        _onFirstCompleteFrame = nil
        _onPermissionDenied = nil
        _onStopped = nil
        _onConfigRestoreFailed = nil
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
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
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

    /// Live-throttles ScreenCaptureKit's capture frame rate (e.g. to 60 fps during Mission Control animations)
    /// via serialized `SCStream.updateConfiguration` calls so overlapping updates never race or stick at a low rate.
    /// Pass `nil` to restore native display refresh rate.
    public func setThrottledFPS(_ fps: Double?) {
        let normalized = Self.normalizeFPS(fps)
        let shouldLaunchLoop: Bool
        stateLock.lock()
        if _cancelled {
            stateLock.unlock()
            return
        }
        _desiredFPS = normalized
        if _stream != nil && !_reconcilingConfig && _appliedFPS != _desiredFPS {
            _reconcilingConfig = true
            shouldLaunchLoop = true
        } else {
            shouldLaunchLoop = false
        }
        stateLock.unlock()

        if shouldLaunchLoop {
            Task { [weak self] in
                await self?.reconcileConfigurationLoop()
            }
        }
    }

    private func makeStreamConfiguration(throttledFPS: Double?) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.width = pixelWidth
        cfg.height = pixelHeight
        // Only enable SCK scaling when capture pixels differ from virtual backing pixels (avoids redundant GPU resample on 1:1).
        cfg.scalesToFit = needsScaling
        if #available(macOS 14.0, *) {
            cfg.preservesAspectRatio = false
            cfg.shouldBeOpaque = true
        }
        cfg.pixelFormat = tenBit ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA
        if let colorSpaceName {
            cfg.colorSpaceName = colorSpaceName
        }
        if let throttledFPS = Self.normalizeFPS(throttledFPS) {
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(throttledFPS))
        } else {
            // `.zero` delivers at the virtual display's native refresh rate without beat-frequency frame drops.
            cfg.minimumFrameInterval = .zero
        }
        cfg.queueDepth = queueDepth
        cfg.showsCursor = showsCursor
        cfg.capturesAudio = false
        return cfg
    }

    private func nextConfigUpdateTarget() -> (stream: SCStream, targetFPS: Double?)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !_cancelled, let s = _stream, _appliedFPS != _desiredFPS else {
            _reconcilingConfig = false
            return nil
        }
        return (s, _desiredFPS)
    }

    private func finishConfigSuccess(stream: SCStream, applied: Double?) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !_cancelled, _stream === stream else {
            _reconcilingConfig = false
            return false
        }
        _appliedFPS = applied
        if _appliedFPS != _desiredFPS {
            return true
        }
        _reconcilingConfig = false
        return false
    }

    private func abortConfigReconcile(stream: SCStream) -> ((Int) -> Void)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        _reconcilingConfig = false
        guard !_cancelled, _stream === stream else { return nil }
        // Escalate only if we failed to restore native refresh rate while currently throttled.
        if _desiredFPS == nil && _appliedFPS != nil {
            return _onConfigRestoreFailed
        }
        return nil
    }

    private func reconcileConfigurationLoop() async {
        let retryDelaysNs: [UInt64] = [50_000_000, 150_000_000, 400_000_000]
        var consecutiveFailures = 0
        while let next = nextConfigUpdateTarget() {
            let cfg = makeStreamConfiguration(throttledFPS: next.targetFPS)
            do {
                try await next.stream.updateConfiguration(cfg)
                consecutiveFailures = 0
                if !finishConfigSuccess(stream: next.stream, applied: next.targetFPS) {
                    break
                }
            } catch {
                consecutiveFailures += 1
                Log.warn("sck[\(paneIndex)]: updateConfiguration(fps=\(next.targetFPS.map { "\(Int($0))" } ?? "native")) failed (attempt \(consecutiveFailures)): \(error.localizedDescription)")
                if consecutiveFailures <= retryDelaysNs.count {
                    let delay = retryDelaysNs[consecutiveFailures - 1]
                    try? await Task.sleep(nanoseconds: delay)
                    continue
                }
                if let failCb = abortConfigReconcile(stream: next.stream) {
                    let idx = paneIndex
                    DispatchQueue.main.async { failCb(idx) }
                }
                break
            }
        }
    }

    private func installStreamIfNotCancelled(_ s: SCStream, appliedFPS: Double?) -> (installed: Bool, needsReconcile: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if _cancelled { return (false, false) }
        _stream = s
        _appliedFPS = appliedFPS
        if !_reconcilingConfig && _appliedFPS != _desiredFPS {
            _reconcilingConfig = true
            return (true, true)
        }
        return (true, false)
    }

    private func startStream(_ display: SCDisplay) async throws {
        guard !isCancelled else { return }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let initialThrottle = currentDesiredFPS
        let cfg = makeStreamConfiguration(throttledFPS: initialThrottle)

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()

        let install = installStreamIfNotCancelled(s, appliedFPS: initialThrottle)
        if !install.installed {
            try? s.removeStreamOutput(self, type: .screen)
            try? await s.stopCapture()
            return
        }
        if install.needsReconcile {
            Task { [weak self] in
                await self?.reconcileConfigurationLoop()
            }
        }
        Log.info("sck[\(paneIndex)]: capturing display \(displayID) at \(pixelWidth)x\(pixelHeight) native \(Int(refreshRate.rounded()))Hz (\(tenBit ? "10-bit" : "BGRA"))")
    }

    // Pre-bridged, permanently retained CoreFoundation keys to avoid ObjC/Swift Array+Dictionary bridging on every frame.
    private static let cfStatusKey = UnsafeRawPointer(Unmanaged.passRetained(SCStreamFrameInfo.status.rawValue as CFString).toOpaque())
    private static let cfDisplayTimeKey = UnsafeRawPointer(Unmanaged.passRetained(SCStreamFrameInfo.displayTime.rawValue as CFString).toOpaque())

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }

        // Zero-allocation CoreFoundation attachment lookup (eliminates ~35% of real VSplit CPU vs Swift bridging).
        guard let cfArray = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false),
              CFArrayGetCount(cfArray) > 0,
              let rawDictPtr = CFArrayGetValueAtIndex(cfArray, 0) else {
            return
        }
        let dictRef = Unmanaged<CFTypeRef>.fromOpaque(rawDictPtr).takeUnretainedValue()
        guard CFGetTypeID(dictRef) == CFDictionaryGetTypeID() else { return }
        let cfDict = unsafeBitCast(rawDictPtr, to: CFDictionary.self)
        guard let rawStatusPtr = CFDictionaryGetValue(cfDict, Self.cfStatusKey) else { return }
        let statusRef = Unmanaged<CFTypeRef>.fromOpaque(rawStatusPtr).takeUnretainedValue()
        guard CFGetTypeID(statusRef) == CFNumberGetTypeID() else { return }
        let statusNum = unsafeBitCast(rawStatusPtr, to: CFNumber.self)
        var rawStatus: Int = -1
        guard CFNumberGetValue(statusNum, .longType, &rawStatus),
              rawStatus == SCFrameStatus.complete.rawValue,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sb) else {
            return
        }

        stateLock.lock()
        let cancelled = _cancelled
        let cb = _onFrame
        var firstCb: ((Int) -> Void)?
        if !cancelled && !_deliveredFirstFrame {
            _deliveredFirstFrame = true
            firstCb = _onFirstCompleteFrame
        }
        stateLock.unlock()
        guard !cancelled, let cb else { return }

        if let firstCb {
            let idx = paneIndex
            DispatchQueue.main.async { firstCb(idx) }
        }

        // Prefer SCStreamFrameInfo.displayTime (true source display timestamp in Mach ticks -> CACurrentMediaTime)
        // when valid and within a sane 1s window of arrival time so latency stats reflect real capture + GPU + scanout delay.
        let arrivalSec = CACurrentMediaTime()
        var frameSec = arrivalSec
        if let rawTimePtr = CFDictionaryGetValue(cfDict, Self.cfDisplayTimeKey) {
            let timeRef = Unmanaged<CFTypeRef>.fromOpaque(rawTimePtr).takeUnretainedValue()
            if CFGetTypeID(timeRef) == CFNumberGetTypeID() {
                let timeNum = unsafeBitCast(rawTimePtr, to: CFNumber.self)
                var displayTicks: Int64 = 0
                if CFNumberGetValue(timeNum, .sInt64Type, &displayTicks), displayTicks > 0 {
                    let displaySec = Self.machTicksToSeconds(UInt64(displayTicks))
                    if displaySec > 0 && displaySec <= arrivalSec && (arrivalSec - displaySec) < 1.0 {
                        frameSec = displaySec
                    }
                }
            }
        }
        cb(paneIndex, pixelBuffer, frameSec)
    }

    private static let machTimebaseScale: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return 1e-9 }
        return Double(info.numer) / Double(info.denom) * 1e-9
    }()

    private static func machTicksToSeconds(_ ticks: UInt64) -> Double {
        Double(ticks) * machTimebaseScale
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

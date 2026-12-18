import AppKit
import CoreGraphics
import Foundation

/// Metadata for a connected physical display that VSplit can target.
public struct PhysicalDisplay: Identifiable, Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    /// Persistent identity across unplug/replug cycles (UUID when available, else vendor:model:serial).
    public let uuid: String
    public let name: String
    public let vendorID: UInt32
    public let modelID: UInt32
    public let serialNumber: UInt32
    public let isBuiltIn: Bool
    public let bounds: CGRect
    public let pointWidth: Int
    public let pointHeight: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// True native physical pixel width of the monitor panel (detects scaled HiDPI oversampling).
    public let nativePixelWidth: Int
    /// True native physical pixel height of the monitor panel.
    public let nativePixelHeight: Int
    public let backingScale: Int
    public let refreshRate: Double
    public let sizeInMillimeters: CGSize

    public init(
        displayID: CGDirectDisplayID,
        uuid: String,
        name: String,
        vendorID: UInt32,
        modelID: UInt32,
        serialNumber: UInt32,
        isBuiltIn: Bool,
        bounds: CGRect,
        pointWidth: Int,
        pointHeight: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        nativePixelWidth: Int? = nil,
        nativePixelHeight: Int? = nil,
        backingScale: Int,
        refreshRate: Double,
        sizeInMillimeters: CGSize
    ) {
        self.displayID = displayID
        self.uuid = uuid
        self.name = name
        self.vendorID = vendorID
        self.modelID = modelID
        self.serialNumber = serialNumber
        self.isBuiltIn = isBuiltIn
        self.bounds = bounds
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.nativePixelWidth = nativePixelWidth ?? pixelWidth
        self.nativePixelHeight = nativePixelHeight ?? pixelHeight
        self.backingScale = backingScale
        self.refreshRate = refreshRate
        self.sizeInMillimeters = sizeInMillimeters
    }

    public var isScaledHiDPI: Bool {
        pixelWidth > nativePixelWidth || pixelHeight > nativePixelHeight
    }

    public var id: String { uuid }

    public var aspectRatio: Double {
        guard pointHeight > 0 else { return 0 }
        return Double(pointWidth) / Double(pointHeight)
    }

    public var isUltrawide: Bool {
        !isBuiltIn && aspectRatio >= VSplitConstants.ultrawideAspectThreshold
    }

    public var resolutionSummary: String {
        let hz = Int(refreshRate.rounded())
        let hidpi = backingScale > 1 ? " HiDPI" : ""
        return "\(pixelWidth)×\(pixelHeight)\(hidpi) · \(hz) Hz"
    }

    public var pointSummary: String {
        "\(pointWidth)×\(pointHeight) pt"
    }
}

public enum DisplayEnumerator {
    /// Returns true if `displayID` is one of VSplit's own virtual displays.
    public static func isVSplitVirtual(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(displayID) == VSplitConstants.virtualVendorID
    }

    /// Returns true if `displayID` is macOS's built-in headless fallback display ('unkn'/'virt').
    public static func isHeadlessFallback(_ displayID: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(displayID) == 0x756E_6B6E && CGDisplayModelNumber(displayID) == 0x7669_7274
    }

    /// Returns a stable identifier string for a display across unplug/replug and reboot.
    public static func persistentUUID(for displayID: CGDirectDisplayID) -> String {
        if let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
           let str = CFUUIDCreateString(nil, cfUUID) as String?,
           !str.isEmpty {
            return str
        }
        let v = CGDisplayVendorNumber(displayID)
        let m = CGDisplayModelNumber(displayID)
        let s = CGDisplaySerialNumber(displayID)
        return String(format: "%04x:%04x:%08x", v, m, s)
    }

    /// Lists all active non-mirrored physical displays (external first, then built-in).
    /// Pass `includeVirtualIDs` only in simulation/test modes where a simulated ultrawide is treated as physical.
    public static func physicalDisplays(includingSimulated simulatedID: CGDirectDisplayID? = nil) -> [PhysicalDisplay] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }

        let screensByID: [CGDirectDisplayID: NSScreen] = Dictionary(
            NSScreen.screens.compactMap { screen in
                guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                return (num.uint32Value, screen)
            },
            uniquingKeysWith: { first, _ in first }
        )

        var result: [PhysicalDisplay] = []
        for id in ids.prefix(Int(count)) {
            if isHeadlessFallback(id) { continue }
            if isVSplitVirtual(id) && id != simulatedID { continue }
            if CGDisplayIsActive(id) == 0 { continue }
            if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { continue }

            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let screen = screensByID[id]

            let pointW = mode?.width ?? Int(bounds.width)
            let pointH = mode?.height ?? Int(bounds.height)
            let backingScaleFactor = Int((screen?.backingScaleFactor ?? 1).rounded())
            let pixelW = mode?.pixelWidth ?? (pointW * max(1, backingScaleFactor))
            let pixelH = mode?.pixelHeight ?? (pointH * max(1, backingScaleFactor))
            let scale = (backingScaleFactor >= 2 || pixelW >= pointW * 2) ? 2 : 1

            var hz = mode?.refreshRate ?? 0
            if hz < 1 {
                if let maxFPS = screen?.maximumFramesPerSecond, maxFPS > 0 {
                    hz = Double(maxFPS)
                } else {
                    hz = 60.0
                }
            }

            let isBuiltIn = CGDisplayIsBuiltin(id) != 0
            let fallbackName = isBuiltIn ? "Built-in Display" : "External Display \(id)"
            let name = screen?.localizedName ?? fallbackName
            let sizeMM = CGDisplayScreenSize(id)
            let nativeSize = detectNativePanelPixels(displayID: id, fallbackW: pixelW, fallbackH: pixelH)

            result.append(PhysicalDisplay(
                displayID: id,
                uuid: persistentUUID(for: id),
                name: name,
                vendorID: CGDisplayVendorNumber(id),
                modelID: CGDisplayModelNumber(id),
                serialNumber: CGDisplaySerialNumber(id),
                isBuiltIn: isBuiltIn,
                bounds: bounds,
                pointWidth: pointW,
                pointHeight: pointH,
                pixelWidth: pixelW,
                pixelHeight: pixelH,
                nativePixelWidth: nativeSize.width,
                nativePixelHeight: nativeSize.height,
                backingScale: scale,
                refreshRate: hz,
                sizeInMillimeters: sizeMM
            ))
        }

        // Prefer ultrawides first, then other external displays, then built-in.
        return result.sorted { a, b in
            if a.isUltrawide != b.isUltrawide { return a.isUltrawide }
            if a.isBuiltIn != b.isBuiltIn { return !a.isBuiltIn }
            return a.pixelWidth > b.pixelWidth
        }
    }

    /// Returns the NSScreen matching a CoreGraphics display ID.
    public static func nsScreen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
    }

    /// Detects the monitor's true native physical panel pixel dimensions.
    /// Prefers modes tagged with `kDisplayModeNativeFlag` (accurate on Apple Studio Display 5K, Pro Display XDR 6K,
    /// built-in MacBook Liquid Retina XDR, and 49"/57" ultrawides in scaled HiDPI), falling back safely to the
    /// current mode's pixels so Retina panels are never accidentally capped down to 1× logical resolution.
    private static func detectNativePanelPixels(
        displayID: CGDirectDisplayID,
        fallbackW: Int,
        fallbackH: Int
    ) -> (width: Int, height: Int) {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode], !modes.isEmpty else {
            return (fallbackW, fallbackH)
        }

        // 1. Hardware-flagged native panel modes (IOKit kDisplayModeNativeFlag = 0x02000000).
        let nativeFlag: UInt32 = 0x0200_0000
        let defaultFlag: UInt32 = 0x0000_0004
        let nativeModes = modes.filter { ($0.ioFlags & nativeFlag) != 0 }
        if let bestNative = nativeModes.max(by: { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }),
           bestNative.pixelWidth > 0, bestNative.pixelHeight > 0 {
            return (bestNative.pixelWidth, bestNative.pixelHeight)
        }

        // 2. Fallback: largest 1:1 mode, but never lower than the display's default mode pixel count (protects Retina panels).
        let defaultMax = modes
            .filter { ($0.ioFlags & defaultFlag) != 0 }
            .max(by: { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) })
        let minAllowedArea = (defaultMax?.pixelWidth ?? 0) * (defaultMax?.pixelHeight ?? 0)

        let oneToOne = modes.filter { $0.width == $0.pixelWidth && $0.height == $0.pixelHeight }
        if let best = oneToOne.max(by: { ($0.pixelWidth * $0.pixelHeight) < ($1.pixelWidth * $1.pixelHeight) }),
           best.pixelWidth > 0, best.pixelHeight > 0,
           best.pixelWidth * best.pixelHeight >= minAllowedArea {
            return (best.pixelWidth, best.pixelHeight)
        }

        return (fallbackW, fallbackH)
    }
}

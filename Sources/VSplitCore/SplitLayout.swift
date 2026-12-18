import CoreGraphics
import Foundation

/// A split configuration describing how a physical monitor is partitioned into virtual displays.
public enum SplitLayout: Codable, Equatable, Hashable, Sendable {
    case single
    case even2                // 50 / 50
    case wideLeft             // 60 / 40
    case wideRight            // 40 / 60
    case centerFocus          // 25 / 50 / 25
    case even3                // 33 / 33 / 33
    case custom([Double])     // Arbitrary 2- or 3-pane positive ratios

    public static let presets: [SplitLayout] = [
        .single, .even2, .wideLeft, .wideRight, .centerFocus, .even3
    ]

    public var isSplit: Bool {
        normalizedRatios.count > 1
    }

    /// Normalized positive ratios summing to 1.0.
    public var normalizedRatios: [Double] {
        let raw: [Double]
        switch self {
        case .single: return [1.0]
        case .even2: raw = [0.5, 0.5]
        case .wideLeft: raw = [0.6, 0.4]
        case .wideRight: raw = [0.4, 0.6]
        case .centerFocus: raw = [0.25, 0.50, 0.25]
        case .even3: raw = [1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0]
        case .custom(let values):
            let valid = values.filter { $0.isFinite && $0 > 0.05 }
            if valid.count < 2 { return [1.0] }
            raw = Array(valid.prefix(3))
        }
        let sum = raw.reduce(0, +)
        guard sum > 0 else { return [1.0] }
        return raw.map { $0 / sum }
    }

    public var paneCount: Int { normalizedRatios.count }

    public var shortTitle: String {
        switch self {
        case .single: return "Single"
        case .even2: return "50 / 50"
        case .wideLeft: return "60 / 40"
        case .wideRight: return "40 / 60"
        case .centerFocus: return "25 / 50 / 25"
        case .even3: return "33 / 33 / 33"
        case .custom(let r):
            let pcts = normalizedRatios.map { "\(Int(($0 * 100).rounded()))" }
            return r.count >= 2 ? pcts.joined(separator: " / ") : "Custom"
        }
    }

    public var detailTitle: String {
        switch self {
        case .single: return "Single Display"
        case .even2: return "Two Equal (50 / 50)"
        case .wideLeft: return "Primary Left (60 / 40)"
        case .wideRight: return "Primary Right (40 / 60)"
        case .centerFocus: return "Center Focus (25 / 50 / 25)"
        case .even3: return "Three Equal (33 / 33 / 33)"
        case .custom: return "Custom (\(shortTitle))"
        }
    }

    public var id: String {
        switch self {
        case .single: return "single"
        case .even2: return "even2"
        case .wideLeft: return "wideLeft"
        case .wideRight: return "wideRight"
        case .centerFocus: return "centerFocus"
        case .even3: return "even3"
        case .custom: return "custom-\(shortTitle)"
        }
    }

    /// Parses a CLI layout string like "50/50", "60/40", "25/50/25", "33/33/33", "single", or "70/30".
    public static func parse(_ string: String) -> SplitLayout? {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch s {
        case "single", "off", "1": return .single
        case "50/50", "50:50", "even2", "2": return .even2
        case "60/40", "60:40", "wideleft": return .wideLeft
        case "40/60", "40:60", "wideright": return .wideRight
        case "25/50/25", "25:50:25", "center", "centerfocus": return .centerFocus
        case "33/33/33", "33:33:33", "even3", "3": return .even3
        default:
            let parts = s.split(whereSeparator: { $0 == "/" || $0 == ":" || $0 == "," })
                .compactMap { Double($0) }
            guard parts.count >= 2 && parts.count <= 3 && parts.allSatisfy({ $0 > 0 }) else { return nil }
            let sum = parts.reduce(0, +)
            return .custom(parts.map { $0 / sum })
        }
    }
}

/// Geometry and virtual-display specification for one pane of a split physical monitor.
public struct SplitPaneSpec: Equatable, Sendable {
    public let index: Int
    public let name: String
    public let pointWidth: Int
    public let pointHeight: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scale: Int
    public let refreshRate: Double
    public let sizeInMillimeters: CGSize
    /// Destination viewport inside the physical canvas in pixels (origin top-left).
    public let canvasRectPx: CGRect
    /// Destination rectangle inside the physical display in points (origin top-left).
    public let canvasRectPt: CGRect

    public init(
        index: Int,
        name: String,
        pointWidth: Int,
        pointHeight: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        scale: Int,
        refreshRate: Double,
        sizeInMillimeters: CGSize,
        canvasRectPx: CGRect,
        canvasRectPt: CGRect
    ) {
        self.index = index
        self.name = name
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scale = scale
        self.refreshRate = refreshRate
        self.sizeInMillimeters = sizeInMillimeters
        self.canvasRectPx = canvasRectPx
        self.canvasRectPt = canvasRectPt
    }
}

public enum SplitPlanner {
    /// Computes exact, 1:1 pixel-aligned virtual display panes for a physical display and split layout.
    /// Guarantees that pane point widths sum strictly to `pointWidth` and pixel viewports tile `canvasPixelWidth`
    /// without gaps or seams.
    public static func plan(
        pointWidth: Int,
        pointHeight: Int,
        canvasPixelWidth: Int,
        canvasPixelHeight: Int,
        scale: Int,
        refreshRate: Double,
        physicalSizeMM: CGSize,
        layout: SplitLayout
    ) -> [SplitPaneSpec] {
        let ratios = layout.normalizedRatios
        let minW = VSplitConstants.minPanePointWidth
        guard ratios.count >= 2,
              pointWidth >= ratios.count * minW,
              pointHeight > 0,
              canvasPixelWidth > 0,
              canvasPixelHeight > 0 else { return [] }
        let clampedScale = max(1, min(2, scale))
        let safeHz = refreshRate > 1 ? refreshRate : 60.0

        // Compute integer point widths summing strictly to pointWidth.
        // Align interior panes to multiples of 8 points when pointWidth is divisible by 8 (true for 5120, 3840, 3440,
        // 7680, etc.) so virtual display framebuffers and IOSurface strides stay cleanly aligned on Apple Silicon.
        let align = (pointWidth % 8 == 0) ? 8 : ((pointWidth % 2 == 0) ? 2 : 1)
        var pointWidths: [Int] = []
        var usedPt = 0
        for i in 0..<ratios.count {
            if i == ratios.count - 1 {
                pointWidths.append(max(1, pointWidth - usedPt))
            } else {
                var w = Int((Double(pointWidth) * ratios[i]).rounded())
                if align > 1 {
                    w = ((w + align / 2) / align) * align
                }
                let remainingMin = (ratios.count - 1 - i) * minW
                w = max(minW, min(w, pointWidth - usedPt - remainingMin))
                if align > 1 && w % align != 0 {
                    w = max(minW, (w / align) * align)
                }
                pointWidths.append(w)
                usedPt += w
            }
        }

        // Compute exact canvas pixel viewports tiling canvasPixelWidth without gaps.
        var pixelWidths: [Int] = []
        var usedPx = 0
        for i in 0..<pointWidths.count {
            if i == pointWidths.count - 1 {
                pixelWidths.append(max(1, canvasPixelWidth - usedPx))
            } else {
                let exact = Double(pointWidths[i]) / Double(pointWidth) * Double(canvasPixelWidth)
                let w = max(1, Int(exact.rounded()))
                pixelWidths.append(w)
                usedPx += w
            }
        }

        let names = paneNames(count: pointWidths.count)
        let physMMW = physicalSizeMM.width > 50 ? physicalSizeMM.width : 1200.0
        let physMMH = physicalSizeMM.height > 50 ? physicalSizeMM.height : 340.0

        var specs: [SplitPaneSpec] = []
        var ptX = 0
        var pxX = 0
        for i in 0..<pointWidths.count {
            let pw = pointWidths[i]
            let destPxW = pixelWidths[i]
            let vdPxW = pw * clampedScale
            let vdPxH = pointHeight * clampedScale
            let frac = Double(pw) / Double(pointWidth)
            let mm = CGSize(width: max(50, physMMW * frac), height: physMMH)
            let spec = SplitPaneSpec(
                index: i,
                name: names[i],
                pointWidth: pw,
                pointHeight: pointHeight,
                pixelWidth: vdPxW,
                pixelHeight: vdPxH,
                scale: clampedScale,
                refreshRate: safeHz,
                sizeInMillimeters: mm,
                canvasRectPx: CGRect(x: pxX, y: 0, width: destPxW, height: canvasPixelHeight),
                canvasRectPt: CGRect(x: ptX, y: 0, width: pw, height: pointHeight)
            )
            specs.append(spec)
            ptX += pw
            pxX += destPxW
        }
        return specs
    }

    public static func paneNames(count: Int) -> [String] {
        switch count {
        case 2: return ["VSplit Left", "VSplit Right"]
        case 3: return ["VSplit Left", "VSplit Center", "VSplit Right"]
        default: return (0..<count).map { "VSplit \($0 + 1)" }
        }
    }
}

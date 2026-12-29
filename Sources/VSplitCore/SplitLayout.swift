import CoreGraphics
import Foundation

/// A split configuration describing how a physical monitor is partitioned into 1–4 independent virtual displays.
/// Supports both 1D column layouts and 2D grid layouts (Main + 2 Stacked, 2×2 Quad).
public enum SplitLayout: Codable, Equatable, Hashable, Sendable {
    case single
    case even2                // 50 / 50
    case wideLeft             // 60 / 40
    case wideRight            // 40 / 60
    case centerFocus          // 25 / 50 / 25
    case even3                // 33 / 33 / 33
    case mainAndStack         // 60% full-height left + two 40% stacked right
    case even4                // 25 / 25 / 25 / 25 (4 columns)
    case quad2x2              // 2×2 grid (4 displays)
    case custom([Double])     // Arbitrary 2-, 3-, or 4-column positive ratios

    public static let presets: [SplitLayout] = [
        .single, .even2, .wideLeft,
        .wideRight, .centerFocus, .even3,
        .mainAndStack, .even4, .quad2x2,
    ]

    public var isSplit: Bool {
        normalizedRects.count > 1
    }

    public var is2DGrid: Bool {
        switch self {
        case .mainAndStack, .quad2x2: return true
        default: return false
        }
    }

    /// Normalized positive horizontal ratios for 1D column layouts (sums to 1.0).
    public var normalizedRatios: [Double] {
        let raw: [Double]
        switch self {
        case .single: return [1.0]
        case .even2: raw = [0.5, 0.5]
        case .wideLeft: raw = [0.6, 0.4]
        case .wideRight: raw = [0.4, 0.6]
        case .centerFocus: raw = [0.25, 0.50, 0.25]
        case .even3: raw = [1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0]
        case .mainAndStack: raw = [0.6, 0.4]
        case .even4: raw = [0.25, 0.25, 0.25, 0.25]
        case .quad2x2: raw = [0.5, 0.5]
        case .custom(let values):
            let valid = values.filter { $0.isFinite && $0 > 0.05 }
            if valid.count < 2 { return [1.0] }
            raw = Array(valid.prefix(4))
        }
        let sum = raw.reduce(0, +)
        guard sum > 0 else { return [1.0] }
        return raw.map { $0 / sum }
    }

    /// Normalized pane rectangles in `[0, 1] × [0, 1]` (origin top-left).
    public var normalizedRects: [CGRect] {
        switch self {
        case .mainAndStack:
            return [
                CGRect(x: 0.0, y: 0.0, width: 0.6, height: 1.0),
                CGRect(x: 0.6, y: 0.0, width: 0.4, height: 0.5),
                CGRect(x: 0.6, y: 0.5, width: 0.4, height: 0.5),
            ]
        case .quad2x2:
            return [
                CGRect(x: 0.0, y: 0.0, width: 0.5, height: 0.5),
                CGRect(x: 0.5, y: 0.0, width: 0.5, height: 0.5),
                CGRect(x: 0.0, y: 0.5, width: 0.5, height: 0.5),
                CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5),
            ]
        default:
            let ratios = normalizedRatios
            var rects: [CGRect] = []
            var x = 0.0
            for (i, r) in ratios.enumerated() {
                let w = (i == ratios.count - 1) ? max(0, 1.0 - x) : r
                rects.append(CGRect(x: x, y: 0.0, width: w, height: 1.0))
                x += w
            }
            return rects
        }
    }

    public var paneCount: Int { normalizedRects.count }

    public var shortTitle: String {
        switch self {
        case .single: return "Single"
        case .even2: return "50 / 50"
        case .wideLeft: return "60 / 40"
        case .wideRight: return "40 / 60"
        case .centerFocus: return "25 / 50 / 25"
        case .even3: return "33 / 33 / 33"
        case .mainAndStack: return "Main + 2"
        case .even4: return "4 Cols"
        case .quad2x2: return "2×2 Quad"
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
        case .mainAndStack: return "Main Left + 2 Stacked Right"
        case .even4: return "Four Columns (25 / 25 / 25 / 25)"
        case .quad2x2: return "Four Displays (2×2 Quad)"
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
        case .mainAndStack: return "mainAndStack"
        case .even4: return "even4"
        case .quad2x2: return "quad2x2"
        case .custom: return "custom-\(shortTitle)"
        }
    }

    /// Parses a CLI layout string like "50/50", "60/40", "25/50/25", "33/33/33", "main+2", "4cols", "2x2", "single".
    public static func parse(_ string: String) -> SplitLayout? {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch s {
        case "single", "off", "1": return .single
        case "50/50", "50:50", "even2", "2": return .even2
        case "60/40", "60:40", "wideleft": return .wideLeft
        case "40/60", "40:60", "wideright": return .wideRight
        case "25/50/25", "25:50:25", "center", "centerfocus": return .centerFocus
        case "33/33/33", "33:33:33", "even3", "3": return .even3
        case "main+2", "mainstack", "mainandstack": return .mainAndStack
        case "25/25/25/25", "4cols", "even4", "4": return .even4
        case "2x2", "quad", "quad2x2": return .quad2x2
        default:
            let tokens = s.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" || $0 == ":" || $0 == "," })
            guard tokens.count >= 2 && tokens.count <= 4 else { return nil }
            var parts: [Double] = []
            parts.reserveCapacity(tokens.count)
            for token in tokens {
                let trimmed = token.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, let v = Double(trimmed), v.isFinite, v > 0 else { return nil }
                parts.append(v)
            }
            let sum = parts.reduce(0, +)
            guard sum.isFinite && sum > 0 else { return nil }
            let normalized = parts.map { $0 / sum }
            // Reject tiny ratios (<= 5%) instead of silently dropping them and altering pane count.
            guard normalized.allSatisfy({ $0 > 0.05 }) else { return nil }
            return .custom(normalized)
        }
    }
}

/// Geometry and virtual-display specification for one pane of a split physical monitor.
public struct SplitPaneSpec: Equatable, Sendable {
    public let index: Int
    public let name: String
    public let pointWidth: Int
    public let pointHeight: Int
    /// Virtual display backing pixel width (`pointWidth * scale`).
    public let pixelWidth: Int
    /// Virtual display backing pixel height (`pointHeight * scale`).
    public let pixelHeight: Int
    /// ScreenCaptureKit capture width (equals `pixelWidth`, or panel-native capped width when enabled).
    public let captureWidth: Int
    /// ScreenCaptureKit capture height (equals `pixelHeight`, or panel-native capped height when enabled).
    public let captureHeight: Int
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
        captureWidth: Int? = nil,
        captureHeight: Int? = nil,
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
        self.captureWidth = captureWidth ?? pixelWidth
        self.captureHeight = captureHeight ?? pixelHeight
        self.scale = scale
        self.refreshRate = refreshRate
        self.sizeInMillimeters = sizeInMillimeters
        self.canvasRectPx = canvasRectPx
        self.canvasRectPt = canvasRectPt
    }
}

public enum SplitPlanner {
    /// Minimum logical height (in points) for a vertical grid pane (e.g., 2×2 Quad or Main + 2 Stacked).
    /// 480 pt permits 1080 pt (540 pt/pane) and 1440 pt (720 pt/pane) while rejecting unusable cramped panes.
    public static let minPanePointHeight: Int = 480

    /// Computes exact, 8-point aligned 1D or 2D virtual display panes for a physical display and split layout.
    /// Guarantees pane point rects tile `pointWidth × pointHeight` strictly without gaps, and pixel viewports
    /// tile `canvasPixelWidth × canvasPixelHeight` strictly without gaps.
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
        let normRects = layout.normalizedRects
        guard normRects.count >= 2,
              pointWidth > 0, pointHeight > 0,
              canvasPixelWidth > 0, canvasPixelHeight > 0 else { return [] }

        let clampedScale = max(1, min(2, scale))
        let safeHz = refreshRate > 1 ? refreshRate : 60.0
        let physMMW = physicalSizeMM.width > 50 ? physicalSizeMM.width : 1200.0
        let physMMH = physicalSizeMM.height > 50 ? physicalSizeMM.height : 340.0

        // Snap unique X and Y grid boundaries to clean 8-point / 2-point aligned coordinates so adjacent panes
        // always share exact seam coordinates with zero gaps or overlaps.
        let xSplits = uniqueSortedBoundaries(normRects.flatMap { [$0.minX, $0.maxX] })
        let ySplits = uniqueSortedBoundaries(normRects.flatMap { [$0.minY, $0.maxY] })

        let minW = VSplitConstants.minPanePointWidth
        guard pointWidth >= (xSplits.count - 1) * minW,
              pointHeight >= (ySplits.count - 1) * minPanePointHeight else {
            return []
        }

        let xPt = mapBoundaries(xSplits, total: pointWidth, minSpan: minW)
        let yPt = mapBoundaries(ySplits, total: pointHeight, minSpan: minPanePointHeight)
        let xPx = mapPixelBoundaries(xPt, totalPt: pointWidth, totalPx: canvasPixelWidth)
        let yPx = mapPixelBoundaries(yPt, totalPt: pointHeight, totalPx: canvasPixelHeight)

        let names = paneNames(for: layout)
        var specs: [SplitPaneSpec] = []
        specs.reserveCapacity(normRects.count)

        for (i, nr) in normRects.enumerated() {
            guard let xi0 = nearestIndex(nr.minX, in: xSplits),
                  let xi1 = nearestIndex(nr.maxX, in: xSplits),
                  let yi0 = nearestIndex(nr.minY, in: ySplits),
                  let yi1 = nearestIndex(nr.maxY, in: ySplits),
                  xi1 > xi0, yi1 > yi0 else { continue }

            let ptX = xPt[xi0], ptW = xPt[xi1] - xPt[xi0]
            let ptY = yPt[yi0], ptH = yPt[yi1] - yPt[yi0]
            let pxX = xPx[xi0], pxW = xPx[xi1] - xPx[xi0]
            let pxY = yPx[yi0], pxH = yPx[yi1] - yPx[yi0]

            guard ptW >= minW, ptH >= minPanePointHeight, pxW > 0, pxH > 0 else { return [] }

            let vdPxW = ptW * clampedScale
            let vdPxH = ptH * clampedScale
            // Capture at the smaller of virtual backing pixels and destination canvas pixels (saves ~55% bandwidth
            // on scaled HiDPI monitors when native-panel pixel cap is enabled, and stays 1:1 otherwise).
            let capW = min(vdPxW, pxW)
            let capH = min(vdPxH, pxH)

            let fracW = Double(ptW) / Double(pointWidth)
            let fracH = Double(ptH) / Double(pointHeight)
            let mm = CGSize(width: max(50, physMMW * fracW), height: max(50, physMMH * fracH))

            specs.append(SplitPaneSpec(
                index: i,
                name: i < names.count ? names[i] : "VSplit \(i + 1)",
                pointWidth: ptW,
                pointHeight: ptH,
                pixelWidth: vdPxW,
                pixelHeight: vdPxH,
                captureWidth: capW,
                captureHeight: capH,
                scale: clampedScale,
                refreshRate: safeHz,
                sizeInMillimeters: mm,
                canvasRectPx: CGRect(x: pxX, y: pxY, width: pxW, height: pxH),
                canvasRectPt: CGRect(x: ptX, y: ptY, width: ptW, height: ptH)
            ))
        }

        return specs.count == normRects.count ? specs : []
    }

    public static func paneNames(for layout: SplitLayout) -> [String] {
        switch layout {
        case .mainAndStack:
            return ["VSplit Left", "VSplit Top Right", "VSplit Bottom Right"]
        case .quad2x2:
            return ["VSplit Top Left", "VSplit Top Right", "VSplit Bottom Left", "VSplit Bottom Right"]
        case .even4:
            return ["VSplit 1", "VSplit 2", "VSplit 3", "VSplit 4"]
        default:
            let count = layout.paneCount
            switch count {
            case 2: return ["VSplit Left", "VSplit Right"]
            case 3: return ["VSplit Left", "VSplit Center", "VSplit Right"]
            default: return (0..<count).map { "VSplit \($0 + 1)" }
            }
        }
    }

    private static func uniqueSortedBoundaries(_ values: [CGFloat]) -> [Double] {
        let sorted = values.map(Double.init).sorted()
        var out: [Double] = []
        for v in sorted {
            if let last = out.last, abs(v - last) < 0.001 { continue }
            out.append(v)
        }
        return out
    }

    private static func nearestIndex(_ v: CGFloat, in sorted: [Double]) -> Int? {
        let d = Double(v)
        return sorted.enumerated().min(by: { abs($0.element - d) < abs($1.element - d) })?.offset
    }

    private static func mapBoundaries(_ norm: [Double], total: Int, minSpan: Int) -> [Int] {
        guard norm.count >= 2 else { return [0, total] }
        let align = (total % 8 == 0) ? 8 : ((total % 2 == 0) ? 2 : 1)
        var out = Array(repeating: 0, count: norm.count)
        out[0] = 0
        out[norm.count - 1] = total
        for i in 1..<(norm.count - 1) {
            let exact = Double(total) * norm[i]
            var pos = Int(exact.rounded())
            let isExactEven = abs(exact - Double(pos)) < 0.001 && pos % 2 == 0
            if !isExactEven && align > 1 {
                pos = ((pos + align / 2) / align) * align
            }
            let minPos = out[i - 1] + minSpan
            let maxPos = total - (norm.count - 1 - i) * minSpan
            pos = max(minPos, min(pos, maxPos))
            if !isExactEven && align > 1 && pos % align != 0 {
                let snapped = (pos / align) * align
                if snapped >= minPos { pos = snapped }
            }
            out[i] = pos
        }
        return out
    }

    private static func mapPixelBoundaries(_ pt: [Int], totalPt: Int, totalPx: Int) -> [Int] {
        var out = Array(repeating: 0, count: pt.count)
        out[0] = 0
        out[pt.count - 1] = totalPx
        for i in 1..<(pt.count - 1) {
            let exact = Double(pt[i]) / Double(totalPt) * Double(totalPx)
            out[i] = max(out[i - 1] + 1, min(totalPx - (pt.count - 1 - i), Int(exact.rounded())))
        }
        return out
    }
}

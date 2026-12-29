import CoreGraphics
import CVirtualDisplay
import Foundation

/// A single live virtual display backed by Apple's private CGVirtualDisplay SPI.
/// The display stays attached to WindowServer for the lifetime of this object.
public final class VirtualDisplay: VirtualDisplayHandle {
    public let spec: SplitPaneSpec
    public let slot: Int
    private let display: CGVirtualDisplay

    public var displayID: CGDirectDisplayID { display.displayID }
    public var bounds: CGRect { CGDisplayBounds(displayID) }

    public init?(spec: SplitPaneSpec, slot: Int, wideGamut: Bool = false, onTerminated: ((CGDirectDisplayID) -> Void)? = nil) {
        self.spec = spec
        self.slot = slot

        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue.global(qos: .userInteractive)
        desc.name = spec.name
        desc.maxPixelsWide = UInt32(spec.pixelWidth)
        desc.maxPixelsHigh = UInt32(spec.pixelHeight)
        desc.sizeInMillimeters = spec.sizeInMillimeters
        desc.vendorID = VSplitConstants.virtualVendorID
        desc.productID = VSplitConstants.virtualProductIDBase + UInt32(slot)
        desc.serialNum = VSplitConstants.virtualSerialBase + UInt32(slot)
        // Standard Display P3 or sRGB D65 primaries so macOS color-matches virtual displays accurately.
        if wideGamut {
            desc.redPrimary = CGPoint(x: 0.680, y: 0.320)
            desc.greenPrimary = CGPoint(x: 0.265, y: 0.690)
            desc.bluePrimary = CGPoint(x: 0.150, y: 0.060)
        } else {
            desc.redPrimary = CGPoint(x: 0.640, y: 0.330)
            desc.greenPrimary = CGPoint(x: 0.300, y: 0.600)
            desc.bluePrimary = CGPoint(x: 0.150, y: 0.060)
        }
        desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        desc.terminationHandler = { _, vd in
            let id = vd?.displayID ?? 0
            Log.warn("virtual display '\(spec.name)' (id=\(id)) terminated by WindowServer")
            onTerminated?(id)
        }

        guard let vd = CGVirtualDisplay(descriptor: desc) else {
            Log.error("CGVirtualDisplay init failed for '\(spec.name)' (\(spec.pixelWidth)x\(spec.pixelHeight))")
            return nil
        }
        self.display = vd

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = spec.scale > 1 ? 1 : 0

        let hz = spec.refreshRate > 1 ? spec.refreshRate : 60.0
        var candidateRates: [Double] = [hz]
        // Offer 120 Hz intermediate rate if physical monitor is > 120 Hz (e.g. 144/240 Hz OLEDs)
        // in case CGVirtualDisplay caps virtual refresh rates at 120 Hz, so we never drop straight to 60 Hz.
        if hz > 121.0 {
            candidateRates.append(120.0)
        }
        if abs(hz - 60.0) >= 1.0 {
            candidateRates.append(60.0)
        }
        settings.modes = candidateRates.map { rate in
            CGVirtualDisplayMode(
                width: UInt32(spec.pointWidth),
                height: UInt32(spec.pointHeight),
                refreshRate: rate
            )
        }

        guard vd.apply(settings) else {
            Log.error("CGVirtualDisplay applySettings failed for '\(spec.name)' (id=\(vd.displayID))")
            return nil
        }

        Log.info("virtual display created: '\(spec.name)' id=\(vd.displayID) \(spec.pointWidth)x\(spec.pointHeight)pt @\(spec.scale)x (\(spec.pixelWidth)x\(spec.pixelHeight)px) \(Int(hz.rounded()))Hz")
    }

    /// Explicitly selects the requested refresh rate and pixel resolution mode.
    /// macOS often defaults new virtual displays to 60 Hz even when a higher rate is offered.
    public func selectBestMode() {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode]) ?? []
        let targetHz = spec.refreshRate > 1 ? spec.refreshRate : 60.0

        let matching = modes.filter { mode in
            mode.width == spec.pointWidth
                && mode.height == spec.pointHeight
                && mode.pixelWidth == spec.pixelWidth
        }

        // Pick exact target refresh rate if available, otherwise the highest refresh rate <= targetHz (e.g. 120Hz on 144Hz panel).
        let chosen = matching.first(where: { abs($0.refreshRate - targetHz) < 1.5 })
            ?? matching.filter({ $0.refreshRate <= targetHz + 1.5 }).max(by: { $0.refreshRate < $1.refreshRate })
            ?? matching.max(by: { $0.refreshRate < $1.refreshRate })

        guard let mode = chosen else {
            let summary = modes.map { "\($0.width)x\($0.height)/\($0.pixelWidth)px@\(Int($0.refreshRate.rounded()))" }
                .joined(separator: ", ")
            Log.warn("virtual display id=\(displayID): no exact mode for \(spec.pointWidth)x\(spec.pointHeight)@\(Int(targetHz))Hz (\(spec.pixelWidth)px); available: [\(summary)]")
            return
        }

        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        let modeErr = CGConfigureDisplayWithDisplayMode(cfg, displayID, mode, nil)
        guard modeErr == .success else {
            CGCancelDisplayConfiguration(cfg)
            Log.warn("virtual display id=\(displayID): CGConfigureDisplayWithDisplayMode failed (err \(modeErr.rawValue))")
            return
        }
        let st = CGCompleteDisplayConfiguration(cfg, .forSession)
        Log.info("virtual display id=\(displayID): mode \(mode.width)x\(mode.height) \(mode.pixelWidth)px \(Int(mode.refreshRate.rounded()))Hz -> \(st == .success ? "ok" : "err \(st.rawValue)")")
    }
}

private final class WeakVirtualDisplayBox {
    weak var display: VirtualDisplay?
    init(_ display: VirtualDisplay) { self.display = display }
}

/// Manages a set of live virtual displays for the active split session.
public final class VirtualDisplaySet: VirtualDisplayManaging {
    public private(set) var displays: [VirtualDisplay] = []
    public var handles: [any VirtualDisplayHandle] { displays }
    /// Tracks every VirtualDisplay still alive in memory (including ones retiring during rapid switches)
    /// so we never reuse an EDID slot while a previous VirtualDisplay using that slot is still live.
    private var liveSlotRefs: [Int: WeakVirtualDisplayBox] = [:]

    public init() {}

    @discardableResult
    public func createHandles(
        specs: [SplitPaneSpec],
        wideGamut: Bool = false,
        onTerminated: ((CGDirectDisplayID) -> Void)? = nil
    ) -> [any VirtualDisplayHandle]? {
        create(specs: specs, wideGamut: wideGamut, onTerminated: onTerminated)
    }

    /// Creates virtual displays matching `specs`.
    /// Creates new ones before releasing old ones if replacing, picking the lowest free slots in `0..<8`
    /// (spilling above 8 only if all 8 slots are genuinely still retained during rapid switches) so we
    /// reuse stable EDID serials and never pollute `com.apple.spaces.plist` with dozens of ghost displays.
    @discardableResult
    public func create(
        specs: [SplitPaneSpec],
        wideGamut: Bool = false,
        onTerminated: ((CGDirectDisplayID) -> Void)? = nil
    ) -> [VirtualDisplay]? {
        let old = displays
        // Prune deallocated retiring displays before picking free slots.
        liveSlotRefs = liveSlotRefs.filter { $0.value.display != nil }
        var occupiedSlots = Set(liveSlotRefs.keys).union(old.map(\.slot))

        var created: [VirtualDisplay] = []
        for spec in specs {
            let slot = (0..<32).first(where: { !occupiedSlots.contains($0) }) ?? occupiedSlots.count
            occupiedSlots.insert(slot)
            guard let vd = VirtualDisplay(spec: spec, slot: slot, wideGamut: wideGamut, onTerminated: onTerminated) else {
                // Creation failed: drop any partially created displays and keep old intact.
                created.removeAll()
                return nil
            }
            created.append(vd)
        }
        for vd in created {
            liveSlotRefs[vd.slot] = WeakVirtualDisplayBox(vd)
        }
        displays = created
        _ = old // explicitly released after new ones exist
        return created
    }

    public func destroyAll() {
        guard !displays.isEmpty else { return }
        let ids = displays.map(\.displayID)
        displays.removeAll()
        Log.info("virtual displays destroyed: \(ids)")
    }

    /// Waits on the main queue until every virtual display is active, unmirrored, and sized, or until `timeout`.
    /// Captures only display IDs and target dimensions (never retaining `VirtualDisplay` instances) so superseded
    /// displays deallocate immediately during rapid layout switches.
    public func waitUntilReady(minDelay: Double = 0.25, timeout: Double = 4.0, completion: @escaping () -> Void) {
        let start = Date()
        let expected: [(id: CGDirectDisplayID, ptW: Int, ptH: Int, pxW: Int, pxH: Int)] = displays.map {
            ($0.displayID, $0.spec.pointWidth, $0.spec.pointHeight, $0.spec.pixelWidth, $0.spec.pixelHeight)
        }
        guard !expected.isEmpty else {
            DispatchQueue.main.async(execute: completion)
            return
        }

        let snapshotIDs = expected.map(\.id)

        func isReady() -> Bool {
            expected.allSatisfy { item in
                guard CGDisplayIsActive(item.id) != 0,
                      CGDisplayMirrorsDisplay(item.id) == kCGNullDirectDisplay else {
                    return false
                }
                let b = CGDisplayBounds(item.id)
                let bw = Int(b.width.rounded())
                let bh = Int(b.height.rounded())
                // macOS initially attaches HiDPI virtual displays at 1x pixel dimensions until selectBestMode() runs.
                return (bw == item.ptW && bh == item.ptH) || (bw == item.pxW && bh == item.pxH)
            }
        }

        func poll() {
            // Stop polling immediately if this set was superseded by a newer layout switch or teardown.
            guard self.displays.map(\.displayID) == snapshotIDs else { return }
            let elapsed = Date().timeIntervalSince(start)
            if isReady() || elapsed >= timeout {
                if elapsed >= timeout {
                    let desc = expected.map { item in
                        let b = CGDisplayBounds(item.id)
                        return "\(item.id)(\(Int(b.width))x\(Int(b.height)) active=\(CGDisplayIsActive(item.id)))"
                    }.joined(separator: ", ")
                    Log.warn("virtual displays not fully settled after \(String(format: "%.2f", elapsed))s: \(desc)")
                } else {
                    Log.info("virtual displays settled in \(String(format: "%.2f", elapsed))s")
                }
                completion()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + minDelay, execute: poll)
    }
}

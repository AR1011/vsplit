import Darwin
import Foundation
import IOKit
import os.lock

/// Snapshot of lightweight, non-privileged system & process performance telemetry
/// sampled via IOKit (`IOAccelerator`), `mach` (`task_info`), `getrusage`, `sysctl`, and `ProcessInfo`.
/// Zero subprocesses, zero root privileges, <0.2 ms per sample.
public struct SystemMetricsSnapshot: Equatable, Sendable {
    public let gpuDevicePct: Int?
    public let gpuRendererPct: Int?
    public let gpuTilerPct: Int?
    public let vsplitCPUPct: Double
    public let vsplitFootprintMB: Double
    public let swapUsedMB: Int?
    public let thermalState: String
    public let lowPowerMode: Bool

    public var compactLogSummary: String {
        var parts: [String] = []
        if let dev = gpuDevicePct {
            if let r = gpuRendererPct, let t = gpuTilerPct {
                parts.append("gpu=\(dev)%(r=\(r)%,t=\(t)%)")
            } else {
                parts.append("gpu=\(dev)%")
            }
        }
        parts.append(String(format: "vsCPU=%.1f%%", vsplitCPUPct))
        parts.append(String(format: "ram=%.0fMB", vsplitFootprintMB))
        if let swap = swapUsedMB {
            parts.append("swap=\(swap)MB")
        }
        parts.append("thermal=\(thermalState)")
        if lowPowerMode {
            parts.append("lowPower=true")
        }
        return parts.joined(separator: " ")
    }
}

/// Stateful sampler that computes accurate per-interval VSplit CPU % alongside live Apple Silicon GPU %,
/// physical memory footprint, swap usage, thermal state, and Low Power Mode.
public final class SystemMetricsSampler: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var lastWallSec: Double = 0
    private var lastCPUSec: Double = 0

    public init() {}

    /// Returns a privacy-safe hardware summary string (CPU brand, core count, RAM GB, architecture).
    public static func hardwareSummary() -> String {
        let pi = ProcessInfo.processInfo
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        let brand = sysctlString("machdep.cpu.brand_string") ?? arch
        let ramGB = Int((Double(pi.physicalMemory) / 1_073_741_824.0).rounded())
        return "\(brand) (\(arch), \(pi.activeProcessorCount) cores, \(ramGB) GB RAM)"
    }

    public func sample() -> SystemMetricsSnapshot {
        let nowWall = Double(nowNs()) / 1_000_000_000.0
        let nowCPU = Self.currentProcessCPUSec()
        let cpuPct: Double = lock.withLock {
            let pct: Double
            if lastWallSec > 0 && nowWall > lastWallSec {
                let dt = nowWall - lastWallSec
                let dCPU = max(0, nowCPU - lastCPUSec)
                pct = min(1000.0, (dCPU / dt) * 100.0)
            } else {
                pct = 0
            }
            lastWallSec = nowWall
            lastCPUSec = nowCPU
            return pct
        }

        let gpu = Self.readGPUUtilization()
        let footprintMB = Self.currentFootprintMB()
        let swapMB = Self.readSwapUsedMB()
        let pi = ProcessInfo.processInfo
        let thermal: String
        switch pi.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }

        return SystemMetricsSnapshot(
            gpuDevicePct: gpu.device,
            gpuRendererPct: gpu.renderer,
            gpuTilerPct: gpu.tiler,
            vsplitCPUPct: cpuPct,
            vsplitFootprintMB: footprintMB,
            swapUsedMB: swapMB,
            thermalState: thermal,
            lowPowerMode: pi.isLowPowerModeEnabled
        )
    }

    private static func sysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        let trimmed = buf.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func currentProcessCPUSec() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
        let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
        return user + sys
    }

    private static func currentFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private static func readSwapUsedMB() -> Int? {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 else { return nil }
        return Int(swap.xsu_used / (1024 * 1024))
    }

    private static func readGPUUtilization() -> (device: Int?, renderer: Int?, tiler: Int?) {
        guard let matching = IOServiceMatching("IOAccelerator") else { return (nil, nil, nil) }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return (nil, nil, nil)
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = propsRef?.takeRetainedValue() as? [String: Any],
                  let perf = dict["PerformanceStatistics"] as? [String: Any] else {
                continue
            }
            let dev = (perf["Device Utilization %"] as? NSNumber)?.intValue
            let ren = (perf["Renderer Utilization %"] as? NSNumber)?.intValue
            let til = (perf["Tiler Utilization %"] as? NSNumber)?.intValue
            if dev != nil || ren != nil || til != nil {
                return (dev, ren, til)
            }
        }
        return (nil, nil, nil)
    }
}

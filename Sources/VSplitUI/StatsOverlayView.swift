import AppKit
import SwiftUI
import VSplitCore

/// Click-through NSHostingView for the optional performance overlay on the physical canvas.
public final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Compact floating HUD showing scanout backend, real-time FPS, per-pane refresh targets, capture-to-glass latency, and canvas geometry.
public struct StatsOverlayView: View {
    @ObservedObject var manager: SplitManager

    public init(manager: SplitManager) {
        self.manager = manager
    }

    public var body: some View {
        VStack {
            HStack {
                Spacer()
                if case .active(let info) = manager.state {
                    HStack(spacing: 10) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 7, height: 7)
                            Text("VSplit \(info.layout.shortTitle)")
                                .font(.system(size: 11, weight: .semibold))
                        }

                        Text(manager.activeCompositorBackend.rawValue)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(manager.activeCompositorBackend == .direct ? Color.mint : Color.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(Color.white.opacity(0.10))
                            )

                        Divider().frame(height: 12).overlay(Color.white.opacity(0.2))

                        Text(String(format: "%.0f fps", manager.stats.compositeFPS))
                            .monospacedDigit()

                        if manager.stats.medianLatencyMs > 0 {
                            Text(String(format: "%.1f ms (p95 %.1f)", manager.stats.medianLatencyMs, manager.stats.p95LatencyMs))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.85))
                        }

                        let paneSummary = formattedPaneRates(info: info)
                        if !paneSummary.isEmpty {
                            Text(paneSummary)
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.75))
                        }

                        let resW = manager.stats.resolutionPx.width > 0 ? Int(manager.stats.resolutionPx.width) : info.physical.pixelWidth
                        let resH = manager.stats.resolutionPx.height > 0 ? Int(manager.stats.resolutionPx.height) : info.physical.pixelHeight
                        Text("\(resW)×\(resH)")
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(Color.black.opacity(0.72))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                    )
                    .padding(.top, 14)
                    .padding(.trailing, 18)
                }
            }
            Spacer()
        }
        .allowsHitTesting(false)
    }

    private func formattedPaneRates(info: ActiveSplitInfo) -> String {
        let targets = manager.paneTargetRefreshRates
        let measured = manager.stats.paneFPS
        let count = max(info.panes.count, measured.count)
        guard count > 0 else { return "" }
        return (0..<count).map { idx in
            let targetHz = Int((idx < targets.count ? targets[idx] : (idx < info.panes.count ? info.panes[idx].refreshRate : manager.stats.refreshRate)).rounded())
            if idx < measured.count {
                return "D\(idx + 1) \(Int(measured[idx].rounded()))/\(targetHz)Hz"
            }
            return "D\(idx + 1) \(targetHz)Hz"
        }.joined(separator: " · ")
    }
}

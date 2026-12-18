// The README's "How it works" pipeline diagram (docs/images/how-it-works-{dark,light}.png).
// Rendered in both dark and light appearances using native SwiftUI styling matching the rest of the docs.
import AppKit
import SwiftUI

private enum D {
    static let stepW: CGFloat = 316
    static let stepH: CGFloat = 60
    static let gap: CGFloat = 24
    static let headerH: CGFloat = 62
    static let linkW: CGFloat = 246
    static let pad: CGFloat = 18
}

private struct StepCard: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.accentColor.opacity(0.14)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(width: D.stepW, height: D.stepH)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
    }
}

private struct VArrow: View {
    let up: Bool
    var body: some View {
        Image(systemName: up ? "arrow.up" : "arrow.down")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.tertiary)
            .frame(height: D.gap)
    }
}

private struct PipelineColumn: View {
    let symbol: String
    let title: String
    let subtitle: String
    let steps: [(String, String, String)]
    let up: Bool
    let footer: String

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 23, weight: .regular))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 17, weight: .bold))
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(width: D.stepW, height: D.headerH, alignment: .topLeading)

            ForEach(steps.indices, id: \.self) { i in
                if i > 0 { VArrow(up: up) }
                StepCard(symbol: steps[i].0, title: steps[i].1, detail: steps[i].2)
            }

            Text(footer)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: D.stepW, alignment: .leading)
                .padding(.top, 14)
        }
        .padding(D.pad)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
    }
}

private struct HArrow: View {
    let right: Bool
    let label: String
    let strong: Bool

    var body: some View {
        VStack(spacing: 4) {
            Text(label)
                .font(.system(size: 12, weight: strong ? .semibold : .regular))
                .foregroundStyle(strong ? Color.primary : Color.secondary)
            HStack(spacing: 0) {
                if !right { Image(systemName: "arrowtriangle.left.fill").font(.system(size: 10)) }
                Rectangle().frame(height: strong ? 2.5 : 1.5)
                if right { Image(systemName: "arrowtriangle.right.fill").font(.system(size: 10)) }
            }
            .foregroundStyle(strong ? Color.accentColor : Color.secondary)
        }
        .frame(width: D.linkW - 24)
    }
}

private struct HowItWorksDiagram: View {
    let scheme: Scheme

    var body: some View {
        let lastStepMid = D.pad + D.headerH + 3 * (D.stepH + D.gap) + D.stepH / 2
        HStack(alignment: .top, spacing: 0) {
            PipelineColumn(
                symbol: "rectangle.split.2x1",
                title: "Virtual Displays",
                subtitle: "2, 3, or 4 independent macOS monitors.",
                steps: [
                    ("plus.rectangle.on.rectangle", "Create displays", "CGVirtualDisplay, exact HiDPI & Hz"),
                    ("arrow.left.and.right.square", "Arrange 1D / 2D grid", "Replaces ultrawide in display space"),
                    ("cursorarrow.motionlines", "Native input & Spaces", "100% WindowServer, live Metal cursor"),
                    ("record.circle", "Zero-copy capture", "ScreenCaptureKit, native panel cap"),
                ],
                up: false,
                footer: "Auto-pauses on Lock Screen, Screen Saver & unplug."
            )

            VStack(spacing: 14) {
                HArrow(right: true, label: "IOSurface frames", strong: true)
                HArrow(right: false, label: "Cursor Guard & hot-plug", strong: false)
                Text("Apple Silicon unified memory\nNo video encode · 4:4:4 crisp text")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(width: D.linkW)
            .padding(.top, lastStepMid - 34)

            PipelineColumn(
                symbol: "display",
                title: "Physical Ultrawide",
                subtitle: "One Thunderbolt or HDMI cable.",
                steps: [
                    ("macwindow", "Full-bleed canvas", "Direct CAMetalLayer backing view"),
                    ("bolt.fill", "Present to glass", "Minimum-interval pacer, ~4 ms"),
                    ("rectangle.grid.2x2", "Single GPU pass", "1:1 viewports + live cursor + seams"),
                    ("cpu", "Direct IOSurface cache", "Zero per-frame CoreVideo allocations"),
                ],
                up: true,
                footer: "0% GPU when idle; Direct-to-Display scanout."
            )
        }
        .padding(28)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(scheme.windowBackground))
        .padding(2)
    }
}

@MainActor
func writeDiagram(_ scheme: Scheme) {
    write(HowItWorksDiagram(scheme: scheme), "how-it-works", scheme: scheme)
}

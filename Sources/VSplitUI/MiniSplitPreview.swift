import SwiftUI
import VSplitCore

/// Miniature ultrawide monitor graphic visualizing how a SplitLayout divides the screen into virtual displays.
public struct MiniSplitPreview: View {
    public let layout: SplitLayout
    public let selected: Bool

    public init(layout: SplitLayout, selected: Bool) {
        self.layout = layout
        self.selected = selected
    }

    public var body: some View {
        Canvas { ctx, size in
            let ratios = layout.normalizedRatios
            let outer = CGRect(x: 1, y: 1, width: size.width - 2, height: size.height - 2)
            let bezelPath = Path(roundedRect: outer, cornerRadius: 3.5, style: .continuous)
            ctx.stroke(
                bezelPath,
                with: .color(selected ? .accentColor.opacity(0.85) : .secondary.opacity(0.45)),
                lineWidth: 1
            )

            let inner = outer.insetBy(dx: 2.5, dy: 2.5)
            let gap: CGFloat = ratios.count > 1 ? 2.5 : 0
            let usableW = max(1, inner.width - gap * CGFloat(ratios.count - 1))

            var x = inner.minX
            for (idx, r) in ratios.enumerated() {
                let w = usableW * CGFloat(r)
                let rect = CGRect(x: x, y: inner.minY, width: w, height: inner.height)
                let p = Path(roundedRect: rect, cornerRadius: 2.0, style: .continuous)
                if selected {
                    let opacity: Double = idx == 0 ? 0.92 : (idx == 1 ? 0.68 : 0.80)
                    ctx.fill(p, with: .color(Color.accentColor.opacity(opacity)))
                } else {
                    let opacity: Double = idx == 0 ? 0.22 : (idx == 1 ? 0.14 : 0.18)
                    ctx.fill(p, with: .color(Color.primary.opacity(opacity)))
                    ctx.stroke(p, with: .color(Color.secondary.opacity(0.35)), lineWidth: 0.75)
                }
                x += w + gap
            }
        }
    }
}

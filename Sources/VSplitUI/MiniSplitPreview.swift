import SwiftUI
import VSplitCore

/// Miniature ultrawide monitor graphic visualizing how a 1D or 2D SplitLayout divides the screen into virtual displays.
public struct MiniSplitPreview: View {
    public let layout: SplitLayout
    public let selected: Bool

    public init(layout: SplitLayout, selected: Bool) {
        self.layout = layout
        self.selected = selected
    }

    public var body: some View {
        Canvas { ctx, size in
            let rects = layout.normalizedRects
            let outer = CGRect(x: 1, y: 1, width: size.width - 2, height: size.height - 2)
            let bezelPath = Path(roundedRect: outer, cornerRadius: 3.5, style: .continuous)
            ctx.stroke(
                bezelPath,
                with: .color(selected ? .accentColor.opacity(0.85) : .secondary.opacity(0.45)),
                lineWidth: 1
            )

            let inner = outer.insetBy(dx: 2.5, dy: 2.5)
            let halfGap: CGFloat = rects.count > 1 ? 1.15 : 0

            for (idx, nr) in rects.enumerated() {
                var x0 = inner.minX + nr.minX * inner.width
                var x1 = inner.minX + nr.maxX * inner.width
                var y0 = inner.minY + nr.minY * inner.height
                var y1 = inner.minY + nr.maxY * inner.height

                if nr.minX > 0.001 { x0 += halfGap }
                if nr.maxX < 0.999 { x1 -= halfGap }
                if nr.minY > 0.001 { y0 += halfGap }
                if nr.maxY < 0.999 { y1 -= halfGap }

                let rect = CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
                let p = Path(roundedRect: rect, cornerRadius: 1.8, style: .continuous)
                if selected {
                    let opacities: [Double] = [0.94, 0.72, 0.82, 0.62]
                    ctx.fill(p, with: .color(Color.accentColor.opacity(opacities[idx % opacities.count])))
                } else {
                    let opacities: [Double] = [0.23, 0.15, 0.19, 0.13]
                    ctx.fill(p, with: .color(Color.primary.opacity(opacities[idx % opacities.count])))
                    ctx.stroke(p, with: .color(Color.secondary.opacity(0.35)), lineWidth: 0.75)
                }
            }
        }
    }
}

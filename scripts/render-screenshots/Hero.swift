// The README hero (docs/images/hero-{dark,light}.png): a stylised macOS desktop with a top menu bar,
// VSplit's real MenuBarPanelView dropping from the status item, an illustrated 57"/59" ultrawide split
// into two independent 4K macOS desktops over a single cable, and the live Stats HUD pill.
import AppKit
import SwiftUI
import VSplitCore
import VSplitUI

enum HeroLayout {
    static let canvas = CGSize(width: 1200, height: 675)
    static let menuBarHeight: CGFloat = 26
    static let margin: CGFloat = 64
    static let statusItemX: CGFloat = 952
    static let systemItems: [(symbol: String, x: CGFloat)] = [
        ("wifi", 994), ("battery.75percent", 1030), ("magnifyingglass", 1067), ("switch.2", 1100)
    ]
    static let clockRight: CGFloat = 1184
}

extension Scheme {
    var wallpaper: LinearGradient {
        let stops: [Color] = self == .dark
            ? [
                Color(red: 0.06, green: 0.09, blue: 0.18),
                Color(red: 0.12, green: 0.15, blue: 0.30),
                Color(red: 0.24, green: 0.16, blue: 0.34),
            ]
            : [
                Color(red: 0.78, green: 0.87, blue: 0.99),
                Color(red: 0.86, green: 0.88, blue: 0.98),
                Color(red: 0.96, green: 0.89, blue: 0.92),
            ]
        return LinearGradient(colors: stops, startPoint: .top, endPoint: .bottom)
    }
    var heroInk: Color { self == .dark ? .white : Color(red: 0.09, green: 0.10, blue: 0.18) }
    var heroInkSecondary: Color {
        self == .dark ? Color.white.opacity(0.74) : Color(red: 0.18, green: 0.20, blue: 0.30).opacity(0.85)
    }
    var menuBarFill: Color { self == .dark ? Color.black.opacity(0.28) : Color.white.opacity(0.45) }
    var shadowStrength: Double { self == .dark ? 0.55 : 0.22 }
}

struct Piece {
    let image: NSImage
    let size: CGSize

    @MainActor
    init<V: View>(_ v: V, _ scheme: Scheme, scale: CGFloat = 1) {
        let rep = snapshot(v, scheme: scheme, scale: 2 * scale)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        image = img
        size = CGSize(width: rep.size.width * scale, height: rep.size.height * scale)
    }
}

/// Stylised ultrawide hardware mockup showing ONE physical cable driving TWO independent 4K virtual macOS displays.
private struct UltrawideShowcaseCard: View {
    let scheme: Scheme

    var body: some View {
        VStack(spacing: 14) {
            // Monitor bezel containing two clearly independent macOS Spaces
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: scheme == .dark
                                ? [Color(white: 0.24), Color(white: 0.15)]
                                : [Color(white: 0.86), Color(white: 0.76)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.20 : 0.18), lineWidth: 1)
                    )

                // Dark inner screen cavity
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(red: 0.05, green: 0.06, blue: 0.09))
                    .padding(7)

                // Two independent virtual displays side by side
                HStack(spacing: 5) {
                    virtualDesktop(
                        label: "VSplit Left",
                        res: "3840 × 2160 · Space 1",
                        gradient: [Color(red: 0.12, green: 0.31, blue: 0.68), Color(red: 0.09, green: 0.18, blue: 0.42)],
                        kind: .code
                    )
                    virtualDesktop(
                        label: "VSplit Right",
                        res: "3840 × 2160 · Full Screen",
                        gradient: [Color(red: 0.25, green: 0.21, blue: 0.62), Color(red: 0.14, green: 0.12, blue: 0.34)],
                        kind: .browser
                    )
                }
                .padding(11)
            }
            .frame(width: 636, height: 224)

            // Stand + single Thunderbolt cable pill
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("Single Thunderbolt / HDMI cable")
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.08)))

                Text("·")
                    .foregroundStyle(.secondary)

                Text("Independent Menu Bars, Spaces, Full-Screen & Screen Share")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(scheme.windowBackground.opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )
        )
    }

    private enum MockKind { case code, browser }

    private func virtualDesktop(label: String, res: String, gradient: [Color], kind: MockKind) -> some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing))

            VStack(spacing: 0) {
                // Independent per-display macOS Menu Bar
                HStack(spacing: 6) {
                    Image(systemName: "applelogo").font(.system(size: 8))
                    Text(label).font(.system(size: 8.5, weight: .semibold))
                    Spacer()
                    Text(res).font(.system(size: 8)).opacity(0.8).monospacedDigit()
                }
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 8)
                .frame(height: 17)
                .background(Color.black.opacity(0.32))

                // Stylised app window inside each independent virtual display
                if kind == .code {
                    mockCodeWindow
                        .padding(10)
                } else {
                    mockBrowserWindow
                        .padding(10)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }

    private var mockCodeWindow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 6, height: 6)
                Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 6, height: 6)
                Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25)).frame(width: 6, height: 6)
                Spacer()
                Text("MetalCompositor.swift")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)

            VStack(alignment: .leading, spacing: 5) {
                codeLine(w1: 42, c1: .purple, w2: 96, c2: .cyan)
                codeLine(w1: 24, c1: .clear, w2: 120, c2: .white.opacity(0.75))
                codeLine(w1: 24, c1: .clear, w2: 88, c2: .green.opacity(0.8))
                codeLine(w1: 44, c1: .orange.opacity(0.85), w2: 108, c2: .white.opacity(0.65))
                codeLine(w1: 24, c1: .clear, w2: 132, c2: .blue.opacity(0.85))
                codeLine(w1: 44, c1: .purple.opacity(0.8), w2: 74, c2: .white.opacity(0.6))
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            Spacer(minLength: 0)
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(red: 0.10, green: 0.11, blue: 0.15).opacity(0.92))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
        )
    }

    private var mockBrowserWindow: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 6, height: 6)
                Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 6, height: 6)
                Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25)).frame(width: 6, height: 6)
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white.opacity(0.12))
                    .frame(height: 11)
                    .overlay(Text("Documentation").font(.system(size: 7.5)).foregroundStyle(.white.opacity(0.7)))
                    .padding(.leading, 4)
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)

            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.accentColor.opacity(0.32))
                    .frame(width: 72)
                    .overlay(
                        VStack(alignment: .leading, spacing: 5) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.55)).frame(width: 44, height: 4)
                            RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.30)).frame(width: 52, height: 4)
                            RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.30)).frame(width: 38, height: 4)
                            Spacer()
                        }
                        .padding(7)
                    )
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.65)).frame(width: 110, height: 7)
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.28)).frame(height: 5)
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.28)).frame(width: 130, height: 5)
                    RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.10)).frame(height: 44)
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(red: 0.12, green: 0.13, blue: 0.18).opacity(0.92))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
        )
    }

    private func codeLine(w1: CGFloat, c1: Color, w2: CGFloat, c2: Color) -> some View {
        HStack(spacing: 5) {
            if w1 > 0 {
                RoundedRectangle(cornerRadius: 2).fill(c1).frame(width: w1, height: 5)
            }
            RoundedRectangle(cornerRadius: 2).fill(c2).frame(width: w2, height: 5)
            Spacer(minLength: 0)
        }
    }
}

/// Compact floating HUD pill (drawn dark, just as over the live Metal canvas).
private struct HeroHudPill: View {
    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Circle().fill(Color.green).frame(width: 7, height: 7)
                Text("VSplit 50 / 50").font(.system(size: 11, weight: .semibold))
            }
            Divider().frame(height: 12).overlay(Color.white.opacity(0.22))
            Text("120 fps").monospacedDigit()
            Text("3.8 ms (p95 5.1)").monospacedDigit().foregroundStyle(.white.opacity(0.85))
            Text("D1 120 · D2 120").monospacedDigit().foregroundStyle(.white.opacity(0.70))
            Text("7680×2160").monospacedDigit().foregroundStyle(.white.opacity(0.65))
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
        .background(
            Capsule()
                .fill(Color(red: 0.08, green: 0.09, blue: 0.11).opacity(0.92))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
        )
    }
}

private struct HeroView: View {
    let scheme: Scheme
    let panel: Piece
    let showcase: Piece
    let hud: Piece

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(scheme.wallpaper)
            menuBar
            title.offset(x: HeroLayout.margin, y: 86)
            placed(showcase, x: HeroLayout.margin, y: 274)
            placed(hud, x: HeroLayout.margin + showcase.size.width - hud.size.width - 14, y: 274 + showcase.size.height - 14)
            placed(panel, x: HeroLayout.statusItemX - panel.size.width / 2, y: HeroLayout.menuBarHeight + 8)
        }
        .frame(width: HeroLayout.canvas.width, height: HeroLayout.canvas.height, alignment: .topLeading)
        .clipped()
    }

    var title: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "rectangle.split.2x1.fill")
                    .font(.system(size: 30, weight: .semibold))
                Text("VSplit")
                    .font(.system(size: 40, weight: .bold))
            }
            .foregroundStyle(scheme.heroInk)

            Text("Two displays, one cable.")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(scheme.heroInk)

            Text("Split an ultrawide monitor into independent macOS desktops with zero-copy Metal.")
                .font(.system(size: 16.5))
                .foregroundStyle(scheme.heroInkSecondary)
                .frame(maxWidth: 650, alignment: .leading)
        }
    }

    var menuBar: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(scheme.menuBarFill)
                .frame(width: HeroLayout.canvas.width, height: HeroLayout.menuBarHeight)
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(scheme.heroInk.opacity(scheme == .dark ? 0.22 : 0.12))
                .frame(width: 34, height: 20)
                .overlay(Image(systemName: "rectangle.split.2x1.fill").font(.system(size: 12, weight: .medium)))
                .position(x: HeroLayout.statusItemX, y: HeroLayout.menuBarHeight / 2)
            ForEach(HeroLayout.systemItems, id: \.symbol) { item in
                Image(systemName: item.symbol).position(x: item.x, y: HeroLayout.menuBarHeight / 2)
            }
            Text("Sun 9:41").monospacedDigit()
                .frame(width: 80, height: HeroLayout.menuBarHeight, alignment: .trailing)
                .position(x: HeroLayout.clockRight - 40, y: HeroLayout.menuBarHeight / 2)
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(scheme.heroInk.opacity(0.9))
    }

    func placed(_ p: Piece, x: CGFloat, y: CGFloat) -> some View {
        Image(nsImage: p.image)
            .resizable()
            .interpolation(.high)
            .frame(width: p.size.width, height: p.size.height)
            .shadow(color: .black.opacity(scheme.shadowStrength * 0.5), radius: 3, y: 1)
            .shadow(color: .black.opacity(scheme.shadowStrength), radius: 28, y: 16)
            .offset(x: x, y: y)
    }
}

@MainActor
func writeHero(_ scheme: Scheme, manager: SplitManager) {
    let panelView = MenuBarPanelView(manager: manager, actions: MenuBarActions(openSettings: {}, quit: {}))
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(scheme.menuBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
    let panel = Piece(panelView, scheme)
    let showcase = Piece(UltrawideShowcaseCard(scheme: scheme), scheme)
    let hud = Piece(HeroHudPill(), .dark)
    write(
        HeroView(scheme: scheme, panel: panel, showcase: showcase, hud: hud),
        "hero",
        scheme: scheme,
        size: HeroLayout.canvas
    )
}

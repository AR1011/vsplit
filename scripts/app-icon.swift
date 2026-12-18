// Draws VSplit's app icon: an ultrawide display split cleanly into two luminous panels on a graphite macOS tile.
//   swift scripts/app-icon.swift <dir.iconset>     then: iconutil -c icns <dir.iconset> -o AppIcon.icns
// scripts/bundle.sh runs both and caches the .icns in build/ until this script changes.
import AppKit

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: app-icon.swift <out.iconset>\n".data(using: .utf8)!)
    exit(2)
}
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

/// The macOS icon superellipse shape (continuous corners).
func squircle(_ r: NSRect, n: CGFloat = 5) -> NSBezierPath {
    let path = NSBezierPath()
    let a = r.width / 2, b = r.height / 2
    for i in 0...720 {
        let t = CGFloat(i) / 720 * 2 * .pi
        let ct = cos(t), st = sin(t)
        let pt = NSPoint(
            x: r.midX + a * (ct < 0 ? -1 : 1) * pow(abs(ct), 2 / n),
            y: r.midY + b * (st < 0 ? -1 : 1) * pow(abs(st), 2 / n)
        )
        i == 0 ? path.move(to: pt) : path.line(to: pt)
    }
    path.close()
    return path
}

func withShadow(alpha: CGFloat, blur: CGFloat, dy: CGFloat, _ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let s = NSShadow()
    s.shadowColor = NSColor.black.withAlphaComponent(alpha)
    s.shadowBlurRadius = blur
    s.shadowOffset = NSSize(width: 0, height: dy)
    s.set()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

func draw() {
    // 824-point macOS icon tile centered slightly above middle on the 1024 canvas.
    let tile = squircle(NSRect(x: 100, y: 110, width: 824, height: 824))
    withShadow(alpha: 0.30, blur: 28, dy: -12) {
        rgb(0.11, 0.12, 0.14).setFill()
        tile.fill()
    }
    NSGradient(colors: [rgb(0.30, 0.32, 0.36), rgb(0.11, 0.12, 0.14)])!.draw(in: tile, angle: -90)

    // Subtle top specular highlight on the tile.
    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.15), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: 100, y: 640, width: 824, height: 294), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Ultrawide monitor housing & anodized stand.
    let bezelRect = NSRect(x: 170, y: 392, width: 684, height: 326)
    let standNeck = NSRect(x: bezelRect.midX - 38, y: 300, width: 76, height: 100)
    let standBase = NSRect(x: bezelRect.midX - 134, y: 280, width: 268, height: 30)

    withShadow(alpha: 0.38, blur: 32, dy: -12) {
        rgb(0.76, 0.78, 0.82).setFill()
        NSBezierPath(rect: standNeck).fill()
        NSBezierPath(roundedRect: standBase, xRadius: 15, yRadius: 15).fill()
        rgb(0.89, 0.90, 0.93).setFill()
        NSBezierPath(roundedRect: bezelRect, xRadius: 34, yRadius: 34).fill()
    }

    // Subtle silver bevel on monitor housing.
    NSGradient(colors: [rgb(0.93, 0.94, 0.96), rgb(0.78, 0.80, 0.84)])!
        .draw(in: NSBezierPath(roundedRect: bezelRect, xRadius: 34, yRadius: 34), angle: -90)

    // Dark screen cavity.
    let cavity = bezelRect.insetBy(dx: 20, dy: 20)
    rgb(0.08, 0.09, 0.11).setFill()
    NSBezierPath(roundedRect: cavity, xRadius: 20, yRadius: 20).fill()

    // Two distinct virtual display panels side-by-side inside the ultrawide cavity.
    let insetCavity = cavity.insetBy(dx: 10, dy: 10)
    let gap: CGFloat = 14
    let paneW = (insetCavity.width - gap) / 2

    let leftPane = NSRect(x: insetCavity.minX, y: insetCavity.minY, width: paneW, height: insetCavity.height)
    let rightPane = NSRect(x: leftPane.maxX + gap, y: insetCavity.minY, width: paneW, height: insetCavity.height)

    let leftPath = NSBezierPath(roundedRect: leftPane, xRadius: 13, yRadius: 13)
    NSGradient(colors: [rgb(0.24, 0.62, 1.00), rgb(0.11, 0.34, 0.88)])!.draw(in: leftPath, angle: -75)

    let rightPath = NSBezierPath(roundedRect: rightPane, xRadius: 13, yRadius: 13)
    NSGradient(colors: [rgb(0.36, 0.50, 1.00), rgb(0.22, 0.24, 0.82)])!.draw(in: rightPath, angle: -105)

    // Tiny subtle menu bar strip inside each virtual display to evoke independent macOS desktops.
    for pane in [leftPane, rightPane] {
        let bar = NSRect(x: pane.minX + 12, y: pane.maxY - 24, width: pane.width - 24, height: 10)
        NSColor.white.withAlphaComponent(0.26).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 5, yRadius: 5).fill()
    }
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = points * scale
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = NSSize(width: 1024, height: 1024)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
    }
}

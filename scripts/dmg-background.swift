// Draws the background of the release disk image window: an arrow from VSplit.app to Applications.
// Usage: swift scripts/dmg-background.swift <out.png> <scale>
import AppKit

let args = CommandLine.arguments
guard args.count == 3, let scale = Double(args[2]), scale.isFinite, scale > 0, scale <= 4 else {
    FileHandle.standardError.write("usage: dmg-background.swift <out.png> <scale>\n".data(using: .utf8)!)
    exit(2)
}
let size = NSSize(width: 540, height: 380)
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size.width * scale),
    pixelsHigh: Int(size.height * scale),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!
rep.size = size
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

func flip(_ y: CGFloat) -> CGFloat { size.height - y }

NSGradient(starting: NSColor(calibratedWhite: 0.985, alpha: 1), ending: NSColor(calibratedWhite: 0.93, alpha: 1))!
    .draw(in: NSRect(origin: .zero, size: size), angle: -90)

let y = flip(170)
let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: 222, y: y))
arrow.line(to: NSPoint(x: 312, y: y))
arrow.lineWidth = 5
arrow.lineCapStyle = .round
let head = NSBezierPath()
head.move(to: NSPoint(x: 300, y: y + 13))
head.line(to: NSPoint(x: 318, y: y))
head.line(to: NSPoint(x: 300, y: y - 13))
head.lineWidth = 5
head.lineCapStyle = .round
head.lineJoinStyle = .round
NSColor(calibratedWhite: 0.55, alpha: 1).setStroke()
arrow.stroke()
head.stroke()

let text = "Drag VSplit to Applications to install it" as NSString
let para = NSMutableParagraphStyle()
para.alignment = .center
let attrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 15, weight: .medium),
    .foregroundColor: NSColor(calibratedWhite: 0.35, alpha: 1),
    .paragraphStyle: para,
]
text.draw(in: NSRect(x: 0, y: flip(318), width: size.width, height: 22), withAttributes: attrs)

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[1]))

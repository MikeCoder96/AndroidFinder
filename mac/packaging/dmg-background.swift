// Renders the disk image window's background at 1x and 2x:
//   xcrun swift dmg-background.swift <out-dir>   ->   <out-dir>/background.png, background@2x.png
// make-dmg.sh combines both into one HiDPI TIFF. The layout matches the icon positions in
// dmg-settings.py (window content 660 x 460 points, origin top left).
import AppKit

let size = NSSize(width: 660, height: 460)
let navy = NSColor(srgbRed: 0.13, green: 0.16, blue: 0.22, alpha: 1)
let gray = NSColor(srgbRed: 0.42, green: 0.45, blue: 0.50, alpha: 1)
let accent = NSColor(srgbRed: 0.20, green: 0.60, blue: 0.90, alpha: 1)
let footerTop: CGFloat = 318

func text(_ s: String, size: CGFloat, weight: NSFont.Weight, color: NSColor,
          in rect: NSRect, align: NSTextAlignment = .center, lineSpacing: CGFloat = 0) {
    let style = NSMutableParagraphStyle()
    style.alignment = align
    style.lineSpacing = lineSpacing
    NSAttributedString(string: s, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color,
        .paragraphStyle: style,
    ]).draw(in: rect)
}

let image = NSImage(size: size, flipped: true) { bounds in
    // Light, slightly cool backdrop.
    NSGradient(starting: .white, ending: NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1))!
        .draw(in: bounds, angle: 90)

    text("AndroidFinder", size: 26, weight: .semibold, color: navy, in: NSRect(x: 0, y: 30, width: 660, height: 34))
    text("Drag AndroidFinder onto Applications to install it", size: 13, weight: .regular, color: gray,
         in: NSRect(x: 0, y: 68, width: 660, height: 20))

    // Arrow from the app (x 170) to Applications (x 490), at icon height.
    let y: CGFloat = 196
    let shaft = NSBezierPath()
    shaft.move(to: NSPoint(x: 262, y: y))
    shaft.line(to: NSPoint(x: 396, y: y))
    shaft.lineWidth = 4
    shaft.lineCapStyle = .round
    let head = NSBezierPath()
    head.move(to: NSPoint(x: 382, y: y - 13))
    head.line(to: NSPoint(x: 398, y: y))
    head.line(to: NSPoint(x: 382, y: y + 13))
    head.lineWidth = 4
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    accent.setStroke()
    shaft.stroke()
    head.stroke()

    // Footer: the one thing a first launch needs.
    NSColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1).setFill()
    NSRect(x: 0, y: footerTop, width: 660, height: 460 - footerTop).fill()
    NSColor(srgbRed: 0.86, green: 0.88, blue: 0.91, alpha: 1).setFill()
    NSRect(x: 0, y: footerTop, width: 660, height: 1).fill()
    text("First launch", size: 12, weight: .semibold, color: navy,
         in: NSRect(x: 40, y: 346, width: 400, height: 18), align: .left)
    text("AndroidFinder is not notarized by Apple, so macOS blocks it once.\n"
         + "Open System Settings › Privacy & Security and click Open Anyway.\n"
         + "Then allow Screen Recording and Accessibility when asked.",
         size: 12, weight: .regular, color: gray,
         in: NSRect(x: 40, y: 366, width: 420, height: 60), align: .left, lineSpacing: 2)
    return true
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for (scale, name) in [(1, "background.png"), (2, "background@2x.png")] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
                               pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(origin: .zero, size: size))
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: outDir.appendingPathComponent(name))
}

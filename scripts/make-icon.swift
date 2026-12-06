// Draws the Riptide app icon (a wave inside a rounded square) into an .iconset folder.
// Usage: swift scripts/make-icon.swift <output.iconset>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try? FileManager.default.removeItem(at: out)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.09
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let body = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(colors: [NSColor(red: 0.02, green: 0.36, blue: 0.78, alpha: 1),
                        NSColor(red: 0.0, green: 0.72, blue: 0.86, alpha: 1)])!.draw(in: body, angle: 90)

    body.addClip()
    for (i, alpha) in [(0, 0.95), (1, 0.55), (2, 0.3)] {
        let wave = NSBezierPath()
        let base = rect.minY + rect.height * (0.30 + CGFloat(i) * 0.17)
        wave.move(to: NSPoint(x: rect.minX, y: rect.minY))
        wave.line(to: NSPoint(x: rect.minX, y: base))
        wave.curve(to: NSPoint(x: rect.midX, y: base + rect.height * 0.08),
                   controlPoint1: NSPoint(x: rect.minX + rect.width * 0.2, y: base + rect.height * 0.22),
                   controlPoint2: NSPoint(x: rect.midX - rect.width * 0.15, y: base - rect.height * 0.08))
        wave.curve(to: NSPoint(x: rect.maxX, y: base + rect.height * 0.02),
                   controlPoint1: NSPoint(x: rect.midX + rect.width * 0.18, y: base + rect.height * 0.22),
                   controlPoint2: NSPoint(x: rect.maxX - rect.width * 0.12, y: base - rect.height * 0.1))
        wave.line(to: NSPoint(x: rect.maxX, y: rect.minY))
        wave.close()
        NSColor.white.withAlphaComponent(alpha).setFill()
        wave.fill()
    }
    // Down/up arrows
    let arrow = NSFont.systemFont(ofSize: s * 0.26, weight: .heavy)
    let attrs: [NSAttributedString.Key: Any] = [.font: arrow, .foregroundColor: NSColor.white]
    let text = NSAttributedString(string: "⇅", attributes: attrs)
    let size = text.size()
    text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.minY + rect.height * 0.58))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try draw(base).write(to: out.appendingPathComponent("icon_\(base)x\(base).png"))
    try draw(base * 2).write(to: out.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
print(out.path)

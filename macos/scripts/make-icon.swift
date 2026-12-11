// Draws the app icon and writes Resources/AppIcon.icns.
// Run from macos/: swift scripts/make-icon.swift
import AppKit

func draw(size: CGFloat) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size / 1024

    // macOS icon grid: an 824 pt rounded square centred on a 1024 pt canvas.
    let tile = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 185 * s, yRadius: 185 * s)

    NSGraphicsContext.current?.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
    shadow.shadowBlurRadius = 24 * s
    shadow.set()
    NSColor.black.setFill()
    shape.fill()
    NSGraphicsContext.current?.restoreGraphicsState()

    NSGradient(colors: [
        NSColor(srgbRed: 0.19, green: 0.18, blue: 0.21, alpha: 1),
        NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1),
    ])!.draw(in: shape, angle: -90)
    NSColor.white.withAlphaComponent(0.08).setStroke()
    shape.lineWidth = 4 * s
    shape.stroke()

    // The waveform from the menu bar icon, in a warm "live" gradient.
    let heights: [CGFloat] = [180, 340, 500, 300, 420, 220, 140]
    let barWidth: CGFloat = 62 * s, gap: CGFloat = 38 * s
    let total = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
    var x = (size - total) / 2
    let bars = NSBezierPath()
    for h in heights {
        let r = NSRect(x: x, y: (size - h * s) / 2, width: barWidth, height: h * s)
        bars.append(NSBezierPath(roundedRect: r, xRadius: barWidth / 2, yRadius: barWidth / 2))
        x += barWidth + gap
    }
    NSGradient(colors: [
        NSColor(srgbRed: 1.00, green: 0.42, blue: 0.21, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.78, blue: 0.30, alpha: 1),
    ])!.draw(in: bars, angle: 90)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try draw(size: CGFloat(base)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try draw(size: CGFloat(base * 2)).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try task.run()
task.waitUntilExit()
guard task.terminationStatus == 0 else { fatalError("iconutil failed") }
try draw(size: 1024).write(to: URL(fileURLWithPath: "/tmp/voice-relay-icon-preview.png"))
print("Wrote Resources/AppIcon.icns")

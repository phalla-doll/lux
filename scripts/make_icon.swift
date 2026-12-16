import AppKit
import Foundation

guard CommandLine.arguments.count > 1 else {
    fputs("Usage: make_icon.swift <output.iconset>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let specs: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

func renderIcon(px: Int) -> Data {
    let size = CGFloat(px)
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

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let inset = size * 0.08
    let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = rect.width * 0.225
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

    // Warm dark slate gradient background
    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.14, green: 0.15, blue: 0.18, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0)
    )!
    gradient.draw(in: path, angle: -90)

    // Subtle warm sun glow
    let center = NSPoint(x: size / 2, y: size / 2)
    let glow = NSGradient(
        starting: NSColor(calibratedRed: 1.0, green: 0.80, blue: 0.30, alpha: 0.34),
        ending: NSColor(calibratedRed: 1.0, green: 0.75, blue: 0.20, alpha: 0.0)
    )!
    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    glow.draw(fromCenter: center, radius: 0, toCenter: center, radius: rect.width * 0.48, options: [])
    NSGraphicsContext.restoreGraphicsState()

    // Crisp sun symbol centered inside badge
    let config = NSImage.SymbolConfiguration(pointSize: size * 0.44, weight: .semibold)
    if let symbol = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let tinted = NSImage(size: symbol.size, flipped: false) { drawRect in
            symbol.draw(in: drawRect)
            NSColor(calibratedRed: 1.0, green: 0.86, blue: 0.42, alpha: 1.0).set()
            drawRect.fill(using: .sourceAtop)
            return true
        }
        let s = tinted.size
        let target = NSRect(
            x: (size - s.width) / 2,
            y: (size - s.height) / 2,
            width: s.width,
            height: s.height
        )
        tinted.draw(in: target)
    }

    // Hairline glass border
    NSColor.white.withAlphaComponent(0.14).setStroke()
    path.lineWidth = max(1, size * 0.012)
    path.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for spec in specs {
    let data = renderIcon(px: spec.px)
    try data.write(to: iconsetURL.appendingPathComponent(spec.name))
}

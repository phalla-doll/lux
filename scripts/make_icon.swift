import AppKit
import CoreGraphics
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

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: srgb, components: [r, g, b, a])!
}

func makeSymbolMask(px: Int, targetBox: CGRect) -> CGImage? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    defer { NSGraphicsContext.restoreGraphicsState() }

    let config = NSImage.SymbolConfiguration(pointSize: targetBox.width * 0.72, weight: .bold)
    guard let symbol = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) else {
        return nil
    }

    let symSize = symbol.size
    let maxDim = max(symSize.width, symSize.height)
    let scale = maxDim > 0 ? (targetBox.width / maxDim) : 1.0
    let drawSize = NSSize(width: symSize.width * scale, height: symSize.height * scale)
    let drawRect = NSRect(
        x: targetBox.midX - drawSize.width / 2,
        y: targetBox.midY - drawSize.height / 2,
        width: drawSize.width,
        height: drawSize.height
    )

    // Render solid black silhouette for clean alpha mask
    let tinted = NSImage(size: drawSize, flipped: false) { r in
        symbol.draw(in: r)
        NSColor.black.set()
        r.fill(using: .sourceAtop)
        return true
    }
    tinted.draw(in: drawRect)

    return rep.cgImage
}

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
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    nsCtx.imageInterpolation = .high
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)

    let fullRect = CGRect(x: 0, y: 0, width: size, height: size)
    let inset = size * 0.088
    let tileRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = tileRect.width * 0.225
    let tilePath = CGPath(roundedRect: tileRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // 1. Subtle macOS tile drop shadow
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -size * 0.016),
        blur: size * 0.032,
        color: rgba(0.08, 0.10, 0.22, 0.22)
    )
    cg.setFillColor(rgba(1.0, 1.0, 1.0, 1.0))
    cg.addPath(tilePath)
    cg.fillPath()
    cg.restoreGState()

    // 2. Clipped tile interior
    cg.saveGState()
    cg.addPath(tilePath)
    cg.clip()

    // Clean snowy white to warm butter-cream tile gradient
    let tileGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            rgba(1.00, 1.00, 1.00, 1.0),
            rgba(1.00, 0.992, 0.976, 1.0),
            rgba(1.00, 0.949, 0.894, 1.0),
        ] as CFArray,
        locations: [0.0, 0.65, 1.0]
    )!
    cg.drawLinearGradient(
        tileGrad,
        start: CGPoint(x: tileRect.minX + tileRect.width * 0.1, y: tileRect.maxY),
        end: CGPoint(x: tileRect.maxX - tileRect.width * 0.1, y: tileRect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Soft warm sunlit radial aura behind the sun
    let center = CGPoint(x: tileRect.midX, y: tileRect.midY)
    let auraGrad = CGGradient(
        colorsSpace: srgb,
        colors: [
            rgba(1.00, 0.792, 0.278, 0.28),
            rgba(1.00, 0.549, 0.220, 0.07),
            rgba(1.00, 1.00, 1.00, 0.0),
        ] as CFArray,
        locations: [0.0, 0.62, 1.0]
    )!
    cg.drawRadialGradient(
        auraGrad,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: tileRect.width * 0.45,
        options: []
    )

    // 3. Official SF Symbol `sun.max.fill` with warm shadow + soft-3D gradient fill
    let symbolDim = tileRect.width * 0.72
    let symbolBox = CGRect(
        x: center.x - symbolDim / 2,
        y: center.y - symbolDim / 2,
        width: symbolDim,
        height: symbolDim
    )

    if let mask = makeSymbolMask(px: px, targetBox: symbolBox) {
        // Warm amber drop shadow under the sun glyph
        cg.saveGState()
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        cg.setShadow(
            offset: CGSize(width: 0, height: -tileRect.width * 0.026),
            blur: tileRect.width * 0.056,
            color: rgba(1.00, 0.541, 0.122, 0.34)
        )
        cg.saveGState()
        cg.clip(to: fullRect, mask: mask)
        cg.setFillColor(rgba(1.00, 0.62, 0.17, 1.0))
        cg.fill(fullRect)
        cg.restoreGState()
        cg.endTransparencyLayer()
        cg.restoreGState()

        // Main plush sunlit-gold -> marigold -> tangerine-coral gradient clipped to symbol
        cg.saveGState()
        cg.clip(to: fullRect, mask: mask)

        let sunGrad = CGGradient(
            colorsSpace: srgb,
            colors: [
                rgba(1.00, 0.894, 0.420, 1.0),
                rgba(1.00, 0.635, 0.176, 1.0),
                rgba(0.949, 0.337, 0.188, 1.0),
            ] as CFArray,
            locations: [0.0, 0.50, 1.0]
        )!
        cg.drawLinearGradient(
            sunGrad,
            start: CGPoint(x: symbolBox.minX + symbolBox.width * 0.15, y: symbolBox.maxY),
            end: CGPoint(x: symbolBox.maxX - symbolBox.width * 0.15, y: symbolBox.minY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )

        // Spherical soft-3D specular cheek highlight inside the central sun core
        let coreRadius = symbolDim * 0.22
        let cheekCenter = CGPoint(
            x: center.x - coreRadius * 0.18,
            y: center.y + coreRadius * 0.22
        )
        let cheekGrad = CGGradient(
            colorsSpace: srgb,
            colors: [
                rgba(1.00, 1.00, 1.00, 0.84),
                rgba(1.00, 0.910, 0.550, 0.44),
                rgba(1.00, 0.627, 0.141, 0.0),
            ] as CFArray,
            locations: [0.0, 0.52, 1.0]
        )!
        cg.drawRadialGradient(
            cheekGrad,
            startCenter: cheekCenter,
            startRadius: 0,
            endCenter: cheekCenter,
            endRadius: coreRadius * 1.25,
            options: []
        )

        cg.restoreGState()
    }

    // Crisp inner white glass rim
    cg.setStrokeColor(rgba(1.0, 1.0, 1.0, 0.92))
    cg.setLineWidth(max(1.0, size * 0.008))
    cg.addPath(tilePath)
    cg.strokePath()

    cg.restoreGState()

    // Subtle outer hairline so the white tile stays crisp on light backgrounds
    cg.setStrokeColor(rgba(0.08, 0.095, 0.19, 0.08))
    cg.setLineWidth(max(0.75, size * 0.003))
    cg.addPath(tilePath)
    cg.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for spec in specs {
    let data = renderIcon(px: spec.px)
    try data.write(to: iconsetURL.appendingPathComponent(spec.name))
}

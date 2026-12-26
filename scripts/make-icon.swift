// Az alkalmazásikon megrajzolása: swift scripts/make-icon.swift <kimeneti .iconset mappa>
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage? {
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
}

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: 1024, height: 1024)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.interpolationQuality = .high

    // A macOS ikonrács: 824 px-es lekerekített négyzet, körülötte árnyék.
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: rect, xRadius: 186, yRadius: 186).cgPath

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: NSColor.black.withAlphaComponent(0.38).cgColor)
    ctx.addPath(shape)
    ctx.setFillColor(NSColor(red: 0.12, green: 0.16, blue: 0.24, alpha: 1).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let space = CGColorSpaceCreateDeviceRGB()
    let background = CGGradient(colorsSpace: space, colors: [
        NSColor(red: 0.16, green: 0.22, blue: 0.34, alpha: 1).cgColor,
        NSColor(red: 0.07, green: 0.10, blue: 0.17, alpha: 1).cgColor,
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Felületi térkép motívum: cellarács, néhány zöld és egy piros cellával.
    let cols = 8, rows = 3
    let cell: CGFloat = 62, gap: CGFloat = 14
    let gridW = CGFloat(cols) * cell + CGFloat(cols - 1) * gap
    let x0 = 512 - gridW / 2, y0: CGFloat = 190
    let red = Set([21]), dim = Set([22, 23, 15])
    for r in 0..<rows {
        for c in 0..<cols {
            let i = r * cols + c
            let color: NSColor = red.contains(i) ? NSColor(red: 0.93, green: 0.30, blue: 0.26, alpha: 1)
                : (dim.contains(i) ? NSColor.white.withAlphaComponent(0.16) : NSColor(red: 0.25, green: 0.80, blue: 0.46, alpha: 1))
            let rc = CGRect(x: x0 + CGFloat(c) * (cell + gap), y: y0 + CGFloat(rows - 1 - r) * (cell + gap), width: cell, height: cell)
            ctx.addPath(NSBezierPath(roundedRect: rc, xRadius: 13, yRadius: 13).cgPath)
            ctx.setFillColor(color.cgColor)
            ctx.fillPath()
        }
    }
    ctx.restoreGState()

    // Meghajtó szimbólum felül.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: NSColor.black.withAlphaComponent(0.3).cgColor)
    if let image = symbol("externaldrive.fill", size: 300, weight: .medium, color: .white) {
        let width: CGFloat = 470
        let aspect = image.size.height / image.size.width
        var r = CGRect(x: 512 - width / 2, y: 470, width: width, height: width * aspect)
        let scale = CGFloat(px) / 1024
        let hints: [NSImageRep.HintKey: Any] = [.ctm: AffineTransform(scale: scale * 2), .interpolation: NSImageInterpolation.high.rawValue]
        if let cg = image.cgImage(forProposedRect: &r, context: NSGraphicsContext.current, hints: hints) {
            ctx.draw(cg, in: r)
        }
    }
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
                   ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
                   ("icon_512x512", 512), ("icon_512x512@2x", 1024)] {
    try! render(px).write(to: URL(fileURLWithPath: outDir).appendingPathComponent("\(name).png"))
}
print("kész: \(outDir)")

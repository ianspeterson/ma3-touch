// Draws the MA3 Touch app icon (generic hand on a dark tile) and writes an .iconset folder.
// Usage: swift tools/make_icon.swift <output.iconset>
import AppKit

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let tile = NSRect(x: s * 0.09, y: s * 0.09, width: s * 0.82, height: s * 0.82)
    let path = NSBezierPath(roundedRect: tile, xRadius: s * 0.185, yRadius: s * 0.185)
    NSGradient(colors: [NSColor(calibratedRed: 0.16, green: 0.17, blue: 0.20, alpha: 1), NSColor(calibratedRed: 0.05, green: 0.05, blue: 0.07, alpha: 1)])!.draw(in: path, angle: -90)
    // touch ripple
    let c = NSPoint(x: s * 0.40, y: s * 0.64)
    for (r, a) in [(0.20, 0.16), (0.135, 0.28), (0.07, 0.55)] {
        NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.10, alpha: a).setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - s * r, y: c.y - s * r, width: s * r * 2, height: s * r * 2)).fill()
    }
    // hand
    let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.40, weight: .semibold)
    if let sym = NSImage(systemSymbolName: "hand.point.up.left.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
        let tinted = NSImage(size: sym.size, flipped: false) { r in
            sym.draw(in: r); NSColor.white.set(); r.fill(using: .sourceAtop); return true
        }
        let w = tinted.size.width, h = tinted.size.height
        tinted.draw(in: NSRect(x: s * 0.36, y: s * 0.20, width: w, height: h))
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! render(px).write(to: URL(fileURLWithPath: "\(out)/icon_\(name).png"))
}
print("wrote \(out)")

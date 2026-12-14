import AppKit

// Renders the app icon into an .iconset folder: make_icon <out.iconset>
let outDir = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let u = CGFloat(px) / 1024

    let body = NSBezierPath(roundedRect: NSRect(x: 100 * u, y: 100 * u, width: 824 * u, height: 824 * u), xRadius: 185 * u, yRadius: 185 * u)
    NSGradient(starting: NSColor(srgbRed: 1.0, green: 0.42, blue: 0.32, alpha: 1),
               ending: NSColor(srgbRed: 0.86, green: 0.13, blue: 0.27, alpha: 1))!.draw(in: body, angle: -90)

    let page = NSBezierPath()
    let (x0, y0, x1, y1, fold) = (300 * u, 210 * u, 724 * u, 814 * u, 110 * u)
    page.move(to: NSPoint(x: x0, y: y0))
    page.line(to: NSPoint(x: x1, y: y0))
    page.line(to: NSPoint(x: x1, y: y1 - fold))
    page.line(to: NSPoint(x: x1 - fold, y: y1))
    page.line(to: NSPoint(x: x0, y: y1))
    page.close()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
    shadow.shadowOffset = NSSize(width: 0, height: -10 * u)
    shadow.shadowBlurRadius = 24 * u
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    NSColor.white.setFill()
    page.fill()
    NSGraphicsContext.restoreGraphicsState()

    let corner = NSBezierPath()
    corner.move(to: NSPoint(x: x1 - fold, y: y1))
    corner.line(to: NSPoint(x: x1 - fold, y: y1 - fold))
    corner.line(to: NSPoint(x: x1, y: y1 - fold))
    corner.close()
    NSColor(white: 0.85, alpha: 1).setFill()
    corner.fill()

    NSColor(srgbRed: 1.0, green: 0.84, blue: 0.16, alpha: 0.9).setFill()
    NSBezierPath(roundedRect: NSRect(x: 350 * u, y: 520 * u, width: 300 * u, height: 62 * u), xRadius: 10 * u, yRadius: 10 * u).fill()

    NSColor(white: 0.55, alpha: 1).setFill()
    for (i, w) in [250.0, 300, 300, 220, 300, 260].enumerated() {
        let y = 670 - CGFloat(i) * 75
        guard y > 260 else { break }
        NSBezierPath(roundedRect: NSRect(x: 370 * u, y: y * u, width: CGFloat(w) * u, height: 22 * u), xRadius: 11 * u, yRadius: 11 * u).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                   ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try render(px).write(to: URL(fileURLWithPath: "\(outDir)/icon_\(name).png"))
}

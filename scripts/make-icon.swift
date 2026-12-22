// Draws the app icon. Usage: swift scripts/make-icon.swift <output.iconset>
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = CGFloat(size * scale)
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(pixels), pixelsHigh: Int(pixels),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        // macOS icon grid: an 824 point rounded square inside 1024.
        let square = NSRect(x: 0, y: 0, width: pixels, height: pixels).insetBy(
            dx: pixels * 100 / 1024, dy: pixels * 100 / 1024)
        NSGradient(
            starting: NSColor(red: 0.20, green: 0.24, blue: 0.36, alpha: 1),
            ending: NSColor(red: 0.10, green: 0.12, blue: 0.20, alpha: 1))!.draw(
                in: NSBezierPath(
                    roundedRect: square, xRadius: square.width * 0.225,
                    yRadius: square.width * 0.225), angle: -90)
        let center = NSPoint(x: pixels / 2, y: pixels / 2)
        let radius = square.width * 0.29
        let ring = NSBezierPath()
        // An open ring: a clock face that is also a "come back to this" arrow.
        ring.appendArc(
            withCenter: center, radius: radius, startAngle: 60, endAngle: 120, clockwise: true)
        ring.lineWidth = square.width * 0.075
        ring.lineCapStyle = .round
        NSColor.white.setStroke()
        ring.stroke()
        let hands = NSBezierPath()
        hands.move(to: NSPoint(x: center.x, y: center.y + radius * 0.62))
        hands.line(to: center)
        hands.line(to: NSPoint(x: center.x + radius * 0.46, y: center.y - radius * 0.26))
        hands.lineWidth = square.width * 0.06
        hands.lineCapStyle = .round
        hands.lineJoinStyle = .round
        hands.stroke()
        NSColor(red: 1.0, green: 0.62, blue: 0.25, alpha: 1).setFill()
        let dot = square.width * 0.075
        NSBezierPath(
            ovalIn: NSRect(
                x: center.x - dot, y: center.y + radius - dot, width: dot * 2, height: dot * 2)
        ).fill()
        try bitmap.representation(using: .png, properties: [:])!.write(
            to: folder.appendingPathComponent("icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"))
    }
}

import AppKit
import SteadyOLEDCore

/// Everything is drawn in code, so there are no image assets to keep in step.
enum Icons {
    /// The dial from the panel, reduced to 18 points: a 270 degree track with the level filled in.
    static func menuBarGauge(level: Double, isHolding: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let centre = NSPoint(x: rect.midX, y: rect.midY - 0.5)
            NSColor.black.withAlphaComponent(isHolding ? 0.3 : 0.55).setStroke()
            arc(centre: centre, radius: 6.5, from: 0, to: 1, width: 2).stroke()
            NSColor.black.set()
            if isHolding {
                if level > 0 { arc(centre: centre, radius: 6.5, from: 0, to: level, width: 2).stroke() }
                NSBezierPath(ovalIn: NSRect(x: centre.x - 2, y: centre.y - 2, width: 4, height: 4)).fill()
            } else {
                for x in [-2.0, 1.0] {
                    NSBezierPath(rect: NSRect(x: centre.x + x, y: centre.y - 2.5, width: 1.5, height: 5)).fill()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Clockwise arc along the dial, between two levels.
    private static func arc(centre: NSPoint, radius: CGFloat, from: Double, to: Double, width: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        // Dial angles run clockwise from three o'clock; AppKit's run anticlockwise.
        path.appendArc(withCenter: centre, radius: radius, startAngle: -DialMath.angle(for: from),
                       endAngle: -DialMath.angle(for: to), clockwise: true)
        path.lineWidth = width
        path.lineCapStyle = .round
        return path
    }

    // MARK: App icon

    private static func drawAppIcon(size s: CGFloat) {
        let plate = NSRect(x: 0, y: 0, width: s, height: s).insetBy(dx: s * 0.098, dy: s * 0.098)
        let shape = NSBezierPath(roundedRect: plate, xRadius: s * 0.18, yRadius: s * 0.18)
        NSGradient(starting: NSColor(srgbRed: 0.02, green: 0.022, blue: 0.026, alpha: 1),
                   ending: NSColor(srgbRed: 0.11, green: 0.12, blue: 0.13, alpha: 1))?.draw(in: shape, angle: 90)
        NSColor(white: 1, alpha: 0.14).setStroke()
        shape.lineWidth = max(1, s * 0.006)
        shape.stroke()

        let centre = NSPoint(x: s / 2, y: s * 0.475)
        let radius = s * 0.235, width = s * 0.062, level = 0.68
        NSColor(white: 1, alpha: 0.14).setStroke()
        arc(centre: centre, radius: radius, from: 0, to: 1, width: width).stroke()

        // Short butt-capped slices give a gradient along the arc.
        let start = NSColor(srgbRed: 0.60, green: 0.88, blue: 0.56, alpha: 1)
        let end = NSColor(srgbRed: 0.36, green: 0.86, blue: 0.74, alpha: 1)
        let slices = 80
        for i in 0..<slices {
            let from = level * Double(i) / Double(slices), to = level * Double(i + 1) / Double(slices)
            (start.blended(withFraction: CGFloat(i) / CGFloat(slices), of: end) ?? start).setStroke()
            let slice = arc(centre: centre, radius: radius, from: from, to: min(level, to + 0.004), width: width)
            slice.lineCapStyle = i == 0 ? .round : .butt
            slice.stroke()
        }
        let angle = -DialMath.angle(for: level) * .pi / 180
        let knob = NSPoint(x: centre.x + radius * cos(angle), y: centre.y + radius * sin(angle))
        NSColor(srgbRed: 0.94, green: 0.945, blue: 0.95, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: knob.x - s * 0.05, y: knob.y - s * 0.05, width: s * 0.1, height: s * 0.1)).fill()
        NSBezierPath(ovalIn: NSRect(x: centre.x - s * 0.07, y: centre.y - s * 0.07, width: s * 0.14, height: s * 0.14)).fill()
    }

    private static func appIconPNG(pixels: Int) -> Data? {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        drawAppIcon(size: CGFloat(pixels))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }

    /// Writes an `.iconset` folder for `iconutil`.
    static func renderIconSet(to path: String) -> Bool {
        let folder = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for points in [16, 32, 128, 256, 512] {
                for scale in [1, 2] {
                    guard let png = appIconPNG(pixels: points * scale) else { return false }
                    let suffix = scale == 2 ? "@2x" : ""
                    try png.write(to: folder.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
                }
            }
            return true
        } catch {
            return false
        }
    }
}

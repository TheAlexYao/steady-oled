import Foundation

public struct PixelSize: Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// Mesh dimming switches a share of the pixels fully off in a fine pattern and leaves the rest
/// driven hard. Pattern densities derived from pjc-dev/steadydim (MIT).
public enum MeshMath {
    /// Share of pixels left lit at each step, densest first.
    public static let densities: [Double] = [0.75, 0.5, 0.25, 0.125]
    /// Every pixel is lit at some point within one full cycle of phases.
    public static let phaseCount = 8
    public static let rotationInterval: TimeInterval = 60
    /// The pattern repeats every 4 pixels in both directions.
    public static let tile = 4

    /// The sparsest mesh that still lets `fraction` of the light through, so the lit pixels are
    /// dimmed as little as possible. Nil when even the densest mesh would be too dark.
    public static func step(for fraction: Double) -> Int? {
        densities.lastIndex { $0 >= fraction - 1e-9 }
    }

    /// Light the overlay still has to let through on top of the mesh.
    public static func residualFraction(for fraction: Double, step: Int) -> Double {
        min(1, fraction / densities[step])
    }

    public static func isLit(step: Int, x: Int, y: Int, phase: Int) -> Bool {
        switch step {
        case 0: return !(x % 2 == phase % 2 && y % 2 == (phase / 2) % 2)
        case 1: return (x + y + phase) % 2 == 0
        case 2: return x % 2 == phase % 2 && y % 2 == (phase / 2) % 2
        default: return y % 2 == (phase / 4) % 2 && (x + 2 * ((y / 2) % 2)) % 4 == phase % 4
        }
    }

    /// Premultiplied RGBA bytes: opaque black where a pixel is off, clear where it is lit.
    public static func maskRGBA(step: Int, phase: Int, size: PixelSize) -> Data {
        let rowBytes = size.width * 4
        let rows = (0..<tile).map { y -> Data in
            var row = Data(count: rowBytes)
            for x in 0..<size.width where !isLit(step: step, x: x, y: y, phase: phase) { row[x * 4 + 3] = 255 }
            return row
        }
        var mask = Data(capacity: rowBytes * size.height)
        for y in 0..<size.height { mask.append(rows[y % tile]) }
        return mask
    }

    /// The backing size in pixels if, and only if, it maps one to one onto the panel. An unknown
    /// panel size, a scaled resolution or a fractional frame all fail closed: the mesh would be
    /// resampled into a smear.
    public static func nativeSize(frameWidth: Double, frameHeight: Double, backingScale: Double,
                                  panel: PixelSize?) -> PixelSize? {
        guard let panel, panel.width > 0, panel.height > 0, backingScale > 0 else { return nil }
        let width = frameWidth * backingScale, height = frameHeight * backingScale
        guard abs(width - Double(panel.width)) < 0.01, abs(height - Double(panel.height)) < 0.01 else { return nil }
        return panel
    }
}

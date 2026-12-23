import Foundation

/// One display's red, green and blue transfer tables, exactly as captured.
public struct GammaTables: Equatable, Sendable {
    public let red: [Float]
    public let green: [Float]
    public let blue: [Float]

    public static let sampleRange = 2...16384

    public init?(red: [Float], green: [Float], blue: [Float]) {
        guard Self.sampleRange.contains(red.count), red.count == green.count, red.count == blue.count,
              [red, green, blue].allSatisfy({ $0.allSatisfy { $0.isFinite && (0...1).contains($0) } })
        else { return nil }
        self.red = red
        self.green = green
        self.blue = blue
    }

    fileprivate init(composedRed: [Float], green: [Float], blue: [Float]) {
        red = composedRed
        self.green = green
        self.blue = blue
    }

    public var sampleCount: Int { red.count }

    /// False for a table that is close to black. Restoring to one would leave the panel dark, so it
    /// must never be accepted as the baseline.
    public var isUsableBaseline: Bool {
        [red, green, blue].allSatisfy { ($0.max() ?? 0) >= 0.2 }
    }

    public static func identity(sampleCount: Int) -> GammaTables? {
        guard sampleRange.contains(sampleCount) else { return nil }
        let ramp = (0..<sampleCount).map { Float(Double($0) / Double(sampleCount - 1)) }
        return GammaTables(red: ramp, green: ramp, blue: ramp)
    }
}

extension GammaTables: Codable {
    private enum CodingKeys: String, CodingKey { case red, green, blue }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        guard let valid = GammaTables(red: try box.decode([Float].self, forKey: .red),
                                      green: try box.decode([Float].self, forKey: .green),
                                      blue: try box.decode([Float].self, forKey: .blue)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Gamma tables are empty, uneven or out of range"))
        }
        self = valid
    }
}

/// Identifies a composed table, so an unchanged one is not rebuilt or rewritten on every tick.
/// `fraction` carries the level together with the curve and panel maximum it was resolved against.
public struct GammaCacheKey: Equatable, Sendable {
    public let fraction: Double
    public let shadowDetail: Double
    public let baselineGeneration: Int

    public init(fraction: Double, shadowDetail: Double, baselineGeneration: Int) {
        self.fraction = fraction
        self.shadowDetail = shadowDetail
        self.baselineGeneration = baselineGeneration
    }
}

public enum GammaMath {
    /// Readback may be quantised by the display pipeline. Anything past this is another writer.
    public static let readbackTolerance: Float = 0.004

    // sRGB transfer function. It has a straight section near black, which a plain power curve lacks.
    public static func signalToLight(_ v: Double) -> Double {
        v <= 0.04045 ? max(0, v) / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    public static func lightToSignal(_ l: Double) -> Double {
        l <= 0.0031308 ? max(0, l) * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055
    }

    /// Where on the baseline curve an input signal should land once dimmed.
    ///
    /// Exact light scaling dims every tone by the same share of light, which crushes shadows into
    /// the last few signal steps. Scaling the signal keeps shadow separation. `shadowDetail` blends
    /// from the first (0) to the second (1). White is the same in both.
    public static func attenuatedInput(_ v: Double, fraction: Double, shadowDetail: Double) -> Double {
        let mix = min(1, max(0, shadowDetail))
        let exact = lightToSignal(fraction * signalToLight(v))
        let linear = lightToSignal(fraction) * v
        return min(1, max(0, (1 - mix) * exact + mix * linear))
    }

    /// Straight-line lookup into a table spanning 0...1.
    public static func interpolate(_ table: [Float], at x: Double) -> Float {
        guard let first = table.first else { return 0 }
        guard table.count > 1 else { return first }
        let position = min(1, max(0, x)) * Double(table.count - 1)
        let index = min(table.count - 2, Int(position))
        let t = position - Double(index)
        return Float(Double(table[index]) * (1 - t) + Double(table[index + 1]) * t)
    }

    /// Dims by reading each captured channel at an attenuated input. The result depends only on the
    /// baseline and the target, so calling it again never compounds earlier dimming.
    public static func compose(baseline: GammaTables, fraction: Double, shadowDetail: Double) -> GammaTables {
        guard fraction < 1 else { return baseline }
        let count = baseline.sampleCount
        let inputs = (0..<count).map {
            attenuatedInput(Double($0) / Double(count - 1), fraction: fraction, shadowDetail: shadowDetail)
        }
        return GammaTables(composedRed: inputs.map { interpolate(baseline.red, at: $0) },
                           green: inputs.map { interpolate(baseline.green, at: $0) },
                           blue: inputs.map { interpolate(baseline.blue, at: $0) })
    }

    /// Largest difference on any channel. Tables of different lengths are compared by position.
    public static func maximumDeviation(_ a: GammaTables, _ b: GammaTables) -> Float {
        let count = max(a.sampleCount, b.sampleCount)
        var worst: Float = 0
        for (x, y) in [(a.red, b.red), (a.green, b.green), (a.blue, b.blue)] {
            if x.count == y.count {
                for i in 0..<count { worst = max(worst, abs(x[i] - y[i])) }
            } else {
                for i in 0..<count {
                    let position = Double(i) / Double(count - 1)
                    worst = max(worst, abs(interpolate(x, at: position) - interpolate(y, at: position)))
                }
            }
        }
        return worst
    }

    public static func matches(_ a: GammaTables, _ b: GammaTables, tolerance: Float = readbackTolerance) -> Bool {
        maximumDeviation(a, b) <= tolerance
    }
}

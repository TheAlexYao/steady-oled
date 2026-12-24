import Foundation

/// How macOS maps the brightness slider (0...1) to a white level in nits.
///
/// Up to the knee the level is the table value itself. Above it the steps are evenly spaced in
/// ratio up to the table top, then squeezed linearly so the last step lands on the panel's real
/// maximum white. Model and fallback table derived from pjc-dev/steadydim (MIT).
public struct BrightnessCurve: Equatable, Sendable {
    public let table: [Double]
    public let kneeNits: Double

    /// Values reported by CoreBrightness on a PROLED MacBook Pro. Used until the live table is read.
    public static let stock = BrightnessCurve(
        uncheckedTable: [0.0, 1.0, 2.03, 4.10, 8.31, 16.84, 34.11, 69.11, 140.0,
                         192.22, 254.85, 329.99, 420.12, 528.22, 657.89, 813.44, 1000.0],
        kneeNits: 140.0)

    private init(uncheckedTable: [Double], kneeNits: Double) {
        table = uncheckedTable
        self.kneeNits = kneeNits
    }

    /// Rejects anything that is not a plausible, rising nits table.
    public init?(table: [Double], kneeNits: Double) {
        guard table.count >= 9, table.count <= 1024,
              table.allSatisfy(\.isFinite), kneeNits.isFinite,
              table[0] == 0, table[1] > 0,
              let top = table.last, (300...5000).contains(top),
              zip(table, table.dropFirst()).allSatisfy({ $0 <= $1 }),
              kneeNits >= table[1], kneeNits < top else { return nil }
        self.init(uncheckedTable: table, kneeNits: kneeNits)
    }

    public func nits(at level: Double, maxNits: Double) -> Double {
        guard level > 0 else { return 0 }
        let last = table.count - 1
        let position = min(1, level) * Double(last)
        let kneeIndex = table.lastIndex { $0 <= kneeNits + 0.01 } ?? last

        if position <= Double(kneeIndex) || kneeIndex >= last {
            let index = min(last - 1, Int(position))
            let low = table[index], high = table[index + 1]
            // The first step holds its level all the way down; there is no ratio from zero.
            guard low > 0 else { return min(maxNits, high) }
            return min(maxNits, low * pow(high / low, position - Double(index)))
        }
        let knee = table[kneeIndex], top = table[last]
        let t = (position - Double(kneeIndex)) / Double(last - kneeIndex)
        let unsqueezed = knee * pow(top / knee, t)
        return min(maxNits, knee + (unsqueezed - knee) * (maxNits - knee) / (top - knee))
    }

    /// Reads the built-in panel's table out of `corebrightnessdiag status-info` output.
    /// Only the display flagged `builtIn` is considered, never another panel's table.
    public init?(diagnosticsPlist data: Data) {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let infos = root["CBDisplayInfo"] as? [[String: Any]],
              let uuid = infos.first(where: { $0["builtIn"] as? Bool == true })?["UUID"] as? String,
              let display = (root["CBDisplays"] as? [String: Any])?[uuid],
              let numbers = Self.find("NitsToUserBrightnessTable", in: display) as? [NSNumber] else { return nil }
        let knee = (Self.find("SnappingSDRLimit", in: display) as? NSNumber)?.doubleValue
        self.init(table: numbers.map(\.doubleValue), kneeNits: knee ?? Self.stock.kneeNits)
    }

    private static func find(_ key: String, in node: Any) -> Any? {
        if let dictionary = node as? [String: Any] {
            if let hit = dictionary[key] { return hit }
            for child in dictionary.values { if let hit = find(key, in: child) { return hit } }
        } else if let array = node as? [Any] {
            for child in array { if let hit = find(key, in: child) { return hit } }
        }
        return nil
    }
}

/// The user-facing 0...1 dial position. The dial and saved settings can never reach a black screen.
/// Only the brightness keys can, and only while the app is sure to receive the key that undoes it.
public enum BrightnessLevel {
    public static let keySteps = 16.0
    public static let minimum = 1.0 / keySteps
    /// The built-in panel is fully dark. Never saved and never produced by `clamp`.
    public static let off = 0.0

    public static func clamp(_ level: Double) -> Double {
        guard level.isFinite else { return minimum }
        return min(1, max(minimum, level))
    }

    /// One brightness key press: 16 steps, or quarter steps with Option+Shift. Snaps to the grid.
    /// With `allowOff`, one more press down from the minimum is off. Up from off is always the minimum.
    public static func step(from level: Double, direction: Int, fine: Bool, allowOff: Bool = false) -> Double {
        if level <= off { return allowOff && direction <= 0 ? off : minimum }
        if allowOff, direction < 0, level <= minimum { return off }
        let grid = keySteps * 4
        return clamp(((level * grid).rounded() + Double(direction.signum()) * (fine ? 1 : 4)) / grid)
    }
}

/// How much light the software has to let through, as a share of the panel's maximum white.
public struct DimTarget: Equatable, Sendable {
    /// White never drops below 3% of the signal range, whatever the level or panel maximum.
    public static let minimumWhiteSignal = 0.03
    /// The overlay is never more opaque than this, so the screen cannot go unrecoverably black.
    public static let maximumOverlayOpacity = 0.96

    public let fraction: Double

    public init(level: Double, curve: BrightnessCurve, maxNits: Double) {
        let wanted = maxNits > 0 ? curve.nits(at: BrightnessLevel.clamp(level), maxNits: maxNits) / maxNits : 1
        fraction = min(1, max(GammaMath.signalToLight(Self.minimumWhiteSignal), wanted))
    }

    public init(fraction: Double) {
        self.fraction = min(1, max(GammaMath.signalToLight(Self.minimumWhiteSignal), fraction))
    }

    /// Opacity of a black window that lets this much light through. Windows are blended in signal
    /// space, so the share of light has to be converted first.
    public var overlayOpacity: Double {
        min(Self.maximumOverlayOpacity, max(0, 1 - GammaMath.lightToSignal(fraction)))
    }

    /// What the overlay really delivers once its opacity cap is applied.
    public var overlayFraction: Double { GammaMath.signalToLight(1 - overlayOpacity) }
}

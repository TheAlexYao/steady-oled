import Foundation

/// Geometry of the 270 degree brightness dial. Angles are clockwise from three o'clock in a
/// y-down view, so the arc starts at 135 degrees (level 0) and ends at 405 degrees (level 1).
/// The 90 degree gap at the bottom is a dead zone that snaps to whichever end is closer.
public enum DialMath {
    public static let startAngle = 135.0
    public static let sweep = 270.0
    /// Touches closer to the centre than this carry no useful angle.
    public static let deadCentreRadius = 22.0

    public static func angle(for level: Double) -> Double {
        startAngle + sweep * min(1, max(0, level))
    }

    /// Level under the pointer, or nil in the dead centre.
    ///
    /// `previous` is the last level of the drag in progress. A jump of more than half the scale
    /// between two drag events means the pointer crossed the gap, so the dial holds the end it was
    /// at instead of wrapping from full brightness to minimum.
    public static func level(dx: Double, dy: Double, previous: Double? = nil) -> Double? {
        guard dx * dx + dy * dy >= deadCentreRadius * deadCentreRadius else { return nil }
        var degrees = atan2(dy, dx) * 180 / .pi
        if degrees < 0 { degrees += 360 }

        let candidate: Double
        if degrees > 45 && degrees < startAngle {
            candidate = degrees < 90 ? 1 : 0
        } else {
            if degrees <= 45 { degrees += 360 }
            candidate = min(1, max(0, (degrees - startAngle) / sweep))
        }
        if let previous, abs(candidate - previous) > 0.5 {
            return previous >= 0.5 ? 1 : 0
        }
        return candidate
    }
}

import Foundation

/// What the built-in display looked like before SteadyOLED touched it.
///
/// The originals are constants. The two optional ones are recorded only when the app is about to
/// change that setting, and once recorded they cannot be replaced. `appliedGamma` is the exception:
/// it follows whatever color table the app currently has in place.
public struct RecoverySnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let id: UUID
    public let createdAt: Date
    /// Gamma tables and dithering reset on reboot, so they are only restored within the same boot.
    public let bootSession: String
    public let displayID: UInt32
    public let originalHardwareBrightness: Float
    public let originalGamma: GammaTables
    /// Nil when the app never changed Auto-Brightness.
    public let originalAutoBrightness: Bool?
    /// Nil when the app never changed dithering.
    public let originalDither: Bool?
    /// The color table SteadyOLED put in place and has to take out again. Nil when it has none there.
    public let appliedGamma: GammaTables?

    public init?(id: UUID = UUID(), createdAt: Date = Date(), bootSession: String, displayID: UInt32,
                 originalHardwareBrightness: Float, originalGamma: GammaTables,
                 originalAutoBrightness: Bool? = nil, originalDither: Bool? = nil,
                 appliedGamma: GammaTables? = nil) {
        guard displayID != 0, Self.isValid(brightness: originalHardwareBrightness) else { return nil }
        self.init(version: Self.currentVersion, id: id, createdAt: createdAt, bootSession: bootSession,
                  displayID: displayID, brightness: originalHardwareBrightness, gamma: originalGamma,
                  autoBrightness: originalAutoBrightness, dither: originalDither, applied: appliedGamma)
    }

    private init(version: Int, id: UUID, createdAt: Date, bootSession: String, displayID: UInt32,
                 brightness: Float, gamma: GammaTables, autoBrightness: Bool?, dither: Bool?, applied: GammaTables?) {
        self.version = version
        self.id = id
        self.createdAt = createdAt
        self.bootSession = bootSession
        self.displayID = displayID
        originalHardwareBrightness = brightness
        originalGamma = gamma
        originalAutoBrightness = autoBrightness
        originalDither = dither
        appliedGamma = applied
    }

    private static func isValid(brightness: Float) -> Bool {
        brightness.isFinite && (0...1).contains(brightness)
    }

    /// Adds originals for settings changed after activation. Values already recorded are kept.
    public func recording(autoBrightness: Bool? = nil, dither: Bool? = nil) -> RecoverySnapshot {
        RecoverySnapshot(version: version, id: id, createdAt: createdAt, bootSession: bootSession,
                         displayID: displayID, brightness: originalHardwareBrightness, gamma: originalGamma,
                         autoBrightness: originalAutoBrightness ?? autoBrightness,
                         dither: originalDither ?? dither, applied: appliedGamma)
    }

    /// Notes which color table is ours now, or that none is.
    public func applying(gamma: GammaTables?) -> RecoverySnapshot {
        RecoverySnapshot(version: version, id: id, createdAt: createdAt, bootSession: bootSession,
                         displayID: displayID, brightness: originalHardwareBrightness, gamma: originalGamma,
                         autoBrightness: originalAutoBrightness, dither: originalDither, applied: gamma)
    }

    // MARK: Codec

    public enum CodecError: Error, Equatable { case unsupportedVersion(Int), invalidValue }

    /// Single-line JSON, so one snapshot is one line on the watchdog pipe.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    public static func decoded(from data: Data) throws -> RecoverySnapshot {
        let snapshot = try JSONDecoder().decode(RecoverySnapshot.self, from: data)
        guard snapshot.version == currentVersion else { throw CodecError.unsupportedVersion(snapshot.version) }
        guard snapshot.displayID != 0, isValid(brightness: snapshot.originalHardwareBrightness) else {
            throw CodecError.invalidValue
        }
        return snapshot
    }
}

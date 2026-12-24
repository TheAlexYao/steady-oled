import Foundation

/// The built-in panel settings SteadyOLED is allowed to change. Implementations must refuse any
/// display that is not built in.
public protocol PanelHardware: AnyObject {
    func brightness(of display: UInt32) -> Float?
    func setBrightness(_ value: Float, of display: UInt32) -> Bool
    /// Nil when the display has no ambient light compensation or it cannot be read.
    func autoBrightness(of display: UInt32) -> Bool?
    /// True only if the new value was read back.
    func setAutoBrightness(_ enabled: Bool, of display: UInt32) -> Bool
    func gammaTables(of display: UInt32) -> GammaTables?
    func setGammaTables(_ tables: GammaTables, of display: UInt32) -> Bool
    /// Nil unless exactly one built-in framebuffer reports its dither state.
    func dither() -> Bool?
    /// True only if the new value was read back.
    func setDither(_ enabled: Bool) -> Bool
}

public struct RestoreOutcome: Equatable, Sendable {
    public var brightness = true
    public var gamma = true
    public var autoBrightness = true
    public var dither = true
    /// False when the panel was still bright, so overlays and color table were deliberately kept.
    public var dimmingReleased = true

    public init() {}

    public var isComplete: Bool { brightness && gamma && autoBrightness && dither }

    public var failedSettings: [String] {
        [(brightness, "brightness"), (gamma, "color table"),
         (autoBrightness, "Auto-Brightness"), (dither, "dithering")].filter { !$0.0 }.map(\.1)
    }
}

/// The one restore sequence, shared by the app, the watchdog and stale-journal recovery.
///
/// The panel goes down first and is given time to settle. Only once it reads back as down is the
/// software dimming released. Anything else shows a full-brightness flash, or leaves the panel there.
public enum PanelRestorer {
    public static let settleTime: TimeInterval = 0.35
    /// How far above the original brightness the panel may read and still count as down.
    public static let brightnessTolerance: Float = 0.02
    /// Readings up to this count as a panel that is off.
    public static let offThreshold: Float = 0.005

    public struct Lowered: Sendable {
        /// The panel was already there, or the write was accepted. Not proof that it moved.
        public let accepted: Bool
        public let needsSettling: Bool
    }

    /// Step 1: put hardware brightness back.
    public static func lowerPanel(_ hardware: PanelHardware, display: UInt32, snapshot: RecoverySnapshot) -> Lowered {
        let target = snapshot.originalHardwareBrightness
        if let current = hardware.brightness(of: display), abs(current - target) < 0.001 {
            return Lowered(accepted: true, needsSettling: false)
        }
        return Lowered(accepted: hardware.setBrightness(target, of: display), needsSettling: true)
    }

    /// True only if the panel reads back no brighter than it was before activation.
    public static func isLowered(_ hardware: PanelHardware, display: UInt32, snapshot: RecoverySnapshot) -> Bool {
        guard let current = hardware.brightness(of: display) else { return false }
        return current <= snapshot.originalHardwareBrightness + brightnessTolerance
    }

    /// True if the panel is still off although it was not off before activation. A write that is accepted
    /// but does nothing would otherwise leave the user with a black screen.
    static func isStuckOff(_ hardware: PanelHardware, display: UInt32, snapshot: RecoverySnapshot) -> Bool {
        guard snapshot.originalHardwareBrightness > offThreshold,
              let current = hardware.brightness(of: display) else { return false }
        return current <= offThreshold
    }

    /// Step 2, after settling: overlays, color table, Auto-Brightness, then dithering. Changes nothing
    /// unless the panel is confirmed to be down.
    public static func releaseSoftware(_ hardware: PanelHardware, display: UInt32, snapshot: RecoverySnapshot,
                                       lowered: Lowered, sameBoot: Bool,
                                       hideOverlays: () -> Void = {}) -> RestoreOutcome {
        var outcome = RestoreOutcome()
        guard isLowered(hardware, display: display, snapshot: snapshot) else {
            outcome.brightness = false
            outcome.dimmingReleased = false
            return outcome
        }
        outcome.brightness = lowered.accepted && !isStuckOff(hardware, display: display, snapshot: snapshot)
        hideOverlays()
        if sameBoot { outcome.gamma = releaseGamma(hardware, display: display, snapshot: snapshot) }
        if let original = snapshot.originalAutoBrightness, hardware.autoBrightness(of: display) != original {
            outcome.autoBrightness = hardware.setAutoBrightness(original, of: display)
        }
        if sameBoot, let original = snapshot.originalDither, hardware.dither() != original {
            outcome.dither = hardware.setDither(original)
        }
        return outcome
    }

    /// Takes SteadyOLED's color table out. True once it is no longer in place. A table that something
    /// else wrote since, or that was never ours, is left alone.
    public static func releaseGamma(_ hardware: PanelHardware, display: UInt32, snapshot: RecoverySnapshot) -> Bool {
        guard let applied = snapshot.appliedGamma else { return true }
        guard let current = hardware.gammaTables(of: display) else { return false }
        guard GammaMath.matches(current, applied) else { return true }
        guard hardware.setGammaTables(snapshot.originalGamma, of: display),
              let readback = hardware.gammaTables(of: display) else { return false }
        return GammaMath.matches(readback, snapshot.originalGamma)
    }

    /// The whole sequence, blocking. `hideOverlays` runs once the panel is confirmed to be down.
    public static func restore(_ hardware: PanelHardware, display: UInt32, snapshot: RecoverySnapshot, sameBoot: Bool,
                               settle: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                               hideOverlays: () -> Void = {}) -> RestoreOutcome {
        let lowered = lowerPanel(hardware, display: display, snapshot: snapshot)
        if lowered.needsSettling { settle(settleTime) }
        return releaseSoftware(hardware, display: display, snapshot: snapshot, lowered: lowered,
                               sameBoot: sameBoot, hideOverlays: hideOverlays)
    }
}

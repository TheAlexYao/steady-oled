import Foundation
import XCTest
@testable import SteadyOLED
@testable import SteadyOLEDCore

/// Stands in for the display, its overlays and the crash helper, and logs every change in order.
/// It fails the test the moment the picture would flash: panel near 100% with no dimming in place.
@MainActor
final class World {
    let panel = FakePanel()
    lazy var surfaces = FakeSurfaces(panel)
    let recovery: FakeRecovery
    let keys = FakeKeys()
    let defaults: UserDefaults
    private let suite = "steadyoled-tests-\(UUID().uuidString)"

    init() {
        recovery = FakeRecovery(panel)
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(0.5, forKey: "level")
    }

    func cleanUp() { defaults.removePersistentDomain(forName: suite) }

    func makeController(pause: (@MainActor (TimeInterval) async -> Void)? = nil) -> DimmerController {
        DimmerController(hardware: panel, surfaces: surfaces, recovery: recovery, keys: keys, defaults: defaults,
                         requestDisplaySleep: { [panel] in panel.log.append("displays sleep") },
                         pause: pause ?? { [panel] seconds in panel.log.append("wait \(seconds)"); await Task.yield() },
                         settle: { [panel] seconds in panel.log.append("wait \(seconds)") })
    }
}

final class FakePanel: BuiltinPanel, @unchecked Sendable {
    var log: [String] = []
    var currentStatus = BuiltinStatus.ready(1)
    var level: Float? = 0.4
    var auto: Bool? = true
    var ditherOn: Bool? = true
    var tables: GammaTables
    let baseline: GammaTables
    var overlayShown = false
    var acceptsBrightness = true
    /// Reports success for every brightness write but stays where it is.
    var ignoresBrightness = false
    var acceptsAutoBrightness = true
    var acceptsGamma = true
    var reachesMaximum = true
    var checksForFlash = true
    var onDither: () -> Void = {}

    init() {
        let v = (0..<1024).map { Float($0) / 1023 }
        baseline = GammaTables(red: v, green: v.map { $0 * 0.96 }, blue: v.map { $0 * 0.9 })!
        tables = baseline
    }

    var isDimmed: Bool { overlayShown || GammaMath.maximumDeviation(tables, baseline) > 0.05 }

    func checkForFlash(_ step: String) {
        guard checksForFlash, let level, level > 0.9 else { return }
        XCTAssertTrue(isDimmed, "flash after \(step): \(log)")
    }

    func status() -> BuiltinStatus { currentStatus }
    func panelNits() -> Double? { nil }
    func brightness(of display: UInt32) -> Float? { currentStatus == .absent ? nil : level }

    func setBrightness(_ value: Float, of display: UInt32) -> Bool {
        guard acceptsBrightness, currentStatus != .absent else { return false }
        if ignoresBrightness { return true }
        level = value == 1 && !reachesMaximum ? 0.8 : value
        log.append("panel \(value)")
        checkForFlash("panel \(value)")
        return true
    }

    func autoBrightness(of display: UInt32) -> Bool? { auto }

    func setAutoBrightness(_ enabled: Bool, of display: UInt32) -> Bool {
        guard acceptsAutoBrightness, auto != nil else { return false }
        auto = enabled
        log.append("auto \(enabled)")
        return true
    }

    func gammaTables(of display: UInt32) -> GammaTables? { currentStatus == .absent ? nil : tables }

    func setGammaTables(_ new: GammaTables, of display: UInt32) -> Bool {
        guard acceptsGamma, currentStatus != .absent else { return false }
        tables = new
        let step = new == baseline ? "gamma baseline" : "gamma dimmed"
        log.append(step)
        checkForFlash(step)
        return true
    }

    func dither() -> Bool? { ditherOn }

    func setDither(_ enabled: Bool) -> Bool {
        guard ditherOn != nil else { return false }
        ditherOn = enabled
        onDither()
        log.append("dither \(enabled)")
        return true
    }
}

@MainActor
final class FakeSurfaces: BuiltinSurfaces {
    private let panel: FakePanel
    var meshFits = true
    var screenExists = true
    private(set) var meshShown = false

    init(_ panel: FakePanel) { self.panel = panel }

    func showOverlay(_ target: DimTarget, on display: UInt32) -> Bool {
        guard screenExists else { return false }
        if !panel.overlayShown || meshShown { panel.log.append("overlay") }
        panel.overlayShown = true
        meshShown = false
        return true
    }

    func showMesh(_ target: DimTarget, on display: UInt32) -> Bool {
        guard screenExists, meshFits else { return false }
        if !meshShown { panel.log.append("mesh") }
        panel.overlayShown = true
        meshShown = true
        return true
    }

    func hideAll() {
        guard panel.overlayShown else { return }
        panel.overlayShown = false
        meshShown = false
        panel.log.append("overlay hidden")
        panel.checkForFlash("overlay hidden")
    }

    func rotateMeshIfDue() {}
}

/// Stands in for the event tap. `granted` is the Accessibility permission.
@MainActor
final class FakeKeys: BrightnessKeyCapture {
    var granted = false
    var onStep: ((Int, Bool) -> Void)?
    var capturing = false
    private(set) var isInstalled = false

    func syncWithPermission() { isInstalled = granted }
    func requestPermission() {}
    func remove() { isInstalled = false }
    /// Like the real tap, only delivers a key that it is allowed to take.
    func press(_ direction: Int) { if isInstalled, capturing { onStep?(direction, false) } }
}

@MainActor
final class FakeRecovery: RecoveryGuarding {
    private let panel: FakePanel
    var journal: RecoverySnapshot?
    var stale: RecoverySnapshot?
    var canArm = true
    var abandoned = false
    var helperIsRunning = false
    var onArm: () -> Void = {}

    init(_ panel: FakePanel) { self.panel = panel }

    func arm(_ snapshot: RecoverySnapshot) async -> Bool {
        guard canArm else { return false }
        panel.log.append("armed")
        journal = snapshot
        helperIsRunning = true
        await Task.yield()
        onArm()
        return true
    }

    func update(_ snapshot: RecoverySnapshot) -> Bool {
        panel.log.append("journal updated")
        journal = snapshot
        return true
    }

    func disarm(_ id: UUID) {
        panel.log.append("disarmed")
        if journal?.id == id { journal = nil }
        if stale?.id == id { stale = nil }
        helperIsRunning = false
    }

    func abandon() { abandoned = true }

    func claimStaleSnapshot() -> StaleClaim {
        guard let stale else { return .none }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("steadyoled-\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: url) }
        return .found(stale, lock: FileLock(url: url)!)
    }
}

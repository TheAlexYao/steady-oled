import XCTest
@testable import SteadyOLEDCore

final class BrightnessModelTests: XCTestCase {
    private let curve = BrightnessCurve.stock

    func testKeyStepsUpToTheKneeAreTableValues() {
        XCTAssertEqual(curve.nits(at: 1 / 16, maxNits: 600), 1, accuracy: 1e-9)
        XCTAssertEqual(curve.nits(at: 4 / 16, maxNits: 600), 8.31, accuracy: 1e-9)
        XCTAssertEqual(curve.nits(at: 0.5, maxNits: 600), 140, accuracy: 1e-9)
        XCTAssertEqual(curve.nits(at: 0, maxNits: 600), 0)
    }

    func testMatchesTheLiveReadingFromTheTargetMac() {
        // Read on Mac17,13: brightness 0.48678, driver level 144.7 nits, HDR headroom 1.2.
        XCTAssertEqual(curve.nits(at: 0.48677728, maxNits: 600), 144.7 / 1.2, accuracy: 0.5)
    }

    func testTopStepLandsOnThePanelMaximumAndTheCurveRises() {
        for maximum in [500.0, 600, 1000] {
            XCTAssertEqual(curve.nits(at: 1, maxNits: maximum), maximum, accuracy: 1e-6)
            let values = (0...400).map { curve.nits(at: Double($0) / 400, maxNits: maximum) }
            XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 })
        }
    }

    func testRejectsImplausibleTables() {
        XCTAssertNil(BrightnessCurve(table: [0, 1, 2], kneeNits: 1))
        XCTAssertNil(BrightnessCurve(table: [0, 1, 2, 4, 3, 16, 34, 69, 600], kneeNits: 140))
        XCTAssertNil(BrightnessCurve(table: curve.table, kneeNits: 2000))
        XCTAssertNil(BrightnessCurve(table: curve.table.map { $0 * 100 }, kneeNits: 140))
        XCTAssertNotNil(BrightnessCurve(table: curve.table, kneeNits: 140))
    }

    func testDiagnosticsUseOnlyTheBuiltInDisplay() throws {
        let external = curve.table.map { $0 * 0.4 }
        let root: [String: Any] = [
            "CBDisplayInfo": [["UUID": "EXT", "builtIn": false], ["UUID": "INT", "builtIn": true]],
            "CBDisplays": ["EXT": ["BrightnessControlCapabilities": ["NitsToUserBrightnessTable": external]],
                           "INT": ["BrightnessControlCapabilities": ["NitsToUserBrightnessTable": curve.table],
                                   "Display": ["SnappingSDRLimit": 140]]]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
        XCTAssertEqual(BrightnessCurve(diagnosticsPlist: data), curve)
        XCTAssertNil(BrightnessCurve(diagnosticsPlist: Data("not a plist".utf8)))
    }

    func testLevelNeverReachesBlack() {
        XCTAssertEqual(BrightnessLevel.clamp(0), 1.0 / 16)
        XCTAssertEqual(BrightnessLevel.clamp(.nan), 1.0 / 16)
        var level = 1.0
        for _ in 0..<40 { level = BrightnessLevel.step(from: level, direction: -1, fine: false) }
        XCTAssertEqual(level, 1.0 / 16)
        XCTAssertEqual(BrightnessLevel.step(from: 0.5, direction: 1, fine: false), 9.0 / 16)
        XCTAssertEqual(BrightnessLevel.step(from: 0.5, direction: -1, fine: true), 31.0 / 64)
        XCTAssertEqual(BrightnessLevel.step(from: 1, direction: 1, fine: false), 1)
    }

    func testOnlyKeysThatMayTurnThePanelOffReachZero() {
        let minimum = BrightnessLevel.minimum
        for fine in [false, true] {
            func step(_ level: Double, _ direction: Int, allowOff: Bool) -> Double {
                BrightnessLevel.step(from: level, direction: direction, fine: fine, allowOff: allowOff)
            }
            XCTAssertEqual(step(minimum, -1, allowOff: true), 0)
            XCTAssertEqual(step(0, -1, allowOff: true), 0)
            XCTAssertEqual(step(0, 1, allowOff: true), minimum)
            XCTAssertEqual(step(minimum, -1, allowOff: false), minimum)
            XCTAssertEqual(step(0, 1, allowOff: false), minimum)
            XCTAssertEqual(step(0, -1, allowOff: false), minimum)
        }
        // From between two steps it stops at the minimum first.
        XCTAssertEqual(BrightnessLevel.step(from: 5.0 / 64, direction: -1, fine: false, allowOff: true), minimum)
        var level = 1.0
        for _ in 0..<15 { level = BrightnessLevel.step(from: level, direction: -1, fine: false, allowOff: true) }
        XCTAssertEqual(level, minimum)
    }

    func testDimTargetKeepsAVisibleFloorAndCapsTheOverlay() {
        for maximum in [600.0, 1200, 100_000] {
            let lowest = DimTarget(level: 0, curve: curve, maxNits: maximum)
            XCTAssertGreaterThanOrEqual(GammaMath.lightToSignal(lowest.fraction), 0.03 - 1e-9)
            XCTAssertLessThanOrEqual(lowest.overlayOpacity, 0.96)
        }
        XCTAssertEqual(DimTarget(level: 1, curve: curve, maxNits: 600).overlayOpacity, 0, accuracy: 1e-9)
        let middle = DimTarget(level: 0.5, curve: curve, maxNits: 600)
        XCTAssertEqual(middle.fraction, 140.0 / 600, accuracy: 1e-9)
        XCTAssertEqual(middle.overlayFraction, middle.fraction, accuracy: 1e-9)
    }

    func testBrightnessKeyDecoding() {
        XCTAssertEqual(BrightnessKey(data1: 2 << 16 | 0x0A00), BrightnessKey(data1: 2 << 16 | 0x0A01))
        XCTAssertEqual(BrightnessKey(data1: 2 << 16 | 0x0A00)?.direction, 1)
        XCTAssertEqual(BrightnessKey(data1: 3 << 16 | 0x0A00)?.direction, -1)
        XCTAssertEqual(BrightnessKey(data1: 3 << 16 | 0x0B00)?.isDown, false)
        XCTAssertNil(BrightnessKey(data1: 0 << 16 | 0x0A00), "volume up")
    }

    func testRetryBudget() {
        var budget = RetryBudget(limit: 2, window: 10)
        XCTAssertTrue(budget.consume(at: 0))
        XCTAssertTrue(budget.consume(at: 1))
        XCTAssertFalse(budget.consume(at: 9))
        XCTAssertTrue(budget.consume(at: 10))
        var once = RetryBudget(limit: 1, window: .infinity)
        XCTAssertTrue(once.consume(at: 0))
        XCTAssertFalse(once.consume(at: 1e9))
        once.reset()
        XCTAssertTrue(once.consume(at: 1e9))
    }
}

import XCTest
@testable import SteadyOLEDCore

final class GammaMathTests: XCTestCase {
    /// A calibrated-looking baseline: a different curve and a different peak on each channel.
    private var calibrated: GammaTables {
        let v = (0..<1024).map { Double($0) / 1023 }
        return GammaTables(red: v.map { Float(pow($0, 1.1)) },
                           green: v.map { Float(0.95 * pow($0, 0.95)) },
                           blue: v.map { Float(0.80 * $0) })!
    }

    func testTransferFunctionRoundTrips() {
        for i in 0...1000 {
            let v = Double(i) / 1000
            XCTAssertEqual(GammaMath.lightToSignal(GammaMath.signalToLight(v)), v, accuracy: 1e-6)
        }
    }

    func testFullLevelReturnsTheBaselineUntouched() {
        XCTAssertEqual(GammaMath.compose(baseline: calibrated, fraction: 1, shadowDetail: 0.4), calibrated)
    }

    func testWhiteReadsEachBaselineChannelAtTheAttenuatedInput() {
        let baseline = calibrated, white = GammaMath.lightToSignal(0.2)
        for detail in [0, 0.5, 1.0] {
            let dimmed = GammaMath.compose(baseline: baseline, fraction: 0.2, shadowDetail: detail)
            XCTAssertEqual(dimmed.red.last!, Float(pow(white, 1.1)), accuracy: 1e-4)
            XCTAssertEqual(dimmed.green.last!, Float(0.95 * pow(white, 0.95)), accuracy: 1e-4)
            XCTAssertEqual(dimmed.blue.last!, Float(0.80 * white), accuracy: 1e-4)
        }
    }

    func testComposingIsNotTheSameAsCompounding() {
        let baseline = calibrated
        let once = GammaMath.compose(baseline: baseline, fraction: 0.3, shadowDetail: 1)
        // The path taken to a level must not matter.
        for fraction in [0.9, 0.05, 0.6] { _ = GammaMath.compose(baseline: baseline, fraction: fraction, shadowDetail: 1) }
        XCTAssertEqual(GammaMath.compose(baseline: baseline, fraction: 0.3, shadowDetail: 1), once)
        // Feeding the output back in is the bug this guards against, and it is visibly darker.
        let compounded = GammaMath.compose(baseline: once, fraction: 0.3, shadowDetail: 1)
        XCTAssertGreaterThan(GammaMath.maximumDeviation(once, compounded), 0.1)
        XCTAssertEqual(GammaMath.compose(baseline: baseline, fraction: 1, shadowDetail: 1), baseline)
    }

    func testShadowDetailBlendsFromExactLightToLinearSignal() {
        let v = 0.25, fraction = 0.1
        let exact = GammaMath.attenuatedInput(v, fraction: fraction, shadowDetail: 0)
        let linear = GammaMath.attenuatedInput(v, fraction: fraction, shadowDetail: 1)
        XCTAssertEqual(GammaMath.signalToLight(exact), fraction * GammaMath.signalToLight(v), accuracy: 1e-9)
        XCTAssertEqual(linear, GammaMath.lightToSignal(fraction) * v, accuracy: 1e-12)
        XCTAssertGreaterThan(linear, exact)
        XCTAssertEqual(GammaMath.attenuatedInput(v, fraction: fraction, shadowDetail: 0.5), (exact + linear) / 2, accuracy: 1e-12)
        XCTAssertEqual(GammaMath.attenuatedInput(1, fraction: fraction, shadowDetail: 0),
                       GammaMath.attenuatedInput(1, fraction: fraction, shadowDetail: 1), accuracy: 1e-12)
    }

    func testDimmedTablesRiseAndStayBelowTheBaseline() {
        let baseline = calibrated
        for fraction in [0.0023, 0.05, 0.4, 0.95] {
            for detail in [0, 0.5, 1.0] {
                let table = GammaMath.compose(baseline: baseline, fraction: fraction, shadowDetail: detail)
                for (channel, original) in [(table.red, baseline.red), (table.green, baseline.green), (table.blue, baseline.blue)] {
                    XCTAssertEqual(channel.first, original.first)
                    XCTAssertTrue(zip(channel, channel.dropFirst()).allSatisfy { $0 <= $1 })
                    XCTAssertTrue(zip(channel, original).allSatisfy { $0 <= $1 + 1e-6 })
                }
            }
        }
    }

    func testReadbackTolerance() {
        let tables = GammaTables.identity(sampleCount: 1024)!
        func shifted(_ d: Float) -> GammaTables {
            GammaTables(red: tables.red, green: tables.green.map { max(0, $0 - d) }, blue: tables.blue)!
        }
        XCTAssertTrue(GammaMath.matches(tables, shifted(0.001)))
        XCTAssertFalse(GammaMath.matches(tables, shifted(0.02)))
        // An external writer resetting the table is always caught, even near full brightness.
        XCTAssertFalse(GammaMath.matches(tables, GammaMath.compose(baseline: tables, fraction: 0.95, shadowDetail: 1)))
        XCTAssertTrue(GammaMath.matches(tables, GammaTables.identity(sampleCount: 256)!), "length alone is not a conflict")
    }

    func testRejectsMalformedAndUnusableTables() {
        XCTAssertNil(GammaTables(red: [], green: [], blue: []))
        XCTAssertNil(GammaTables(red: [0, 1], green: [0, 1], blue: [0, 0.5, 1]))
        XCTAssertNil(GammaTables(red: [0, .nan], green: [0, 1], blue: [0, 1]))
        XCTAssertNil(GammaTables(red: [0, 1.5], green: [0, 1], blue: [0, 1]))
        let identity = GammaTables.identity(sampleCount: 1024)!
        XCTAssertTrue(identity.isUsableBaseline)
        XCTAssertFalse(GammaMath.compose(baseline: identity, fraction: 0.002, shadowDetail: 1).isUsableBaseline)
    }
}

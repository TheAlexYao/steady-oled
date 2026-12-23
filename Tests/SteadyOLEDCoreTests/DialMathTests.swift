import XCTest
@testable import SteadyOLEDCore

final class DialMathTests: XCTestCase {
    private func level(at degrees: Double, previous: Double? = nil) -> Double? {
        DialMath.level(dx: 80 * cos(degrees * .pi / 180), dy: 80 * sin(degrees * .pi / 180), previous: previous)
    }

    func testAngleRoundTrips() throws {
        for i in 1..<100 {
            let expected = Double(i) / 100
            XCTAssertEqual(try XCTUnwrap(level(at: DialMath.angle(for: expected))), expected, accuracy: 1e-9)
        }
        XCTAssertEqual(try XCTUnwrap(level(at: 270)), 0.5, accuracy: 1e-9)
    }

    func testBottomGapSnapsToTheNearerEnd() {
        for degrees in [46.0, 60, 89] { XCTAssertEqual(level(at: degrees), 1, "\(degrees)") }
        for degrees in [91.0, 120, 134] { XCTAssertEqual(level(at: degrees), 0, "\(degrees)") }
    }

    func testDraggingPastEitherEndDoesNotWrap() {
        var current: Double? = 0.9
        for degrees in stride(from: 380.0, through: 520, by: 5) {       // past full, across the gap, up the far side
            current = level(at: degrees, previous: current)
            if degrees > 405 { XCTAssertEqual(current, 1, "\(degrees)") }
        }
        current = 0.1
        for degrees in stride(from: 160.0, through: 20, by: -5) {       // past minimum, the other way
            current = level(at: degrees, previous: current)
            if degrees < 135 { XCTAssertEqual(current, 0, "\(degrees)") }
        }
    }

    func testDragComesBackFromAnEnd() throws {
        XCTAssertEqual(try XCTUnwrap(level(at: DialMath.angle(for: 0.8), previous: 1)), 0.8, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(level(at: DialMath.angle(for: 0.2), previous: 0)), 0.2, accuracy: 1e-9)
    }

    func testANewClickMayJumpAnywhere() throws {
        XCTAssertEqual(try XCTUnwrap(level(at: DialMath.angle(for: 0.05))), 0.05, accuracy: 1e-9)
    }

    func testDeadCentreIsIgnored() {
        XCTAssertNil(DialMath.level(dx: 5, dy: 5))
    }
}

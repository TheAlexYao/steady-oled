import XCTest
@testable import SteadyOLEDCore

final class MeshMathTests: XCTestCase {
    func testPicksTheSparsestMeshThatLetsEnoughThrough() {
        XCTAssertNil(MeshMath.step(for: 0.9))
        XCTAssertEqual(MeshMath.step(for: 0.75), 0)
        XCTAssertEqual(MeshMath.step(for: 0.6), 0)
        XCTAssertEqual(MeshMath.step(for: 0.5), 1)
        XCTAssertEqual(MeshMath.step(for: 0.26), 1)
        XCTAssertEqual(MeshMath.step(for: 0.2), 2)
        XCTAssertEqual(MeshMath.step(for: 0.125), 3)
        XCTAssertEqual(MeshMath.step(for: 0.001), 3)
    }

    func testMeshAndResidualMultiplyToTheTarget() throws {
        for fraction in stride(from: 0.01, through: 0.75, by: 0.01) {
            let step = try XCTUnwrap(MeshMath.step(for: fraction))
            let residual = MeshMath.residualFraction(for: fraction, step: step)
            XCTAssertLessThanOrEqual(residual, 1)
            XCTAssertEqual(residual * MeshMath.densities[step], fraction, accuracy: 1e-9)
        }
    }

    func testPatternDensityIsExactAndEveryPixelGetsATurn() {
        for (step, density) in MeshMath.densities.enumerated() {
            var turns = [Int](repeating: 0, count: 64)
            for phase in 0..<MeshMath.phaseCount {
                var lit = 0
                for y in 0..<8 {
                    for x in 0..<8 where MeshMath.isLit(step: step, x: x, y: y, phase: phase) {
                        lit += 1
                        turns[y * 8 + x] += 1
                    }
                }
                XCTAssertEqual(Double(lit) / 64, density, "step \(step) phase \(phase)")
            }
            XCTAssertEqual(Set(turns), [Int(density * 8)], "step \(step) shares the load evenly")
        }
    }

    func testMaskMatchesThePattern() {
        let size = PixelSize(width: 10, height: 7)      // not a multiple of the tile
        for step in 0..<4 {
            for phase in 0..<8 {
                let mask = MeshMath.maskRGBA(step: step, phase: phase, size: size)
                XCTAssertEqual(mask.count, 10 * 7 * 4)
                for y in 0..<7 {
                    for x in 0..<10 {
                        let pixel = Array(mask[(y * 10 + x) * 4..<(y * 10 + x) * 4 + 4])
                        XCTAssertEqual(pixel, [0, 0, 0, MeshMath.isLit(step: step, x: x, y: y, phase: phase) ? 0 : 255])
                    }
                }
            }
        }
    }

    func testNativeResolutionFailsClosed() {
        let panel = PixelSize(width: 3024, height: 1986)
        func size(_ w: Double, _ h: Double, _ scale: Double, _ panel: PixelSize?) -> PixelSize? {
            MeshMath.nativeSize(frameWidth: w, frameHeight: h, backingScale: scale, panel: panel)
        }
        XCTAssertEqual(size(1512, 993, 2, panel), panel)
        XCTAssertNil(size(1512, 993, 2, nil), "unknown panel size")
        XCTAssertNil(size(1512, 993, 2, PixelSize(width: 0, height: 0)))
        XCTAssertNil(size(1800, 1182, 2, panel), "scaled, more space")
        XCTAssertNil(size(1512, 982, 2, panel), "same width, different height")
        XCTAssertNil(size(1512, 993, 1, panel))
        XCTAssertNil(size(1512, 993, 0, panel))
        XCTAssertNil(size(1511.9, 993, 2, panel), "fractional frame")
    }
}

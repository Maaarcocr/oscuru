import XCTest

@testable import OscuruCore

final class SkyMatteTests: XCTestCase {
    func testTheSkyIsWhatIsFarAndReachesTheTop() throws {
        // 40 × 30: sky above row 12, a hill below; a far patch inside the hill (a valley seen
        // through a gap) does not reach the top.
        let (width, height) = (40, 30)
        var depth = [Float](repeating: 0, count: width * height)
        var luma = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                let valley = (25..<28).contains(y) && (5..<12).contains(x)
                depth[index] = y < 12 || valley ? 0.001 : 0.4 + Float(y) / 60
                luma[index] = y < 12 ? 0.8 : 0.3
            }
        }
        let sky = try XCTUnwrap(SkyMatte.estimate(inverseDepth: depth, luma: luma, width: width, height: height))
        XCTAssertGreaterThan(sky[5 * width + 20], 0.95)
        XCTAssertLessThan(sky[20 * width + 20], 0.05)
        XCTAssertLessThan(sky[26 * width + 8], 0.05)
    }

    func testAPictureWithNothingFarHasNoSky() {
        let (width, height) = (20, 20)
        let depth = (0..<(width * height)).map { Float(0.3 + Double($0 % width) / 40) }
        XCTAssertNil(SkyMatte.estimate(inverseDepth: depth, luma: [Float](repeating: 0.5, count: width * height), width: width, height: height))
    }
}

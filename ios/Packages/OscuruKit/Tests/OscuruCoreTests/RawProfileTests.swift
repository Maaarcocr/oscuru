import Foundation
import XCTest

@testable import OscuruCore

/// A fit can agree with the reference photos on average and still turn tiny changes in the
/// colour of a grey wall into bands of light. Check the spaces between the measured colours.
final class RawProfileTests: XCTestCase {
    private let profile = FittedModelParameters.fitted.profile

    private func mapped(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        FittedModel.hueSatMap(FittedModel.hueSatMap(rgb, profile.standard), profile.colorLook)
    }

    func testEveryHueConvergesToTheSameGrey() {
        for map in [profile.standard, profile.colorLook] {
            for h in 0..<map.hueNodes {
                // Zero log gain fixes the whole neutral edge under bilinear interpolation.
                XCTAssertEqual(map.map[2][h * map.satNodes], 0, "hue node \(h)")
            }
        }
        for value in [0.0, 1e-8, 0.001, 0.18, 1, 4, 16] {
            let grey = SIMD3<Double>(repeating: value)
            XCTAssertEqual(mapped(grey), grey)
            for saturation in [1e-7, 0.0001, 0.01] {
                var worst = 0.0
                for hue in 0..<360 {
                    let out = mapped(FittedModel.rgb(Double(hue), saturation, value))
                    for c in 0..<3 {
                        guard out[c].isFinite else { return XCTFail("Non-finite channel at \(hue)°, \(saturation), \(value)") }
                        worst = max(worst, abs(out[c] - value))
                    }
                }
                // A fixed error tolerance would miss the discontinuity as saturation tends to zero.
                XCTAssertLessThanOrEqual(worst, 2 * saturation * value, "value \(value), saturation \(saturation)")
            }
        }
    }

    func testBrightColouredLightsKeepTheirColourAndHighlightHeadroom() {
        // The colour matrix can put channels just outside the gamut. Check both sides of
        // that boundary and keep scene light above 1 available to the later tone curve.
        for hue in 0..<360 {
            let light = FittedModel.rgb(Double(hue), 1, 4)
            let peak = FittedModel.hsv(mapped(light))
            guard (0.8...0.98).contains(peak.s), peak.v > 3 else {
                return XCTFail("Clipped or washed out light at \(hue)°: \(peak)")
            }
            for saturation in [0.99999, 1.00001] {
                let edge = mapped(FittedModel.rgb(Double(hue), saturation, 4))
                let centre = mapped(light)
                for c in 0..<3 where !(abs(edge[c] - centre[c]) < 0.0002) {
                    return XCTFail("Gamut boundary at \(hue)°, \(centre) → \(edge)")
                }
            }
        }
    }

    func testSaturationAndHueRampsDoNotFoldOrBlowOut() {
        // Walk both axes through the cell boundaries, including the red seam at 360 degrees.
        // Check the two maps together, before the display curve could hide clipping.
        var previousRow = [Double](repeating: 0, count: 361)
        for step in 1...96 {
            let saturation = Double(step) / 96
            var previous: (h: Double, s: Double, v: Double)?
            for hue in 0...360 {
                let out = FittedModel.hsv(mapped(FittedModel.rgb(Double(hue), saturation, 1)))
                let ds = (out.s - previousRow[hue]) * 96
                guard (0.25...2).contains(ds), (0.8...1.25).contains(out.v) else {
                    return XCTFail("At \(hue)°, saturation \(saturation), slope \(ds), value \(out.v)")
                }
                if let p = previous {
                    let dh = (out.h - p.h + 360).truncatingRemainder(dividingBy: 360)
                    guard (0.5...1.5).contains(dh), abs(out.v - p.v) <= 0.01 else {
                        return XCTFail("At \(hue)°, saturation \(saturation), \(p) → \(out)")
                    }
                }
                previous = out
                previousRow[hue] = out.s
            }
        }
    }

    func testLightOnANearlyNeutralWallStaysOrderedAfterEditing() throws {
        // A smooth light gradient with a different weak colour cast in each strip. The RAW
        // profile runs before the monochrome mixer, so the defect was visible in B&W too.
        let wall = ReferenceImage(width: 128, height: 16) { x, y in
            let value = 0.12 + Double(x) * 0.001
            let p = FittedModel.rgb(Double((x / 4 * 137 + y * 23) % 360), 0.0001, value)
            return [p.x, p.y, p.z]
        }
        for monochrome in [false, true] {
            var state = EditingState()
            try state.set(["Exposure2012": -0.88, "Highlights2012": -11, "Blacks2012": -14, "Whites2012": -3])
            if monochrome { try state.set(["ConvertToGrayscale": true, "GrayMixerOrange": 6, "GrayMixerBlue": -8]) }
            let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 8, camera: "Apple")
            let image = ReferenceRenderer.render(plan, developed: wall, width: wall.width, height: wall.height)
            for y in 0..<wall.height {
                for x in 1..<wall.width {
                    for c in 0..<3 where !(image[x, y][c] > image[x - 1, y][c]) {
                        return XCTFail("Light reversed at (\(x), \(y)), channel \(c), monochrome \(monochrome)")
                    }
                }
            }
        }
    }
}

import Foundation
import XCTest

@testable import OscuruCore

/// A fit can agree with the reference photos on average and still turn tiny changes in the
/// colour of a grey wall into bands of light. Check the spaces between the measured colours.
final class RawProfileTests: XCTestCase {
    private var profile = FittedModelParameters.fitted.profile

    /// Four greys and six half-saturated patches of a synthetic 2366 K Bayer DNG.
    /// Input is scene-linear ProPhoto after camera conversion. Expected values are
    /// centre samples from Lightroom Classic 16.0.1, Adobe Color, process 15.4,
    /// 16-bit ProPhoto TIFF decoded to linear light, with sharpening and NR off.
    func testWarmChartAgainstLightroom() {
        let patches: [([Double], [Double])] = [
            ([0.012, 0.01199, 0.01199], [0.00573, 0.00573, 0.00573]),
            ([0.09, 0.09, 0.09001], [0.17073, 0.17033, 0.17031]),
            ([0.27999, 0.28001, 0.28], [0.59742, 0.59686, 0.59683]),
            ([0.67, 0.67, 0.67004], [0.93563, 0.93541, 0.93530]),
            ([0.28, 0.14, 0.13998], [0.55681, 0.29715, 0.25665]),
            ([0.28, 0.27999, 0.14003], [0.61468, 0.59557, 0.29584]),
            ([0.14, 0.28, 0.14], [0.34890, 0.60592, 0.32308]),
            ([0.13999, 0.28001, 0.27997], [0.32661, 0.59573, 0.60956]),
            ([0.14001, 0.13999, 0.28002], [0.25578, 0.27309, 0.57050]),
            ([0.27999, 0.14, 0.27996], [0.54463, 0.26442, 0.56064]),
        ]
        let defaults = PhotoDefaults(temperature: 2366, tint: -9)
        let plan = RenderPlan(state: EditingState(defaults: defaults), defaults: defaults, aspect: Double(patches.count), camera: "Apple")
        let input = ReferenceImage(width: patches.count, height: 1) { x, _ in patches[x].0 }
        let output = ReferenceRenderer.renderLinear(plan, developed: input, width: patches.count, height: 1)
        var error = 0.0
        for (x, patch) in patches.enumerated() {
            for (value, target) in zip(output[x, 0], patch.1) {
                XCTAssertEqual(value, target, accuracy: 0.045, "patch \(x)")
                error += abs(value - target)
            }
        }
        XCTAssertLessThan(error / Double(3 * patches.count), 0.012)
    }

    /// Three brighter patches on one ray of the same 2366 K Lightroom chart.
    /// Pin the hue separately from brightness. The green channel catches up to red
    /// in the shoulder, even though the input hue is constant.
    func testWarmHighlightHueAgainstLightroom() {
        let samples: [([Double], [Double])] = [
            ([0.45000, 0.14062, 0.11251], [0.65484, 0.26346, 0.14032]),
            ([0.67000, 0.20938, 0.16750], [0.73879, 0.40825, 0.24450]),
            ([0.90001, 0.28126, 0.22501], [0.80010, 0.56590, 0.36201]),
        ]
        let defaults = PhotoDefaults(temperature: 2366, tint: -9)
        let plan = RenderPlan(state: EditingState(defaults: defaults), defaults: defaults, aspect: 3, camera: "Apple")
        let input = ReferenceImage(width: 3, height: 1) { x, _ in samples[x].0 }
        let output = ReferenceRenderer.renderLinear(plan, developed: input, width: 3, height: 1)
        func hue(_ p: [Double]) -> Double { FittedModel.hsv(.init(p[0], p[1], p[2])).h }
        var error = 0.0
        for i in samples.indices {
            if i > 0 { XCTAssertGreaterThan(hue(output[i, 0]), hue(output[i - 1, 0])) }
            error += abs(hue(output[i, 0]) - hue(samples[i].1))
        }
        XCTAssertLessThan(error / Double(samples.count), 4)
    }

    func testMiddleChannelStaysOrderedAndNeutralThroughTheShoulder() {
        let curve = { (x: Double) in x / (1 + x) }
        for n in 0...200 {
            let level = Double(n) / 100
            let grey = [Double](repeating: level, count: 3)
            XCTAssertEqual(ReferenceRenderer.rgbTone(grey, curve, shoulder: 0.8), grey.map(curve))
            for order in [[0, 1, 2], [1, 2, 0], [2, 0, 1], [1, 0, 2], [0, 2, 1], [2, 1, 0]] {
                let p = order.map { [0.1, 0.35, 1.0][$0] * level }
                let out = ReferenceRenderer.rgbTone(p, curve, shoulder: 0.8)
                XCTAssertEqual(out.min(), curve(level * 0.1))
                XCTAssertEqual(out.max(), curve(level))
                if level <= 0.1 { XCTAssertEqual(out, ReferenceRenderer.rgbTone(p, curve)) }
            }
        }
    }

    func testWarmLightAndIntermediateIlluminantsRespectTheSameColourBounds() {
        for temperature in [2350.0, 3200] {
            profile.colorLook = FittedModel.colorLook(make: "Apple", kelvin: temperature)
            checkNeutralAxis()
            checkBrightLights()
            checkRamps()
        }
    }

    private func mapped(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        FittedModel.hueSatMap(FittedModel.hueSatMap(rgb, profile.standard), profile.colorLook)
    }

    func testEveryHueConvergesToTheSameGrey() {
        checkNeutralAxis()
    }

    private func checkNeutralAxis() {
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
        checkBrightLights()
    }

    private func checkBrightLights() {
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
        checkRamps()
    }

    private func checkRamps() {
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

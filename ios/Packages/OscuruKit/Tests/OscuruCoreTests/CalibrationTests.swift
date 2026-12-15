import Foundation
import XCTest

@testable import OscuruCore

final class CalibrationTests: XCTestCase {
    private func saturation(of color: RGB) -> Double { max(color.0, color.1, color.2) - min(color.0, color.1, color.2) }

    // MARK: State

    func testZeroCalibrationIsTheUntouchedState() throws {
        XCTAssertEqual(try edited { try $0.set(["RedHue": 20]); try $0.set(["RedHue": 0]) }, EditingState())
    }

    func testCalibrationIsChecked() throws {
        assertStateError(try edited { try $0.set(["RedHue": 101]) }, "set.RedHue must be between -100 and 100, got 101")
        assertStateError(try edited { try $0.set(["yellowHue": 10]) }, contains: "set has no setting \"yellowHue\"")
    }

    func testCalibrationRoundTripsAndOldDocumentsOpen() throws {
        let state = try edited { try $0.set(["BlueSaturation": 35, "ShadowTint": -10]) }
        XCTAssertEqual(try EditingState(json: state.json), state)
        let decoded = try JSONDecoder().decode(EditingState.self, from: try JSONEncoder().encode(state))
        XCTAssertEqual(decoded, state)

        // A document saved before Oscuru used Camera Raw's names opens with them.
        let old: JSONValue = ["global": ["contrast": 10], "calibration": ["blueSaturation": 35, "shadowTint": -10]]
        XCTAssertEqual(try EditingState(json: old), try edited { try $0.set(["Contrast2012": 10, "BlueSaturation": 35, "ShadowTint": -10]) })
    }

    func testResetAndChanges() throws {
        var state = try edited { try $0.set(["RedHue": 10]); try $0.set(["Contrast2012": 10]) }
        XCTAssertEqual(state.changes(from: EditingState()).map(\.path), ["develop.Contrast2012", "develop.RedHue"])
        try state.reset(section: "calibration", defaults: PhotoDefaults())
        XCTAssertEqual(state.value("RedHue"), 0)
        try state.reset(section: "light", defaults: PhotoDefaults())
        XCTAssertEqual(state, EditingState())
    }

    // MARK: Calibration

    private func multiply(_ matrix: [Double], _ rgb: [Double]) -> [Double] {
        (0..<3).map { row in (0..<3).reduce(0) { $0 + matrix[row * 3 + $1] * rgb[$1] } }
    }

    func testCalibrationKeepsGreysAndEachPrimarysLuma() throws {
        let settings: [String: Double] = ["redHue": 40, "redSaturation": -30, "greenHue": -70, "greenSaturation": 55, "blueHue": 25, "blueSaturation": 80]
        let matrix = try XCTUnwrap(ColorPipeline.calibrationMatrix(try settingsDevelop(settings)))
        for grey in [0.0, 0.18, 1, 4] {
            let out = multiply(matrix, [grey, grey, grey])
            for value in out { XCTAssertEqual(value, grey, accuracy: 1e-12) }
        }
        let luma = ColorPipeline.linearLuma
        for index in 0..<3 {
            var primary = [0.0, 0.0, 0.0]
            primary[index] = 1
            let out = multiply(matrix, primary)
            XCTAssertEqual(zip(out, luma).map { $0 * $1 }.reduce(0, +), luma[index], accuracy: 1e-12)
        }
    }

    func testProcessedExposureOnLightroomColourRamps() throws {
        // Paired samples from unedited and edited ProPhoto TIFF exports of
        // a synthetic chart, decoded at gamma 1.8. Include clipping of either
        // extreme, a deep shadow and a mixed calibration before exposure.
        let warm = [0.91446382, 0.53297100, 0.01142906]
        let blue = [0.00904862, 0.02931118, 0.16068775]
        let green = [0.19984759, 0.65259862, 0.29358717]
        let mixed: JSONValue = ["GreenHue": -23, "RedSaturation": 40, "BlueSaturation": -100]
        let cases: [(JSONValue, Double, [Double], [Double])] = [
            ([:], -2, warm, [0.3272165, 0.1889851, 0]),
            ([:], -1, blue, [0.0038760, 0.0117777, 0.0630387]),
            ([:], 0.5, green, [0.3117028, 0.7841243, 0.4095204]),
            ([:], 1, warm, [1, 0.5999163, 0.0529660]),
            ([:], 3, blue, [0.2410308, 0.3238806, 0.8609621]),
            (["RedSaturation": -100], -1, warm, [0.6766719, 0.5016020, 0.2622849]),
            (["BlueHue": 100], 1, green, [0.4981912, 0.9032498, 0.5452850]),
            (mixed, 0, warm, [0.6744569, 0.3292086, 0]),
            (mixed, 1, green, [0.5177444, 0.8233279, 0.5411804]),
        ]
        for (settings, ev, input, target) in cases {
            let state = try edited { try $0.set(settings) }
            let response = try XCTUnwrap(RenderPlan.RenderedExposure(state.develop, ev: ev))
            for (value, wanted) in zip(response.apply(input), target) {
                XCTAssertEqual(value, wanted, accuracy: 0.0005, "Exposure \(ev) at \(input)")
            }
        }
    }

    func testExposureIsMonotoneAcrossTheProcessedPhotoRange() throws {
        let neutral = EditingState().develop
        XCTAssertNil(RenderPlan.RenderedExposure(neutral, ev: 0))
        for ev in [-5.0, -1.01, -1, -0.01, 0.01, 1, 2, 2.01, 3, 4, 5] {
            let response = try XCTUnwrap(RenderPlan.RenderedExposure(neutral, ev: ev))
            var previous = 0.0
            for i in 0...4096 {
                let rgb = response.apply([Double](repeating: Double(i) / 4096, count: 3))
                guard rgb[0] == rgb[1], rgb[0] == rgb[2], rgb[0] >= previous, rgb[0] <= 1 else {
                    return XCTFail("Grey ramp reversed or changed colour at \(ev) EV, sample \(i)")
                }
                previous = rgb[0]
            }
        }
    }

    func testOnlyProcessedPhotosUndoTheDisplayCurve() throws {
        let state = try edited { try $0.set(["RedHue": 60, "Exposure2012": 1]) }
        for camera in [nil, "", "Apple"] as [String?] {
            let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, camera: camera)
            let steps = plan.stages.compactMap { stage -> RenderPlan.Exposure? in
                if case .exposure(let step) = stage { return step }
                return nil
            }
            XCTAssertEqual(steps.count, 1)
            let step = try XCTUnwrap(steps.first)
            XCTAssertEqual(step.rendered != nil, camera == nil)
            XCTAssertEqual(plan.raw.redHue, camera == nil ? 0 : 60)
            if camera == nil { XCTAssertEqual(step.gain, 1) }
            let roundTrip = try JSONDecoder().decode(RenderPlan.Exposure.self, from: JSONEncoder().encode(step))
            XCTAssertEqual(step, roundTrip)
        }
        let old = try JSONDecoder().decode(RenderPlan.Exposure.self, from: Data(#"{"gain":2,"local":[]}"#.utf8))
        XCTAssertEqual(old, .init(gain: 2))
    }

    func testCalibrationMovesColoursTheWayItsNamesSay() throws {
        func through(_ settings: [String: Double], _ rgb: [Double]) throws -> [Double] {
            multiply(try XCTUnwrap(ColorPipeline.calibrationMatrix(try settingsDevelop(settings))), rgb)
        }
        // Red hue positive: a red gains green over blue (toward orange); negative the other way.
        let red = [0.6, 0.1, 0.1]
        let warmer = try through(["redHue": 50], red)
        let cooler = try through(["redHue": -50], red)
        XCTAssertGreaterThan(warmer[1], warmer[2])
        XCTAssertLessThan(cooler[1], cooler[2])
        // Blue saturation: a sky becomes more or less colourful.
        let sky = [0.1, 0.2, 0.6]
        func spread(_ rgb: [Double]) -> Double { rgb.max()! - rgb.min()! }
        XCTAssertGreaterThan(spread(try through(["blueSaturation": 60], sky)), spread(sky))
        XCTAssertLessThan(spread(try through(["blueSaturation": -60], sky)), spread(sky))
        // Green hue positive: foliage toward cyan.
        let leaf = try through(["greenHue": 60], [0.2, 0.5, 0.1])
        XCTAssertGreaterThan(leaf[2], 0.1)
    }

    // MARK: Styles

    func testAStyleCarriesCalibration() throws {
        let source = try edited { try $0.set(["RedHue": 12]) }
        let look = Look(state: source, defaults: PhotoDefaults())
        let applied = look.applied(to: EditingState(), defaults: PhotoDefaults())
        XCTAssertEqual(applied.value("RedHue"), 12)
        let style = Style(id: "1", name: "Soft", createdAt: Date(timeIntervalSince1970: 0), look: look)
        XCTAssertEqual(style.json["look"]?["settings"]?["RedHue"], 12)
    }
}

extension CalibrationTests {
    func testCalibrationReachesStageOneAndShadowTintTheProfile() throws {
        let untouched = RenderPlan(state: EditingState(), defaults: PhotoDefaults(), aspect: 1, camera: "")
        XCTAssertEqual([untouched.raw.redHue, untouched.raw.blueSaturation], [0, 0])
        var state = EditingState()
        try state.set(["BlueSaturation": 30, "ShadowTint": 50])
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, camera: "")
        XCTAssertEqual(plan.raw.blueSaturation, 30)
        let profile = plan.stages.lazy.compactMap { stage -> RenderPlan.Profile? in
            if case .profile(let profile) = stage { return profile }
            return nil
        }.first
        XCTAssertEqual(profile?.shadowTint, 0.5)
    }
}

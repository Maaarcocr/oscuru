import XCTest

@testable import OscuruCore

/// `PointModel` is `point` with the settings worked out once: it must give the same numbers.
final class FittedPointTests: XCTestCase {
    func testGreenHueKeepsBrightSaturatedColourThroughThePointCube() {
        // A public linear ProPhoto ramp sample. The previous fit mapped this green to black.
        let input = SIMD3(0.3880406, 0.96480584, 0.07950742)
        let expected = SIMD3(0.10443858, 0.9945933, 0.652046)
        let model = FittedModel.PointModel(FittedSettings(["HueAdjustmentGreen": 100]))
        let direct = model.apply(input)
        let cube = RenderPlan.displayCube { model.apply($0) }
        let sampled = ReferenceRenderer.lookup(cube, [input.x, input.y, input.z])
        for c in 0..<3 {
            XCTAssertEqual(direct[c], expected[c], accuracy: 0.01)
            XCTAssertEqual(sampled[c], expected[c], accuracy: 0.02)
        }
    }

    func testHueResponseScalesWithInputLight() {
        let names = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]
        for (i, name) in names.enumerated() {
            let input = FittedModel.rgb(FittedModelParameters.fitted.hsl.windows.centres[i], 0.91, 0.8)
            for value in [-100.0, -25, 50, 100] {
                let model = FittedModel.PointModel(FittedSettings(["HueAdjustment" + name: value]))
                let bright = model.apply(input)
                let dim = model.apply(input * 0.125)
                for c in 0..<3 {
                    XCTAssertEqual(dim[c], bright[c] * 0.125, accuracy: 1e-10, name)
                }
            }
        }
    }

    func testLuminanceExtremesKeepBrightRedsAndGreensThroughTheCube() {
        // Lightroom 16-bit ProPhoto samples at S ≈ 0.92 and V ≈ 0.93.
        // The old multiplicative polynomial turned both of these points black.
        let cases: [(String, Double, SIMD3<Double>, [Double])] = [
            ("Red", 100, SIMD3(0.9303598, 0.0716069, 0.0716069), [0.9992308, 0.3805874, 0.3805874]),
            ("Green", -100, SIMD3(0.4302439, 0.9303598, 0.0716240), [0.1497155, 0.3585445, 0])
        ]
        for (colour, amount, input, expected) in cases {
            let model = FittedModel.PointModel(FittedSettings(["LuminanceAdjustment" + colour: amount]))
            let cube = RenderPlan.displayCube { model.apply($0) }
            let direct = model.apply(input)
            let sample = ReferenceRenderer.lookup(cube, [input.x, input.y, input.z])
            for c in 0..<3 {
                XCTAssertEqual(direct[c], expected[c], accuracy: 0.035, colour)
                XCTAssertEqual(sample[c], expected[c], accuracy: 0.05, colour)
            }
        }
    }

    func testHueWindowsMeetEvenAtMachinePrecisionAndAcrossRed() {
        let windows = FittedModelParameters.fitted.hsl.windows
        for (i, centre) in windows.centres.enumerated() {
            for turn in [-360.0, 0, 360] {
                let h = centre + turn
                for value in [h.nextDown, h, h.nextUp] {
                    let weights = FittedModel.windowWeights(value, windows)
                    XCTAssertEqual(weights.sum(), 1, accuracy: 1e-14)
                    XCTAssertEqual(weights[i], 1, accuracy: 1e-12)
                    XCTAssertGreaterThanOrEqual(weights.min(), 0)
                }
            }
        }
        for h in stride(from: -360.0, through: 720, by: 0.125) {
            let weights = FittedModel.windowWeights(h, windows)
            XCTAssertEqual(weights.sum(), 1, accuracy: 1e-14)
            XCTAssertGreaterThanOrEqual(weights.min(), 0)
        }
    }

    func testColourRangesLeaveEveryNeutralCubeNodeAlone() {
        for key in ["HueAdjustmentRed", "LuminanceAdjustmentRed", "SaturationAdjustmentRed"] {
            for amount in [-100.0, 100.0] {
                let settings = FittedSettings([key: amount])
                let model = FittedModel.PointModel(settings)
                let cube = RenderPlan.displayCube { model.apply($0) }
                for i in 0..<cube.size {
                    let grey = Double(i) / Double(cube.size - 1)
                    let index = 3 * (i + cube.size * (i + cube.size * i))
                    for channel in 0..<3 {
                        XCTAssertEqual(cube.values[index + channel], Float(grey), accuracy: 1e-6, "\(key) \(amount), node \(i)")
                    }
                }
            }
        }
    }

    func testShiftingGreenTowardAquaDoesNotSelectItForASecondAdjustment() {
        let green = FittedModel.rgb(93, 0.6, 0.5)
        let shift = FittedSettings(["HueAdjustmentGreen": 100])
        let both = FittedSettings(["HueAdjustmentGreen": 100, "SaturationAdjustmentAqua": -100])
        let shifted = FittedModel.point(shift, green)
        XCTAssertGreaterThan(FittedModel.hsv(shifted).h, 145)
        XCTAssertEqual(FittedModel.point(both, green), shifted)
        XCTAssertEqual(FittedModel.pointByStage(both, green), FittedModel.pointByStage(shift, green))
        XCTAssertNotEqual(FittedModel.point(both, shifted), FittedModel.point(shift, shifted))
    }

    func testThePreparedModelGivesWhatEachStageGives() {
        let colours = (0..<300).map { i -> FittedModel.RGB in
            let t = Double(i)
            return FittedModel.RGB(0.5 + 0.5 * sin(t * 0.37), 0.5 + 0.5 * sin(t * 0.71 + 1), 0.5 + 0.5 * sin(t * 1.13 + 2)) * (i % 7 == 0 ? 0.02 : 1)
        }
        let cases: [(FittedSettings, Bool, String?)] = [
            (FittedSettings(["Saturation": -4, "Vibrance": 22, "HueAdjustmentOrange": -4, "SaturationAdjustmentOrange": -8, "SaturationAdjustmentBlue": 15,
                "LuminanceAdjustmentBlue": -10, "HueAdjustmentRed": 30, "LuminanceAdjustmentGreen": 20, "ParametricShadows": 6, "ParametricHighlights": -8,
                "ParametricShadowSplit": 30, "SplitToningShadowHue": 210, "SplitToningShadowSaturation": 12, "SplitToningHighlightHue": 40,
                "SplitToningHighlightSaturation": 37, "ColorGradeMidtoneHue": 90, "ColorGradeMidtoneSat": 20, "ColorGradeBlending": 70,
                "ColorGradeGlobalLum": -30, "ColorGradeShadowLum": 60], curves: ["ToneCurvePV2012": [0, 10, 128, 140, 255, 245], "ToneCurvePV2012Red": [0, 0, 128, 120, 255, 255]]),
             false, nil),
            (FittedSettings(["Vibrance": -63, "Saturation": 40, "HueAdjustmentAqua": -100, "SaturationAdjustmentPurple": -100]), false, nil),
            (FittedSettings(["ConvertToGrayscale": 1, "GrayMixerBlue": -40, "GrayMixerOrange": 25, "Vibrance": 10]), false, nil),
            (FittedSettings(["ConvertToGrayscale": 1, "GrayMixerRed": 30]), true, nil),
            (FittedSettings(["ConvertToGrayscale": 1]), true, "B&W 11"),
        ]
        for (index, (settings, raw, look)) in cases.enumerated() {
            let model = FittedModel.PointModel(settings, raw: raw, look: look, lookAmount: 1.2)
            for colour in colours {
                let fast = model.apply(colour)
                let slow = FittedModel.pointByStage(settings, colour, raw: raw, look: look, lookAmount: 1.2)
                for c in 0..<3 { XCTAssertEqual(fast[c], slow[c], accuracy: 1e-12, "case \(index), \(colour)") }
            }
        }
    }
}

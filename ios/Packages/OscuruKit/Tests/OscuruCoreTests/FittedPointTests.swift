import XCTest

@testable import OscuruCore

/// `PointModel` is `point` with the settings worked out once: it must give the same numbers.
final class FittedPointTests: XCTestCase {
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

import Foundation
import XCTest

@testable import OscuruCore

final class EditingStateTests: XCTestCase {

    /// A state with something changed in every section.
    private func richState() throws -> EditingState {
        try edited(EditingState(defaults: PhotoDefaults(temperature: 4800, tint: -3, sharpening: 40))) { state in
            try state.set(["Contrast2012": 12, "Vibrance": 15, "Exposure2012": -0.35])
            try state.set(["ToneCurvePV2012": [[0, 7.65], [127.5, 127.5], [255, 249.9]]])
            try state.set(["ToneCurvePV2012Blue": [[0, 25.5], [255, 255]]])
            try state.set(["SaturationAdjustmentOrange": 5, "LuminanceAdjustmentOrange": 8])
            try state.set(["SplitToningHighlightHue": 42, "SplitToningHighlightSaturation": 8])
            try state.set(["SplitToningBalance": -25])
            try state.set(["LuminanceSmoothing": 25])
            try state.setCrop(["angle": 2.5, "y": 0.1, "height": 0.8, "rotation": 90, "flipHorizontal": true])
        }
    }

    // MARK: Settings

    func testSettingsAreCameraRawsOwnNamesAndRanges() {
        let names = DevelopSpecs.global.map(\.name)
        XCTAssertEqual(Set(names).count, names.count, "no name twice")
        for name in ["Exposure2012", "Contrast2012", "Highlights2012", "Shadows2012", "Whites2012", "Blacks2012", "Texture", "Clarity2012", "Dehaze", "Vibrance", "Saturation",
            "Temperature", "Tint", "ParametricShadows", "HueAdjustmentAqua", "SaturationAdjustmentMagenta", "LuminanceAdjustmentOrange", "GrayMixerBlue",
            "SplitToningShadowHue", "ColorGradeMidtoneSat", "ColorGradeGlobalLum", "ColorGradeBlending", "SplitToningBalance", "RedHue", "ShadowTint",
            "Sharpness", "LuminanceSmoothing", "ColorNoiseReduction", "PostCropVignetteAmount", "GrainAmount", "GrainFrequency"]
        {
            XCTAssertNotNil(DevelopSpecs.spec(named: name), name)
        }
        XCTAssertEqual(DevelopSpecs.spec(named: "Exposure2012").map { [$0.min, $0.max] }, [-5, 5])
        XCTAssertEqual(DevelopSpecs.spec(named: "Sharpness").map { [$0.min, $0.max] }, [0, 150])
        XCTAssertEqual(DevelopSpecs.spec(named: "ColorGradeBlending")?.defaultValue, 50)
        XCTAssertEqual(DevelopSpecs.spec(named: "ParametricMidtoneSplit")?.defaultValue, 50)
    }

    func testEverySpecHasADefaultInsideItsRangeAndADescription() {
        for spec in DevelopSpecs.global + DevelopSpecs.localAdjustments {
            XCTAssertLessThanOrEqual(spec.min, spec.defaultValue, spec.name)
            XCTAssertLessThanOrEqual(spec.defaultValue, spec.max, spec.name)
            XCTAssertFalse(spec.description.isEmpty, spec.name)
        }
    }

    func testEverySettingBelongsToExactlyOneResetSection() {
        let all = DevelopSpecs.global.map(\.name) + DevelopSpecs.curves + [DevelopSpecs.grayscale]
        let sectioned = DevelopSpecs.sections.values.flatMap { $0 }
        XCTAssertEqual(sectioned.sorted(), all.sorted())
    }

    func testAnUntouchedStateHasEverySettingAtItsDefault() {
        let state = EditingState()
        for spec in DevelopSpecs.global { XCTAssertEqual(state.value(spec.name), spec.defaultValue, spec.name) }
        for curve in DevelopSpecs.curves { XCTAssertEqual(state.develop.curve(curve), [[0, 0], [255, 255]]) }
        XCTAssertFalse(state.develop.convertToGrayscale)
        XCTAssertEqual(state.local, [])
        XCTAssertEqual(state.crop, Crop())
        XCTAssertNil(state.frames)
    }

    func testStartsFromThePhoto() {
        let state = EditingState(defaults: PhotoDefaults(temperature: 4321.4, tint: -7.6, sharpening: 40, noiseReduction: 20, colorNoiseReduction: 25))
        XCTAssertEqual(state.value("Temperature"), 4321)
        XCTAssertEqual(state.value("Tint"), -8)
        XCTAssertEqual(state.value("Sharpness"), 40)
        XCTAssertEqual(state.value("LuminanceSmoothing"), 20)
        XCTAssertEqual(state.value("ColorNoiseReduction"), 25)
        let wild = EditingState(defaults: PhotoDefaults(temperature: 90000, tint: .nan))
        XCTAssertEqual(wild.value("Temperature"), 50000, "clamped to the range")
        XCTAssertEqual(wild.value("Tint"), 0, "not finite: the generic default")
        XCTAssertEqual(EditingState().value("NoSuchSetting"), 0)
    }

    func testSetChangesOnlyTheSettingsGiven() throws {
        var state = EditingState()
        try state.set(["Contrast2012": 20, "HueAdjustmentRed": -10, "ConvertToGrayscale": true])
        try state.set(["Contrast2012": 30])
        XCTAssertEqual(state.value("Contrast2012"), 30)
        XCTAssertEqual(state.value("HueAdjustmentRed"), -10)
        XCTAssertTrue(state.develop.convertToGrayscale)
        for spec in DevelopSpecs.global where !spec.name.hasSuffix("Split") {
            try state.set(.object([spec.name: .number(spec.min)]))
            try state.set(.object([spec.name: .number(spec.max)]))
        }
    }

    func testSetRejectsBadValuesNamingTheSettingAndChangesNothing() {
        var state = try! develop(["Contrast2012": 10])
        let before = state
        assertStateError(try state.set(["Contrast2012": 101]), "set.Contrast2012 must be between -100 and 100, got 101")
        assertStateError(try state.set(["Exposure2012": .number(.infinity)]), contains: "set.Exposure2012 must be a finite number")
        assertStateError(try state.set(["Contrast2012": "high"]), contains: "set.Contrast2012 must be a finite number")
        assertStateError(try state.set(["contrast": 10]), "set has no setting \"contrast\". Did you mean Contrast2012, LuminanceNoiseReductionContrast?")
        assertStateError(try state.set(["SharpenRadius": 0.4]), contains: "set.SharpenRadius must be between 0.5 and 3")
        assertStateError(try state.set(["ConvertToGrayscale": 1]), "set.ConvertToGrayscale must be true or false, got 1")
        assertStateError(try state.set([1, 2]), contains: "set must be an object")
        assertStateError(try state.set(["Vibrance": 10, "Saturation": 300]), contains: "set.Saturation must be between")
        assertStateError(try state.set(["ParametricShadowSplit": 60, "ParametricMidtoneSplit": 55]), contains: "the parametric splits must rise")
        XCTAssertEqual(state, before)
    }

    func testCurvesAreSortedPointListsFromZeroTo255() throws {
        var state = EditingState()
        try state.set(["ToneCurvePV2012Red": [[255, 240], [0, 10], [128, 140]]])
        XCTAssertEqual(state.develop.curve("ToneCurvePV2012Red"), [[0, 10], [128, 140], [255, 240]])
        XCTAssertFalse(state.develop.isIdentityCurve("ToneCurvePV2012Red"))
        XCTAssertTrue(state.develop.isIdentityCurve("ToneCurvePV2012"))
        assertStateError(try state.set(["ToneCurvePV2012": [[0, 0]]]), "set.ToneCurvePV2012 needs at least 2 points, got 1")
        assertStateError(try state.set(["ToneCurvePV2012": [[0, 0], [255, 300]]]), "set.ToneCurvePV2012[1][1] must be between 0 and 255, got 300")
        assertStateError(try state.set(["ToneCurvePV2012": [[0, 0], [0.5, 10], [255, 255]]]), contains: "almost) the same input")
        assertStateError(try state.set(["ToneCurvePV2012": [0, 255]]), contains: "must be an [input, output] pair")
        assertStateError(try state.set(["ToneCurvePV2012": "s"]), contains: "must be an array of [input, output] points")
    }

    // MARK: Crop

    func testSetCropMergesWithTheCurrentCrop() throws {
        var state = EditingState()
        try state.setCrop(["x": 0.1, "width": 0.8, "rotation": 90, "flipHorizontal": true])
        XCTAssertEqual(state.crop.x, 0.1)
        XCTAssertEqual(state.crop.y, 0)
        XCTAssertEqual(state.crop.width, 0.8)
        XCTAssertEqual(state.crop.height, 1)
        XCTAssertEqual(state.crop.rotation, 90)
        XCTAssertTrue(state.crop.flipHorizontal)
        XCTAssertFalse(state.crop.flipVertical)

        try state.setCrop(["angle": -3.5, "flipVertical": true, "flipHorizontal": false])
        XCTAssertEqual(state.crop.x, 0.1, "values left out keep their value")
        XCTAssertEqual(state.crop.width, 0.8)
        XCTAssertEqual(state.crop.angle, -3.5)
        XCTAssertEqual(state.crop.rotation, 90)
        XCTAssertFalse(state.crop.flipHorizontal)
        XCTAssertTrue(state.crop.flipVertical)
    }

    func testSetCropAcceptsARectangleThatExactlyFillsTheFrame() throws {
        var state = EditingState()
        try state.setCrop(["x": 0.2, "y": 0.5, "width": 0.8, "height": 0.5])
        XCTAssertEqual(state.crop.x + state.crop.width, 1, accuracy: 1e-9)
        try state.setCrop(["x": 0.95, "y": 0.95, "width": 0.05, "height": 0.05])
        XCTAssertEqual(state.crop.width, 0.05)
        // Sums that miss 1 only by floating-point rounding are accepted.
        try state.setCrop(["x": 0.1, "y": 0.7, "width": 0.9, "height": 0.3])
        try state.setCrop(["x": 0, "y": 0, "width": 1, "height": 1])
        XCTAssertEqual(state.crop, Crop())
    }

    func testSetCropKeepsTheRectangleInsideTheFrame() {
        var state = EditingState()
        assertStateError(
            try state.setCrop(["x": 0.5, "width": 0.8]),
            "crop rectangle leaves the frame: x + width and y + height must be at most 1 (got x 0.5, width 0.8, y 0, height 1)")
        assertStateError(try state.setCrop(["y": 0.3, "height": 0.75]), contains: "crop rectangle leaves the frame", "y 0.3, height 0.75")
        // Moving the corner alone also counts: the current width is still 1.
        assertStateError(try state.setCrop(["x": 0.1]), contains: "crop rectangle leaves the frame")
        XCTAssertEqual(state.crop, Crop())
    }

    func testSetCropChecksTheRectangleAgainstTheCurrentCrop() throws {
        var state = try edited { try $0.setCrop(["x": 0.4, "width": 0.5]) }
        assertStateError(try state.setCrop(["width": 0.7]), contains: "crop rectangle leaves the frame")
        XCTAssertEqual(state.crop.width, 0.5)
        try state.setCrop(["x": 0.3, "width": 0.7])
        XCTAssertEqual(state.crop.width, 0.7)
    }

    func testSetCropRejectsARectangleThatIsTooSmallOrOutsideTheUnitRange() {
        var state = EditingState()
        assertStateError(try state.setCrop(["width": 0.01]), "crop.width must be between 0.05 and 1, got 0.01")
        assertStateError(try state.setCrop(["height": 0]), "crop.height must be between 0.05 and 1, got 0")
        assertStateError(try state.setCrop(["width": 1.2]), "crop.width must be between 0.05 and 1, got 1.2")
        assertStateError(try state.setCrop(["x": -0.1]), "crop.x must be between 0 and 1, got -0.1")
        assertStateError(try state.setCrop(["y": 1.5]), "crop.y must be between 0 and 1, got 1.5")
        assertStateError(try state.setCrop(["x": "left"]), "crop.x must be a finite number, got \"left\"")
        XCTAssertEqual(state.crop, Crop())
    }

    func testSetCropAcceptsOnlyQuarterTurns() throws {
        var state = EditingState()
        for turn in [90, 180, 270, 0] {
            try state.setCrop(["rotation": .number(Double(turn))])
            XCTAssertEqual(state.crop.rotation, turn)
        }
        assertStateError(try state.setCrop(["rotation": 45]), "crop.rotation must be 0, 90, 180 or 270, got 45")
        assertStateError(try state.setCrop(["rotation": 360]), "crop.rotation must be 0, 90, 180 or 270, got 360")
        assertStateError(try state.setCrop(["rotation": -90]), "crop.rotation must be 0, 90, 180 or 270, got -90")
        assertStateError(try state.setCrop(["rotation": "90"]), "crop.rotation must be 0, 90, 180 or 270, got \"90\"")
        assertStateError(try state.setCrop(["rotation": .number(.nan)]), contains: "crop.rotation must be 0, 90, 180 or 270")
    }

    func testSetCropLimitsTheStraightenAngle() throws {
        var state = EditingState()
        try state.setCrop(["angle": 45])
        XCTAssertEqual(state.crop.angle, 45)
        try state.setCrop(["angle": -45])
        XCTAssertEqual(state.crop.angle, -45)
        assertStateError(try state.setCrop(["angle": 50]), "crop.angle must be between -45 and 45, got 50")
        assertStateError(try state.setCrop(["angle": -45.5]), "crop.angle must be between -45 and 45, got -45.5")
    }

    func testSetCropFlipsMustBeBooleans() {
        var state = EditingState()
        assertStateError(try state.setCrop(["flipVertical": "yes"]), "crop.flipVertical must be true or false, got \"yes\"")
        assertStateError(try state.setCrop(["flipHorizontal": 1]), "crop.flipHorizontal must be true or false, got 1")
        assertStateError(try state.setCrop(["flipHorizontal": nil]), "crop.flipHorizontal must be true or false, got null")
    }

    func testSetCropRejectsUnknownSettingsAndValuesThatAreNotObjects() {
        var state = EditingState()
        assertStateError(
            try state.setCrop(["zoom": 2]),
            "crop has no setting \"zoom\". Valid settings: x, y, width, height, angle, rotation, flipHorizontal, flipVertical")
        assertStateError(try state.setCrop("square"), "crop must be an object, got \"square\"")
    }

    func testAFailedCropChangesNothing() {
        var state = EditingState()
        assertStateError(try state.setCrop(["x": 0.2, "width": 0.5, "angle": 10, "rotation": 45]), contains: "crop.rotation")
        assertStateError(try state.setCrop(["angle": 10, "flipVertical": true, "x": 0.5]), contains: "leaves the frame")
        XCTAssertEqual(state.crop, Crop())
    }

    // MARK: Reset

    func testResetPutsOneSectionBackToThePhotoAsOpened() throws {
        let defaults = PhotoDefaults(temperature: 5200, tint: 8, sharpening: 40, noiseReduction: 50, colorNoiseReduction: 50)
        let fresh = EditingState(defaults: defaults)
        let state = try edited(fresh) { state in
            try state.set([
                "Exposure2012": 1, "Contrast2012": 10, "Highlights2012": -20, "Shadows2012": 20, "Whites2012": 5, "Blacks2012": -5,
                "Temperature": 7000, "Tint": -4, "Vibrance": 12, "Saturation": -8,
                "Texture": 15, "Clarity2012": 20, "Dehaze": 25, "PostCropVignetteAmount": -30,
            ])
            try state.set(["ToneCurvePV2012Red": [[0, 25.5], [255, 255]]])
            try state.set(["HueAdjustmentGreen": 10])
            try state.set(["ColorGradeMidtoneHue": 100, "ColorGradeMidtoneSat": 20])
            try state.set(["ColorGradeBlending": 80, "SplitToningBalance": 30])
            try state.set(["Sharpness": 70, "LuminanceSmoothing": 10])
            try state.setCrop(["x": 0.1, "width": 0.5, "angle": 3, "rotation": 180, "flipVertical": true])
        }
        func reset(_ section: JSONValue) throws -> EditingState {
            try edited(state) { try $0.reset(section: section, defaults: defaults) }
        }
        func expected(_ change: (inout EditingState) -> Void) -> EditingState {
            var result = state
            change(&result)
            return result
        }

        for (section, names) in DevelopSpecs.sections {
            XCTAssertEqual(try reset(.string(section)), expected { $0.reset(names: names, defaults: defaults) }, section)
            for name in names where DevelopSpecs.spec(named: name) != nil {
                XCTAssertEqual(try reset(.string(section)).value(name), fresh.value(name), name)
            }
        }
        XCTAssertEqual(try reset("light").value("Contrast2012"), 0)
        XCTAssertEqual(try reset("light").value("Clarity2012"), 20, "other panels stay")
        XCTAssertEqual(try reset("whiteBalance").value("Temperature"), 5200)
        XCTAssertEqual(try reset("detail").value("Sharpness"), 40, "the photo's own default")
        XCTAssertEqual(try reset("curves").develop.curve("ToneCurvePV2012Red"), DevelopSpecs.identityCurve)
        XCTAssertEqual(try reset("crop"), expected { $0.crop = Crop() })
        XCTAssertEqual(try reset("all"), fresh)
    }

    func testResetWithoutASectionResetsEverything() throws {
        let defaults = PhotoDefaults(temperature: 4300, tint: 20)
        var state = try edited(EditingState(defaults: defaults)) { try $0.set(["Exposure2012": 2, "Temperature": 9000]) }
        try state.reset(defaults: defaults)
        XCTAssertEqual(state, EditingState(defaults: defaults))
        XCTAssertEqual(state.value("Temperature"), 4300)
    }

    func testResetRejectsAnUnknownSection() throws {
        var state = try develop(["Exposure2012": 1])
        assertStateError(
            try state.reset(section: "everything", defaults: PhotoDefaults()),
            "reset section must be one of \"all\", \"light\", \"whiteBalance\", \"presence\", \"curves\", \"hsl\", \"grayscale\", \"grading\", \"calibration\", \"detail\", \"lens\", \"effects\", \"local\", \"crop\", \"frames\", \"profile\", got \"everything\"")
        assertStateError(try state.reset(section: 3, defaults: PhotoDefaults()), contains: "reset section must be one of", "got 3")
        XCTAssertEqual(state.value("Exposure2012"), 1)
    }

    // MARK: JSON

    func testJSONHasTheShapeScriptsAndTheModelSee() throws {
        let json = try richState().json
        XCTAssertEqual(Set(json.objectValue?.keys.map { $0 } ?? []), ["develop", "local", "crop"])
        let develop = try XCTUnwrap(json["develop"]?.objectValue)
        XCTAssertEqual(develop.count, DevelopSpecs.global.count + DevelopSpecs.curves.count + 1, "every setting, by its Camera Raw name")
        XCTAssertEqual(develop["Temperature"], 4800)
        XCTAssertEqual(develop["Exposure2012"], -0.35)
        XCTAssertEqual(develop["ToneCurvePV2012"], [[0, 7.65], [127.5, 127.5], [255, 249.9]])
        XCTAssertEqual(develop["ToneCurvePV2012Green"], [[0, 0], [255, 255]])
        XCTAssertEqual(develop["LuminanceAdjustmentOrange"], 8)
        XCTAssertEqual(develop["SplitToningHighlightSaturation"], 8)
        XCTAssertEqual(develop["SplitToningBalance"], -25)
        XCTAssertEqual(develop["Sharpness"], 40)
        XCTAssertEqual(develop["ConvertToGrayscale"], false)
        XCTAssertEqual(
            json["crop"],
            ["x": 0, "y": 0.1, "width": 1, "height": 0.8, "angle": 2.5, "rotation": 90, "flipHorizontal": true, "flipVertical": false])
    }

    func testRoundTripsThroughJSON() throws {
        let state = try richState()
        XCTAssertEqual(try EditingState(json: state.json), state)
        XCTAssertEqual(try EditingState(json: EditingState().json), EditingState())
    }

    func testRoundTripsThroughJSONText() throws {
        let state = try richState()
        let parsed = try XCTUnwrap(JSONValue(text: state.json.text()))
        XCTAssertEqual(try EditingState(json: parsed), state)
        let pretty = try XCTUnwrap(JSONValue(text: state.json.text(pretty: true)))
        XCTAssertEqual(try EditingState(json: pretty), state)
    }

    func testCodableFormIsTheSameJSONAndRoundTrips() throws {
        let state = try richState()
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: data), state.json)
        XCTAssertEqual(try JSONDecoder().decode(EditingState.self, from: data), state)
    }

    func testInitFromJSONFillsInWhateverIsLeftOut() throws {
        XCTAssertEqual(try EditingState(json: [:]), EditingState())
        let partial = try EditingState(json: ["develop": ["Contrast2012": 20, "SplitToningBalance": 50], "crop": ["rotation": 270]])
        // One saved before Oscuru used Camera Raw's names reads the same.
        XCTAssertEqual(try EditingState(json: ["global": ["contrast": 20], "grading": ["balance": 0.5], "crop": ["rotation": 270]]), partial)
        XCTAssertEqual(
            partial,
            try edited {
                try $0.set(["Contrast2012": 20])
                try $0.set(["SplitToningBalance": 50])
                try $0.setCrop(["rotation": 270])
            })
    }

    func testInitFromJSONRefusesDamagedDocuments() {
        assertStateError(try _ = EditingState(json: nil), "editing state must be an object")
        assertStateError(try _ = EditingState(json: [1, 2]), "editing state must be an object")
        assertStateError(try _ = EditingState(json: "state"), "editing state must be an object")
        assertStateError(try _ = EditingState(json: ["develop": ["Exposure2012": 99]]), "set.Exposure2012 must be between -5 and 5, got 99")
        assertStateError(try _ = EditingState(json: ["develop": ["exposure": 1]]), contains: "set has no setting \"exposure\"")
        assertStateError(try _ = EditingState(json: ["develop": nil]), "set must be an object, got null")
        assertStateError(try _ = EditingState(json: ["develop": ["ToneCurvePV2012": [[0, 0]]]]), "set.ToneCurvePV2012 needs at least 2 points, got 1")
        assertStateError(try _ = EditingState(json: ["global": ["exposureEV": 99]]), "set.Exposure2012 must be between -5 and 5, got 99")
        assertStateError(try _ = EditingState(json: ["crop": ["x": 0.5, "width": 0.8]]), contains: "crop rectangle leaves the frame")
        assertStateError(try _ = EditingState(json: ["crop": ["rotation": 45]]), contains: "crop.rotation must be 0, 90, 180 or 270")
    }

    // MARK: Changes

    func testChangesListsOneEntryPerSettingAndOnePerCurve() throws {
        let before = EditingState()
        let after = try edited(before) { state in
            try state.set(["Exposure2012": 0.5])
            try state.set(["ToneCurvePV2012": [[0, 12.75], [255, 255]]])
            try state.set(["SaturationAdjustmentBlue": -15])
        }
        XCTAssertEqual(
            after.changes(from: before),
            [
                EditingState.Change(path: "develop.Exposure2012", from: 0, to: 0.5),
                EditingState.Change(path: "develop.SaturationAdjustmentBlue", from: 0, to: -15),
                EditingState.Change(path: "develop.ToneCurvePV2012", from: [[0, 0], [255, 255]], to: [[0, 12.75], [255, 255]]),
            ])
        XCTAssertEqual(before.changes(from: before), [])
        XCTAssertEqual(after.changes(from: after), [])
    }

    func testChangesComeSectionBySectionAndAlphabeticallyInside() throws {
        let before = EditingState()
        let after = try edited(before) { state in
            try state.setCrop(["flipHorizontal": true, "angle": 2, "rotation": 90])
            try state.set(["Sharpness": 30])
            try state.set(["SplitToningBalance": 40])
            try state.set(["SplitToningShadowHue": 220, "SplitToningShadowSaturation": 10])
            try state.set(["LuminanceAdjustmentRed": 5])
            try state.set(["HueAdjustmentAqua": -5])
            try state.set(["ToneCurvePV2012Red": [[0, 0], [127.5, 153], [255, 255]]])
            try state.set(["ToneCurvePV2012Blue": [[0, 25.5], [255, 255]]])
            try state.set(["Vibrance": 10, "Contrast2012": 5])
        }
        XCTAssertEqual(
            after.changes(from: before).map(\.path),
            [
                "develop.Contrast2012", "develop.HueAdjustmentAqua", "develop.LuminanceAdjustmentRed", "develop.Sharpness",
                "develop.SplitToningBalance", "develop.SplitToningShadowHue", "develop.SplitToningShadowSaturation",
                "develop.ToneCurvePV2012Blue", "develop.ToneCurvePV2012Red", "develop.Vibrance",
                "crop.angle", "crop.flipHorizontal", "crop.rotation",
            ])
    }

    func testChangesReportTheOldAndNewValuesInBothDirections() throws {
        let before = try develop(["Contrast2012": 10])
        let after = try edited(before) {
            try $0.set(["Contrast2012": 25])
            try $0.setCrop(["flipVertical": true])
        }
        XCTAssertEqual(
            after.changes(from: before),
            [.init(path: "develop.Contrast2012", from: 10, to: 25), .init(path: "crop.flipVertical", from: false, to: true)])
        XCTAssertEqual(
            before.changes(from: after),
            [.init(path: "develop.Contrast2012", from: 25, to: 10), .init(path: "crop.flipVertical", from: true, to: false)])
    }

    func testAChangeAsJSON() {
        let change = EditingState.Change(path: "curves.rgb", from: [[0, 0], [1, 1]], to: [[0, 0.05], [1, 1]])
        XCTAssertEqual(change.json, ["path": "curves.rgb", "from": [[0, 0], [1, 1]], "to": [[0, 0.05], [1, 1]]])
        XCTAssertEqual(change.json.text(), #"{"from":[[0,0],[1,1]],"path":"curves.rgb","to":[[0,0.05],[1,1]]}"#)
    }

    // MARK: Straightening

    func testStraightenScaleKnowsHowMuchFrameStraighteningCosts() {
        XCTAssertEqual(EditingState.straightenScale(angle: 0, aspect: 1.5), 1)
        XCTAssertEqual(EditingState.straightenScale(angle: 45, aspect: 1), 1 / 2.0.squareRoot(), accuracy: 1e-9)
        XCTAssertEqual(EditingState.straightenScale(angle: 10, aspect: 1.5), EditingState.straightenScale(angle: -10, aspect: 1 / 1.5), accuracy: 1e-12)
        XCTAssertLessThan(EditingState.straightenScale(angle: 10, aspect: 1.5), EditingState.straightenScale(angle: 5, aspect: 1.5))
        // A longer frame loses more for the same angle.
        XCTAssertLessThan(EditingState.straightenScale(angle: 10, aspect: 3), EditingState.straightenScale(angle: 10, aspect: 1.5))
        for angle in stride(from: -45.0, through: 45, by: 2.5) {
            let scale = EditingState.straightenScale(angle: angle, aspect: 4.0 / 3)
            XCTAssertGreaterThan(scale, 0)
            XCTAssertLessThanOrEqual(scale, 1)
        }
    }
}

import Foundation
import XCTest

@testable import OscuruCore

final class ProfileTests: XCTestCase {
    private func profiled(_ name: String, _ amount: JSONValue = .null, _ change: (inout EditingState) throws -> Void = { _ in }) throws -> EditingState {
        try edited {
            try $0.setProfile(name: .string(name), amount: amount)
            try change(&$0)
        }
    }

    private func saturation(of color: RGB) -> Double { max(color.0, color.1, color.2) - min(color.0, color.1, color.2) }

    // MARK: State

    func testEveryPhotoOpensOnNeutralWithNoCalibration() {
        let state = EditingState()
        XCTAssertEqual(state.profile, ProfileChoice(name: "neutral", amount: 100))
        XCTAssertEqual(state.json["profile"], ["name": "neutral", "amount": 100])
        XCTAssertEqual(state.calibration.count, Specs.calibration.count)
        XCTAssertTrue(state.calibration.values.allSatisfy { $0 == 0 })
        XCTAssertNil(ColorPipeline.toneTables(state))
        XCTAssertNil(ColorPipeline.colorCube(state))
        XCTAssertNil(RenderRecipe(state: state, defaults: PhotoDefaults()).colorMatrix)
    }

    func testChoosingNeutralAgainOrZeroCalibrationIsTheUntouchedState() throws {
        XCTAssertEqual(try profiled("standard") { try $0.setProfile(name: "neutral") }, EditingState())
        XCTAssertEqual(try edited { try $0.setCalibration(["redHue": 20]); try $0.setCalibration(["redHue": 0]) }, EditingState())
    }

    func testProfilesAndAmountsAreChecked() throws {
        assertStateError(try profiled("adobe color"), contains: "profile must be one of", "\"standard\"", "\"monochrome\"")
        assertStateError(try profiled("standard", 250), "profile amount must be between 0 and 200, got 250")
        assertStateError(try edited { try $0.setCalibration(["redHue": 101]) }, "calibration.redHue must be between -100 and 100, got 101")
        assertStateError(try edited { try $0.setCalibration(["yellowHue": 10]) }, contains: "calibration has no setting \"yellowHue\"")
        XCTAssertEqual(try profiled("portrait").profile.amount, 100)
        XCTAssertEqual(try profiled("portrait", 40).profile, ProfileChoice(name: "portrait", amount: 40))
    }

    func testProfileAndCalibrationRoundTripAndOldDocumentsOpen() throws {
        let state = try profiled("landscape", 130) { try $0.setCalibration(["blueSaturation": 35, "shadowTint": -10]) }
        XCTAssertEqual(try EditingState(json: state.json), state)
        let decoded = try JSONDecoder().decode(EditingState.self, from: try JSONEncoder().encode(state))
        XCTAssertEqual(decoded, state)

        // A document saved before profiles existed has neither key.
        var old = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(EditingState())) as! [String: Any]
        XCTAssertNotNil(old["profile"])
        old["profile"] = nil
        old["calibration"] = nil
        let reopened = try JSONDecoder().decode(EditingState.self, from: try JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(reopened, EditingState())
    }

    func testResetAndChanges() throws {
        var state = try profiled("vivid") { try $0.setCalibration(["redHue": 10]) }
        XCTAssertEqual(state.changes(from: EditingState()).map(\.path), ["profile.name", "calibration.redHue"])
        try state.reset(section: "profile", defaults: PhotoDefaults())
        XCTAssertEqual(state.profile.name, "neutral")
        XCTAssertEqual(state.calibration["redHue"], 10)
        try state.reset(section: "calibration", defaults: PhotoDefaults())
        XCTAssertEqual(state, EditingState())
    }

    // MARK: Profiles

    func testEveryProfileKeepsBlackWhiteAndGreysInOrder() throws {
        for name in Profile.names where name != "flat" {
            let state = try profiled(name)
            assertColor(ColorPipeline.apply(state, to: (0, 0, 0)), (0, 0, 0), accuracy: 1e-9)
            assertColor(ColorPipeline.apply(state, to: (1, 1, 1)), (1, 1, 1), accuracy: 1e-9)
            var last = -1.0
            for step in 0...20 {
                let value = Double(step) / 20
                let out = ColorPipeline.apply(state, to: (value, value, value))
                XCTAssertEqual(out.0, out.1, accuracy: 1e-9, name)
                XCTAssertEqual(out.1, out.2, accuracy: 1e-9, name)
                XCTAssertGreaterThanOrEqual(out.0, last, name)
                last = out.0
            }
        }
    }

    func testStandardAddsContrastAndColourScaledByItsAmount() throws {
        let colour: RGB = (0.6, 0.4, 0.3)
        func midtoneSlope(_ state: EditingState) -> Double {
            ColorPipeline.apply(state, to: (0.6, 0.6, 0.6)).0 - ColorPipeline.apply(state, to: (0.4, 0.4, 0.4)).0
        }
        let none = try profiled("standard", 0)
        let half = try profiled("standard", 50)
        let full = try profiled("standard")
        let double = try profiled("standard", 200)
        XCTAssertNil(ColorPipeline.toneTables(none))
        XCTAssertNil(ColorPipeline.colorCube(none))
        XCTAssertGreaterThan(midtoneSlope(full), 0.2)
        XCTAssertGreaterThan(midtoneSlope(half), 0.2)
        XCTAssertLessThan(midtoneSlope(half), midtoneSlope(full))
        XCTAssertLessThan(midtoneSlope(full), midtoneSlope(double))
        XCTAssertGreaterThan(saturation(of: ColorPipeline.apply(full, to: colour)), saturation(of: ColorPipeline.apply(half, to: colour)))
    }

    func testFlatLiftsBlacksAndHoldsWhites() throws {
        let state = try profiled("flat")
        XCTAssertEqual(ColorPipeline.apply(state, to: (0, 0, 0)).0, 0.03, accuracy: 1e-9)
        XCTAssertEqual(ColorPipeline.apply(state, to: (1, 1, 1)).0, 0.97, accuracy: 1e-9)
    }

    func testMonochromeIsBlackAndWhiteMixedByHueAndStillToned() throws {
        let state = try profiled("monochrome")
        let sky = ColorPipeline.apply(state, to: (0.25, 0.45, 0.8))
        let skin = ColorPipeline.apply(state, to: (0.8, 0.55, 0.42))
        XCTAssertEqual(saturation(of: sky), 0, accuracy: 1e-9)
        XCTAssertEqual(saturation(of: skin), 0, accuracy: 1e-9)
        // The mix: blue darker than a plain conversion, skin brighter.
        let plain = try global(["saturation": -100])
        XCTAssertLessThan(sky.0, ColorPipeline.apply(try edited(plain) { try $0.setProfile(name: "standard") }, to: (0.25, 0.45, 0.8)).0)
        XCTAssertGreaterThan(skin.0, ColorPipeline.apply(try edited(plain) { try $0.setProfile(name: "standard") }, to: (0.8, 0.55, 0.42)).0)
        // HSL luminance still changes the mix, saturation cannot bring colour back, grading tones it.
        let darkerSky = try edited(state) { try $0.adjustHSL(color: "blue", adjustments: ["luminance": -60]) }
        XCTAssertLessThan(ColorPipeline.apply(darkerSky, to: (0.25, 0.45, 0.8)).0, sky.0)
        XCTAssertEqual(saturation(of: ColorPipeline.apply(try edited(state) { try $0.adjust(["saturation": 100, "vibrance": 100]) }, to: (0.25, 0.45, 0.8))), 0, accuracy: 1e-9)
        let toned = ColorPipeline.apply(try edited(state) { try $0.setGrading(range: "shadows", settings: ["hue": 40, "saturation": 0.2]) }, to: (0.2, 0.3, 0.5))
        XCTAssertGreaterThan(toned.0, toned.2)
    }

    func testPortraitTurnsRedTowardOrange() throws {
        let pink: RGB = (0.8, 0.45, 0.5)
        let before = ColorPipeline.apply(try profiled("standard"), to: pink)
        let after = ColorPipeline.apply(try profiled("portrait"), to: pink)
        XCTAssertGreaterThan(after.1 - after.2, before.1 - before.2)
    }

    func testEveryProfileSaysWhatItIsFor() {
        XCTAssertEqual(Profile.names.first, "neutral")
        XCTAssertEqual(Set(Profile.names).count, Profile.names.count)
        for profile in Profile.all { XCTAssertFalse(profile.about.isEmpty) }
    }

    // MARK: Calibration

    private func multiply(_ matrix: [Double], _ rgb: [Double]) -> [Double] {
        (0..<3).map { row in (0..<3).reduce(0) { $0 + matrix[row * 3 + $1] * rgb[$1] } }
    }

    func testCalibrationKeepsGreysAndEachPrimarysLuma() throws {
        let settings: [String: Double] = ["redHue": 40, "redSaturation": -30, "greenHue": -70, "greenSaturation": 55, "blueHue": 25, "blueSaturation": 80]
        let matrix = try XCTUnwrap(ColorPipeline.calibrationMatrix(settings))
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

    func testCalibrationMovesColoursTheWayItsNamesSay() throws {
        func through(_ settings: [String: Double], _ rgb: [Double]) throws -> [Double] {
            multiply(try XCTUnwrap(ColorPipeline.calibrationMatrix(settings)), rgb)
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

    func testCalibrationReachesTheRecipeAndShadowTintTheCube() throws {
        let state = try edited { try $0.setCalibration(["blueSaturation": 30, "shadowTint": 50]) }
        let recipe = RenderRecipe(state: state, defaults: PhotoDefaults())
        XCTAssertEqual(recipe.colorMatrix?.count, 9)
        XCTAssertNotNil(ColorPipeline.colorCube(state))
        // Magenta in the shadows, nothing at black or white, little in the highlights.
        let shadow = ColorPipeline.apply(state, to: (0.15, 0.15, 0.15))
        XCTAssertLessThan(shadow.1, shadow.0)
        XCTAssertLessThan(shadow.1, shadow.2)
        assertColor(ColorPipeline.apply(state, to: (0, 0, 0)), (0, 0, 0), accuracy: 1e-9)
        assertColor(ColorPipeline.apply(state, to: (1, 1, 1)), (1, 1, 1), accuracy: 1e-9)
        let green = ColorPipeline.apply(try edited { try $0.setCalibration(["shadowTint": -50]) }, to: (0.15, 0.15, 0.15))
        XCTAssertGreaterThan(green.1, green.0)
    }

    // MARK: Styles

    func testAStyleCarriesTheProfileAndCalibration() throws {
        let source = try profiled("portrait", 70) { try $0.setCalibration(["redHue": 12]) }
        let look = Look(state: source, defaults: PhotoDefaults())
        let applied = look.applied(to: EditingState(), defaults: PhotoDefaults())
        XCTAssertEqual(applied.profile, ProfileChoice(name: "portrait", amount: 70))
        XCTAssertEqual(applied.calibration["redHue"], 12)
        let style = Style(id: "1", name: "Soft", createdAt: Date(timeIntervalSince1970: 0), look: look)
        XCTAssertEqual(style.json["look"]?["profile"], ["name": "portrait", "amount": 70])
        XCTAssertEqual(style.json["look"]?["calibration"]?["redHue"], 12)

        // A style saved before profiles existed puts the photo back on neutral, uncalibrated.
        var old = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(Look(state: EditingState(), defaults: PhotoDefaults()))) as! [String: Any]
        old["profile"] = nil
        old["calibration"] = nil
        let oldLook = try JSONDecoder().decode(Look.self, from: try JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(oldLook.applied(to: source, defaults: PhotoDefaults()).profile.name, "neutral")
        XCTAssertEqual(oldLook.applied(to: source, defaults: PhotoDefaults()).calibration, EditingState().calibration)
    }
}

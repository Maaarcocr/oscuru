import Foundation
import XCTest

@testable import OscuruCore

final class CalibrationTests: XCTestCase {
    private func saturation(of color: RGB) -> Double { max(color.0, color.1, color.2) - min(color.0, color.1, color.2) }

    // MARK: State

    func testEveryPhotoOpensWithNoCalibration() {
        let state = EditingState()
        XCTAssertEqual(state.calibration.count, Specs.calibration.count)
        XCTAssertTrue(state.calibration.values.allSatisfy { $0 == 0 })
        XCTAssertNil(ColorPipeline.toneTables(state))
        XCTAssertNil(ColorPipeline.colorCube(state))
        XCTAssertNil(RenderRecipe(state: state, defaults: PhotoDefaults()).colorMatrix)
    }

    func testZeroCalibrationIsTheUntouchedState() throws {
        XCTAssertEqual(try edited { try $0.setCalibration(["redHue": 20]); try $0.setCalibration(["redHue": 0]) }, EditingState())
    }

    func testCalibrationIsChecked() throws {
        assertStateError(try edited { try $0.setCalibration(["redHue": 101]) }, "calibration.redHue must be between -100 and 100, got 101")
        assertStateError(try edited { try $0.setCalibration(["yellowHue": 10]) }, contains: "calibration has no setting \"yellowHue\"")
    }

    func testCalibrationRoundTripsAndOldDocumentsOpen() throws {
        let state = try edited { try $0.setCalibration(["blueSaturation": 35, "shadowTint": -10]) }
        XCTAssertEqual(try EditingState(json: state.json), state)
        let decoded = try JSONDecoder().decode(EditingState.self, from: try JSONEncoder().encode(state))
        XCTAssertEqual(decoded, state)

        // A document saved before calibration existed has no such key.
        var old = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(EditingState())) as! [String: Any]
        XCTAssertNotNil(old["calibration"])
        old["calibration"] = nil
        let reopened = try JSONDecoder().decode(EditingState.self, from: try JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(reopened, EditingState())
    }

    func testResetAndChanges() throws {
        var state = try edited { try $0.setCalibration(["redHue": 10]); try $0.adjust(["contrast": 10]) }
        XCTAssertEqual(state.changes(from: EditingState()).map(\.path), ["global.contrast", "calibration.redHue"])
        try state.reset(section: "calibration", defaults: PhotoDefaults())
        XCTAssertEqual(state.calibration["redHue"], 0)
        try state.reset(section: "light", defaults: PhotoDefaults())
        XCTAssertEqual(state, EditingState())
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

    func testAStyleCarriesCalibration() throws {
        let source = try edited { try $0.setCalibration(["redHue": 12]) }
        let look = Look(state: source, defaults: PhotoDefaults())
        let applied = look.applied(to: EditingState(), defaults: PhotoDefaults())
        XCTAssertEqual(applied.calibration["redHue"], 12)
        let style = Style(id: "1", name: "Soft", createdAt: Date(timeIntervalSince1970: 0), look: look)
        XCTAssertEqual(style.json["look"]?["calibration"]?["redHue"], 12)

        // A style saved before calibration existed leaves the photo uncalibrated.
        var old = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(Look(state: EditingState(), defaults: PhotoDefaults()))) as! [String: Any]
        old["calibration"] = nil
        let oldLook = try JSONDecoder().decode(Look.self, from: try JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(oldLook.applied(to: source, defaults: PhotoDefaults()).calibration, EditingState().calibration)
    }
}

import Foundation
import XCTest

@testable import OscuruCore

final class ColorPipelineTests: XCTestCase {
    private let base = EditingState()

    private func saturation(of color: RGB) -> Double {
        max(color.0, color.1, color.2) - min(color.0, color.1, color.2)
    }

    private func luma(_ color: RGB) -> Double {
        ColorPipeline.luma(color.0, color.1, color.2)
    }

    private func assertNeverReversesTones(_ tone: (Double) -> Double, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        var previous = -1.0
        for step in 0...500 {
            let y = tone(Double(step) / 500)
            XCTAssertGreaterThanOrEqual(y, 0, what, file: file, line: line)
            XCTAssertLessThanOrEqual(y, 1, what, file: file, line: line)
            XCTAssertGreaterThanOrEqual(y, previous - 1e-9, "\(what) reverses at \(Double(step) / 500)", file: file, line: line)
            previous = y
        }
    }

    // MARK: Constants

    func testLumaWeightsAddUpToOne() {
        XCTAssertEqual(ColorPipeline.luma(1, 1, 1), 1, accuracy: 1e-12)
        XCTAssertEqual(ColorPipeline.luma(0, 0, 0), 0)
        XCTAssertEqual(ColorPipeline.luma(1, 0, 0), 0.229, accuracy: 1e-12)
        XCTAssertEqual(ColorPipeline.luma(0, 1, 0), 0.6917, accuracy: 1e-12)
        XCTAssertEqual(ColorPipeline.luma(0, 0, 1), 0.0793, accuracy: 1e-12)
    }

    // MARK: Curves

    // MARK: Tone stage

    func testBasicToneLeavesValuesAloneForAnUntouchedPhoto() {
        let tone = ColorPipeline.basicTone((base).develop)
        for step in 0...20 { XCTAssertEqual(tone(Double(step) / 20), Double(step) / 20) }
    }

    func testToneSettingsNeverReverseTonesAtEitherExtreme() throws {
        for key in ["Contrast2012", "Whites2012", "Blacks2012", "Dehaze", "Highlights2012", "Shadows2012", "ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights"] {
            for value in [-100.0, 100] {
                let tone = ColorPipeline.basicTone(try develop(.object([key: .number(value)])).develop)
                assertNeverReversesTones(tone, "\(key) \(value)")
            }
        }
    }

    func testToneSettingsNeverReverseTonesWhenCombinedAtTheirExtremes() throws {
        for sign in [-100.0, 100] {
            let state = try develop([
                "Contrast2012": .number(sign), "Whites2012": .number(sign), "Blacks2012": .number(-sign), "Dehaze": .number(sign), "Highlights2012": 100, "Shadows2012": -100,
            ])
            assertNeverReversesTones(ColorPipeline.basicTone((state).develop), "everything at \(sign)")
        }
    }

    func testContrastPivotsOnMidGrey() throws {
        let more = ColorPipeline.basicTone((try develop(["Contrast2012": 50])).develop)
        XCTAssertEqual(more(0.5), 0.5, accuracy: 5e-7)
        XCTAssertLessThan(more(0.25), 0.25)
        XCTAssertGreaterThan(more(0.75), 0.75)
        XCTAssertEqual(more(0), 0)
        XCTAssertEqual(more(1), 1)
        let less = ColorPipeline.basicTone((try develop(["Contrast2012": -50])).develop)
        XCTAssertEqual(less(0.5), 0.5, accuracy: 5e-7)
        XCTAssertGreaterThan(less(0.25), 0.25)
        XCTAssertLessThan(less(0.75), 0.75)
        XCTAssertGreaterThan(less(0), 0)
        XCTAssertLessThan(less(1), 1)
    }

    func testBlacksAndWhitesMoveTheirOwnEndOfTheRange() throws {
        let crushed = ColorPipeline.basicTone((try develop(["Blacks2012": -60])).develop)
        XCTAssertLessThan(crushed(0.1), 0.05)
        XCTAssertEqual(crushed(0.9), 0.9, accuracy: 0.005)
        let lifted = ColorPipeline.basicTone((try develop(["Blacks2012": 60])).develop)
        XCTAssertEqual(lifted(0), 0.12, accuracy: 5e-7)
        let bright = ColorPipeline.basicTone((try develop(["Whites2012": 60])).develop)
        XCTAssertGreaterThan(bright(0.9), 0.95)
        XCTAssertEqual(bright(0.1), 0.1, accuracy: 0.005)
        XCTAssertEqual(ColorPipeline.basicTone((try develop(["Whites2012": -60])).develop)(1), 0.88, accuracy: 5e-7)
    }

    func testDehazeDeepensBlacksWhenPositiveAndAddsAVeilWhenNegative() throws {
        let clearer = ColorPipeline.basicTone((try develop(["Dehaze": 50])).develop)
        XCTAssertEqual(clearer(0.06), 0, accuracy: 1e-9)
        XCTAssertLessThan(clearer(0.3), 0.3)
        XCTAssertEqual(clearer(1), 1, accuracy: 1e-9)
        let hazier = ColorPipeline.basicTone((try develop(["Dehaze": -50])).develop)
        XCTAssertGreaterThan(hazier(0), 0.1)
        XCTAssertGreaterThan(hazier(0.3), 0.3)
    }

    func testOnlyTheNonRecoveringDirectionsOfHighlightsAndShadowsArePointOperations() throws {
        XCTAssertGreaterThan(ColorPipeline.basicTone((try develop(["Highlights2012": 60])).develop)(0.7), 0.7)
        XCTAssertEqual(ColorPipeline.basicTone((try develop(["Highlights2012": -60])).develop)(0.7), 0.7)
        XCTAssertLessThan(ColorPipeline.basicTone((try develop(["Shadows2012": -60])).develop)(0.3), 0.3)
        XCTAssertEqual(ColorPipeline.basicTone((try develop(["Shadows2012": 60])).develop)(0.3), 0.3)
    }

    // MARK: Colour stage

    // MARK: Base curve

    func testTransferFunctionRoundTrips() {
        for x in [0, 0.001, 0.0031308, 0.01, 0.18, 0.5, 1, 2, 8] {
            XCTAssertEqual(ColorPipeline.decode(ColorPipeline.encode(x)), x, accuracy: 1e-9)
        }
        XCTAssertEqual(ColorPipeline.encode(0.18), 0.4614, accuracy: 1e-3)
    }
}

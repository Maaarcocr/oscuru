import XCTest
@testable import OscuruCore

/// Whites, Blacks and Contrast follow the picture's own levels.
final class ToneLevelsPlanTests: XCTestCase {
    func testWhitesBlacksAndContrastTravelAsLevelsAfterTheCurve() throws {
        var state = EditingState()
        try state.set(["Whites2012": 40, "Contrast2012": -20])
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1)
        let tone = try XCTUnwrap(plan.stages.lazy.compactMap { stage -> RenderPlan.ToneCurve? in
            if case .toneCurve(let tone) = stage { return tone }
            return nil
        }.first)
        XCTAssertEqual(tone.levels, RenderPlan.Levels(whites: 40, blacks: 0, contrast: -20))
        // Not a RAW: the curve itself changes nothing.
        XCTAssertEqual(Double(tone.curve.evaluate(0.3)), 0.3, accuracy: 1e-4)
        XCTAssertNil(RenderPlan(state: EditingState(), defaults: PhotoDefaults(), aspect: 1).stages.first {
            if case .toneCurve = $0 { return true }
            return false
        })
    }

    func testLevelsComeFromThePictureAndKeepColour() throws {
        // A ramp of warm greys: brighter with Whites, each pixel's colour kept.
        let picture = ReferenceImage(width: 64, height: 8) { x, _ in
            let v = 0.02 + 0.6 * Double(x) / 63
            return [v * 1.2, v, v * 0.8]
        }
        let identity = RenderPlan.table(.sRGB) { $0 }
        let levels = ReferenceRenderer.imageLevels(picture, curve: identity)
        XCTAssertLessThan(levels.p1, levels.p50)
        XCTAssertLessThan(levels.p50, levels.p999)
        let settings = RenderPlan.Levels(whites: 100, blacks: 0, contrast: 0)
        // Low enough on the ramp that no channel passes 1 (the white map leaves it alone).
        let p = picture[8, 0]
        let q = ReferenceRenderer.toneLevels(p, settings, levels)
        XCTAssertGreaterThan(q[1], p[1])
        XCTAssertLessThan(q.max()!, 1)
        XCTAssertEqual(q[0] / q[1], p[0] / p[1], accuracy: 1e-9)
        XCTAssertEqual(q[2] / q[1], p[2] / p[1], accuracy: 1e-9)
        // Higher up red would pass 1: the colour moves towards its grey instead, red at 1,
        // luminance and the channels' order kept.
        let high = picture[48, 0]
        let mapped = ReferenceRenderer.toneLevels(high, settings, levels)
        XCTAssertEqual(mapped[0], 1, accuracy: 1e-9)
        XCTAssertGreaterThan(mapped[0], mapped[1])
        XCTAssertGreaterThan(mapped[1], mapped[2])
        XCTAssertGreaterThan(ReferenceRenderer.prophotoLuminance(mapped), ReferenceRenderer.prophotoLuminance(high))
        XCTAssertLessThan(ReferenceRenderer.prophotoLuminance(mapped), 1)
        // All at 0 changes nothing.
        let none = ReferenceRenderer.toneLevels(p, RenderPlan.Levels(whites: 0, blacks: 0, contrast: 0), levels)
        for c in 0..<3 { XCTAssertEqual(none[c], p[c], accuracy: 1e-9) }
    }
}

extension ToneLevelsPlanTests {
    func testWhiteMapKeepsLuminanceAndOnlyTouchesColoursPastOne() {
        let inside = [0.9, 0.5, 0.2]
        XCTAssertEqual(ReferenceRenderer.whiteMap(inside, luminance: ReferenceRenderer.prophotoLuminance(inside)), inside)
        let past = [1.4, 0.8, 0.3]
        let y = ReferenceRenderer.prophotoLuminance(past)
        let mapped = ReferenceRenderer.whiteMap(past, luminance: y)
        XCTAssertEqual(mapped.max()!, 1, accuracy: 1e-12)
        XCTAssertEqual(ReferenceRenderer.prophotoLuminance(mapped), y, accuracy: 1e-12)
        // A grey brighter than white goes to white.
        XCTAssertEqual(ReferenceRenderer.whiteMap([1.3, 1.3, 1.3], luminance: 1.3), [1, 1, 1])
        // Whites 0 and lowered Whites never map.
        let levels = FittedModel.ImageLevels(p1: 0.05, p50: 0.4, p999: 0.9, mean: 0.4)
        let none = ReferenceRenderer.toneLevels(past, RenderPlan.Levels(whites: 0, blacks: 0, contrast: 0), levels)
        XCTAssertEqual(none, past)
    }

    func testFrameWhiteIsTheBrightBlocksLevel() {
        // Uniform: the level itself.
        let flat = ReferenceImage(width: 256, height: 128) { _, _ in [0.3, 0.3, 0.3] }
        XCTAssertEqual(ReferenceRenderer.frameWhite(flat), log2(0.3), accuracy: 1e-5)
        XCTAssertEqual(ReferenceRenderer.whiteBlock(width: 256, height: 128), 2)
        XCTAssertEqual(ReferenceRenderer.whiteBlock(width: 400, height: 1), 1)
        // A bright patch on 1.6 % of the blocks sets it; one bright pixel alone does not.
        let patch = ReferenceImage(width: 256, height: 128) { x, y in x < 32 && y < 16 ? [2, 2, 2] : [0.1, 0.1, 0.1] }
        XCTAssertEqual(ReferenceRenderer.frameWhite(patch), 1, accuracy: 1e-5)
        let speck = ReferenceImage(width: 256, height: 128) { x, y in x == 7 && y == 9 ? [50, 50, 50] : [0.1, 0.1, 0.1] }
        XCTAssertEqual(ReferenceRenderer.frameWhite(speck), log2(0.1), accuracy: 1e-5)
        // Measured with the picture's levels, before the curve.
        XCTAssertEqual(try XCTUnwrap(ReferenceRenderer.imageLevels(patch, curve: RenderPlan.table(.sRGB) { $0 }).white), 1, accuracy: 1e-5)
    }

    func testLevelsAreOfThePictureBeforeAnySliderAndLocalsComeFirst() throws {
        var state = EditingState()
        try state.set(["Blacks2012": -40])
        let frame: JSONValue = ["area": ["type": "frame"]]
        try state.setLocal(name: "all", settings: ["mask": frame, "settings": ["LocalContrast2012": 30]])
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1)
        let tone = try XCTUnwrap(plan.stages.lazy.compactMap { stage -> RenderPlan.ToneCurve? in
            if case .toneCurve(let tone) = stage { return tone }
            return nil
        }.first)
        XCTAssertNotNil(tone.localTones.first?.value.tone, "local contrast is its own fixed curve")
        // The levels are the picture's before any slider: a local adjustment doesn't move them.
        let picture = ReferenceImage(width: 32, height: 32) { x, y in
            let v = 0.01 + 0.7 * Double(x + 32 * y) / 1023
            return [v, v * 0.9, v * 0.8]
        }
        var plain = EditingState()
        try plain.set(["Blacks2012": -40])
        let levels = ReferenceRenderer.pictureLevels(plan, picture)
        XCTAssertEqual(levels, ReferenceRenderer.pictureLevels(RenderPlan(state: plain, defaults: PhotoDefaults(), aspect: 1), picture))
        // Over the whole frame: the local curve, then the photo's Blacks.
        let rendered = ReferenceRenderer.renderLinear(plan, developed: picture, width: 32, height: 32)
        let p = picture[20, 20]
        let curve = try XCTUnwrap(tone.localTones.first?.value.tone)
        let wanted = ReferenceRenderer.toneLevels(ReferenceRenderer.rgbTone(p, curve.evaluate), try XCTUnwrap(tone.levels), levels)
        for c in 0..<3 { XCTAssertEqual(Double(rendered[20, 20][c]), wanted[c], accuracy: 1e-4) }
    }
}

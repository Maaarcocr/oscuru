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
        let p = picture[48, 0]
        let q = ReferenceRenderer.toneLevels(p, settings, levels)
        XCTAssertGreaterThan(q[1], p[1])
        XCTAssertEqual(q[0] / q[1], p[0] / p[1], accuracy: 1e-9)
        XCTAssertEqual(q[2] / q[1], p[2] / p[1], accuracy: 1e-9)
        // All at 0 changes nothing.
        let none = ReferenceRenderer.toneLevels(p, RenderPlan.Levels(whites: 0, blacks: 0, contrast: 0), levels)
        for c in 0..<3 { XCTAssertEqual(none[c], p[c], accuracy: 1e-9) }
    }
}

extension ToneLevelsPlanTests {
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

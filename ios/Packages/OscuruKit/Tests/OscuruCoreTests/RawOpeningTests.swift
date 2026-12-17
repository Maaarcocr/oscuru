import Foundation
import RawTestFiles
import XCTest

@testable import OscuruCore

final class RawOpeningTests: XCTestCase {
    private func phone() throws -> RawFacts {
        let file = TestRaw(width: 32, height: 24, samples: Array(repeating: 500, count: 32 * 24))
        var facts = try RawDeveloper(data: file.data()).facts
        XCTAssertTrue(facts.isMosaic)
        facts.make = "Apple"
        facts.capture.iso = 1600
        return facts
    }

    func testWhiteBeyondTheTemperatureCeilingUsesTheEditableEndpoint() throws {
        var facts = try phone()
        facts.asShotWhite = Chromaticity(x: 0.167, y: 0.150)
        facts.asShotTemperature = WhiteTemperature(facts.asShotWhite)
        let defaults = facts.photoDefaults
        let ceiling = try XCTUnwrap(DevelopSpecs.spec(named: "Temperature")).max
        XCTAssertGreaterThan(defaults.temperature, ceiling)
        var state = EditingState(defaults: defaults)
        let tint = state.value("Tint")
        func balance() -> RenderPlan.RawDevelopment.WhiteBalance {
            RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts).raw.whiteBalance
        }
        XCTAssertEqual(state.value("Temperature"), ceiling)
        XCTAssertEqual(balance(), .temperature(kelvin: ceiling, tint: tint))
        try state.set(["Temperature": .number(ceiling - 1)])
        XCTAssertEqual(balance(), .temperature(kelvin: ceiling - 1, tint: tint))
        try state.reset(defaults: defaults)
        XCTAssertEqual(balance(), .temperature(kelvin: ceiling, tint: tint))
    }

    func testRepresentableWhiteKeepsTheOriginalChromaticityAtTheCeiling() throws {
        let ceiling = try XCTUnwrap(DevelopSpecs.spec(named: "Temperature")).max
        for value in [ceiling - 0.4, ceiling] {
            let defaults = PhotoDefaults(temperature: value, tint: 1.4)
            let state = EditingState(defaults: defaults)
            let plan = RenderPlan(state: state, defaults: defaults, aspect: 1, camera: "")
            XCTAssertEqual(state.value("Temperature"), ceiling)
            XCTAssertEqual(plan.raw.whiteBalance, .asShot)
        }
    }

    func testOpeningAHighISOPhoneCaptureKeepsDetailEditable() throws {
        var facts = try phone()
        let defaults = facts.photoDefaults
        var state = EditingState(defaults: defaults)
        func plan() -> RenderPlan { RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts) }
        let opened = plan()
        XCTAssertEqual(opened.raw.whiteBalance, .asShot)
        XCTAssertEqual(opened.raw.luminanceSmoothing, 25)
        XCTAssertEqual(opened.raw.colorNoiseReduction, 25)
        guard case .detail(let detail) = opened.stages.last else { return XCTFail("Missing default detail") }
        XCTAssertEqual(detail.sharpen, 50.0 / 150)
        XCTAssertEqual(detail.sharpenRadius, 1.4)
        XCTAssertEqual(detail.edgeMasking, 50)
        try state.set(["Sharpness": 0, "ColorNoiseReduction": 0, "LuminanceSmoothing": 0])
        XCTAssertFalse(plan().stages.contains { if case .detail = $0 { return true }; return false })
        XCTAssertEqual(plan().raw.luminanceSmoothing, 0)
        XCTAssertEqual(plan().raw.colorNoiseReduction, 0)
        try state.reset(defaults: defaults)
        XCTAssertEqual(plan(), opened)

        facts.capture.iso = 50
        XCTAssertEqual(facts.photoDefaults.noiseReduction, 10)
        XCTAssertEqual(facts.photoDefaults.sharpenEdgeMasking, 0)
        facts.isMosaic = false
        XCTAssertEqual(facts.photoDefaults.noiseReduction, 0)
        facts.make = "SONY"
        XCTAssertEqual(facts.photoDefaults.sharpening, 40)
        XCTAssertNil(facts.photoDefaults.sharpenRadius)
    }

    func testRawMonochromeUsesTheSameProfileWithOrWithoutAPreset() throws {
        let facts = try phone()
        let defaults = facts.photoDefaults
        var state = EditingState(defaults: defaults)
        try state.set(["ConvertToGrayscale": true, "GrayMixerOrange": 6, "Clarity2012": -3])
        func plan() -> RenderPlan { RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts) }
        func clarity(_ plan: RenderPlan) -> Double {
            for case .adaptiveTone(let tone) in plan.stages { return tone.amounts.clarity }
            return 0
        }
        let implicit = plan()
        XCTAssertEqual(clarity(implicit), 0.05, accuracy: 1e-10)
        XCTAssertNil(state.profile)
        XCTAssertEqual(state.develop["Clarity2012"], -3)
        let raster = RenderPlan(state: state, defaults: defaults, aspect: 1)
        XCTAssertEqual(clarity(raster), -0.03, accuracy: 1e-10)
        state.profile = CreativeProfile(name: "Adobe Monochrome", tables: nil)
        XCTAssertEqual(plan(), implicit)
        state.profile = CreativeProfile(name: "Adobe Monochrome", amount: 0.5, tables: nil)
        XCTAssertEqual(clarity(plan()), 0.01, accuracy: 1e-10)
        state.profile = CreativeProfile(name: "B&W 11", tables: nil, settings: ["Clarity2012": 1])
        XCTAssertEqual(clarity(plan()), -0.02, accuracy: 1e-10)
    }

    func testExistingDefaultsAndRastersKeepTheirSettings() throws {
        let old = #"{"temperature":4500,"tint":5,"sharpening":0,"noiseReduction":0,"colorNoiseReduction":0}"#
        let defaults = try JSONDecoder().decode(PhotoDefaults.self, from: Data(old.utf8))
        let state = EditingState(defaults: defaults)
        XCTAssertEqual(state.develop["SharpenRadius"], 1)
        XCTAssertEqual(state.develop["SharpenEdgeMasking"], 0)
        XCTAssertTrue(RenderPlan(state: state, defaults: defaults, aspect: 1).stages.isEmpty)
    }

    func testBrightRawVignetteFollowsWhiteBalanceAndExposureBeforeTheCurve() throws {
        var facts = try phone()
        let defaults = facts.photoDefaults
        var state = EditingState(defaults: defaults)
        try state.set(["PostCropVignetteAmount": 75, "Shadows2012": 30, "Exposure2012": 0])
        func plan(_ f: RawFacts?) -> RenderPlan {
            RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: f)
        }
        func light() throws -> Double {
            let p = plan(facts)
            let i = try XCTUnwrap(p.stages.firstIndex { if case .vignette = $0 { return true }; return false })
            XCTAssertGreaterThan(i, 0)
            XCTAssertLessThan(i + 1, p.stages.count)
            guard case .vignette(let v) = p.stages[i],
                  case .adaptiveTone = p.stages[i - 1], case .toneCurve = p.stages[i + 1] else {
                XCTFail("The vignette must follow metering and precede the camera curve")
                return -1
            }
            return try XCTUnwrap(v.light).white
        }
        let base = try light()
        XCTAssertGreaterThan(base, 0)
        try state.set(["Exposure2012": 1])
        XCTAssertEqual(try light(), base * 2, accuracy: 1e-10)
        try state.set(["Temperature": 3200, "Tint": 15])
        let p = plan(facts)
        let transform = try XCTUnwrap(facts.cameraColor).transform(p.raw)
        let weakest = try XCTUnwrap(transform.cameraWhite.min())
        let gain = try XCTUnwrap(p.stages.compactMap { stage -> Double? in
            if case .exposure(let e) = stage { return e.gain }
            return nil
        }.first)
        XCTAssertEqual(try light(), gain * exp2(facts.baselineExposure) / weakest, accuracy: 1e-10)

        func checkDisplay(_ f: RawFacts?) throws {
            let stages = plan(f).stages
            let i = try XCTUnwrap(stages.firstIndex { if case .vignette = $0 { return true }; return false })
            if case .vignette(let v) = stages[i] { XCTAssertNil(v.light) }
            XCTAssertFalse(stages.dropFirst(i).contains { if case .toneCurve = $0 { return true }; return false })
        }
        try checkDisplay(nil)
        var embedded = facts
        embedded.profile.toneCurve = [0, 0, 1, 1]
        try checkDisplay(embedded)
        try state.set(["PostCropVignetteAmount": -60])
        try checkDisplay(facts)
        facts.cameraColor = nil
        try state.set(["PostCropVignetteAmount": 75])
        try checkDisplay(facts)
    }

    func testVignetteDistanceAndFeatherAreInTheOutputFrame() {
        typealias Light = RenderPlan.Vignette.Light
        let circle = Light(white: 1, roundness: 1)
        XCTAssertEqual(circle.axes(width: 200, height: 100).z, 0.8, accuracy: 1e-12)
        XCTAssertEqual(circle.axes(width: 100, height: 200).z, 0.2, accuracy: 1e-12)
        let rectangle = Light(white: 1, roundness: -1).axes(width: 200, height: 100)
        XCTAssertEqual(rectangle.x, 10, accuracy: 1e-12)
        XCTAssertEqual(rectangle.y, 5, accuracy: 1e-12)
        XCTAssertEqual(rectangle.z, 0.5)
        let soft = Light.falloff(amount: 1, midpoint: 0.5, feather: 1)
        XCTAssertEqual(soft.evaluate(0), 0)
        XCTAssertEqual(soft.evaluate(0.25), 0.0508760882, accuracy: 1e-7)
        XCTAssertEqual(soft.evaluate(0.5), 0.2140411405, accuracy: 1e-7)
        XCTAssertEqual(soft.evaluate(1), 1)
        let hard = Light.falloff(amount: 0.5, midpoint: 0.5, feather: 0)
        XCTAssertEqual(hard.evaluate(0.25), 0, accuracy: 1e-10)
        XCTAssertEqual(hard.evaluate(0.5), 0.2140411405 * 0.2140411405, accuracy: 1e-7)
        XCTAssertEqual(hard.evaluate(0.75), 0.2140411405, accuracy: 1e-7)
        XCTAssertTrue(zip(hard.values, hard.values.dropFirst()).allSatisfy { $0 <= $1 })
    }

    func testEmbeddedToneReplacesCameraResponseAndKeepsUserExposure() throws {
        var profile = EmbeddedProfile()
        profile.toneCurve = [0, 0, 0.25, 0.5, 1, 1]
        profile.baselineExposureOffset = -0.5
        var state = EditingState()
        try state.set(["Exposure2012": 1.5])
        var facts = try phone()
        facts.profile = profile
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, rawFacts: facts)
        XCTAssertEqual(plan.stages.count, 3)
        guard case .exposure(let gain) = plan.stages.first, case .toneCurve(let tone) = plan.stages.last,
              case .profile(let base) = plan.stages[1] else {
            return XCTFail("Expected exposure, the embedded profile's black floor and its curve")
        }
        XCTAssertTrue(base.maps.isEmpty)
        XCTAssertEqual(base.blackFloorWeight, 1)
        XCTAssertEqual(gain.gain, 2)
        XCTAssertNil(tone.greenKnee)
        XCTAssertEqual(tone.curve.evaluate(0.125), 0.25, accuracy: 0.0001)
        XCTAssertEqual(tone.curve.evaluate(0.625), 0.75, accuracy: 0.0001)
    }

    /// Lightroom Classic 16.0.1, process 15.4, embedded linear DNG profile,
    /// no look or detail adjustments, −1 EV. The blue primary crossed zero
    /// during the camera conversion. Green stayed at 0.03255…0.03259.
    func testEmbeddedCurveKeepsNegativeBlueOutOfTheHueRatio() throws {
        var facts = try phone()
        facts.profile.toneCurve = [0, 0, 1, 1]
        var state = EditingState()
        try state.set(["Exposure2012": -1])
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 5, rawFacts: facts)
        let patches = ReferenceImage(width: 5, height: 1) { x, _ in [0.25, 0.065, Double(x - 4) * 0.01] }
        let result = ReferenceRenderer.renderLinear(plan, developed: patches, width: 5, height: 1)
        for x in 0..<5 {
            XCTAssertEqual(result[x, 0][0], 0.12525, accuracy: 0.0004)
            XCTAssertEqual(result[x, 0][1], 0.03257, accuracy: 0.0001)
            XCTAssertEqual(result[x, 0][2], 0, accuracy: 0.00003)
        }
    }

    func testInvalidProfileFallsBackAsAWhole() throws {
        var facts = try phone()
        func plan(_ profile: EmbeddedProfile?) -> RenderPlan {
            facts.profile = profile ?? EmbeddedProfile()
            return RenderPlan(state: EditingState(), defaults: PhotoDefaults(), aspect: 1, rawFacts: facts)
        }
        let expected = plan(nil)
        var profile = EmbeddedProfile()
        profile.baselineExposureOffset = 1
        for curve: [Float] in [[], [0, 0, 1], [0, 0, 0, 1, 1, 1], [0, 0, 0.5, 1, 1, 0.8],
                              [0, 0, .nan, 1, 1, 1], [0, 0, 1, .infinity], [0, 0, 0.9, 1]] {
            profile.toneCurve = curve
            XCTAssertEqual(plan(profile), expected)
        }
        profile.toneCurve = [0, 0, 1, 1]
        profile.baselineExposureOffset = .nan
        XCTAssertEqual(plan(profile), expected)
    }

    func testShadowMeteringTracksExposureOnlyForFittedBayerRecoveryOrLift() throws {
        var facts = try phone()
        var state = EditingState()
        func exposure() -> Double? {
            let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, rawFacts: facts)
            for case .adaptiveTone(let tone) in plan.stages { return tone.shadowExposureEV }
            return nil
        }
        try state.set(["Exposure2012": 1.25, "Highlights2012": 68])
        XCTAssertNil(exposure())
        try state.set(["Shadows2012": -15])
        XCTAssertNil(exposure())
        try state.set(["Highlights2012": -68])
        XCTAssertEqual(exposure(), 1.25)
        try state.set(["Highlights2012": 0, "Shadows2012": 35])
        XCTAssertEqual(exposure(), 1.25)
        try state.set(["Exposure2012": -0.75])
        XCTAssertEqual(exposure(), -0.75)
        facts.isMosaic = false
        XCTAssertNil(exposure())
        facts.isMosaic = true
        facts.profile.toneCurve = [0, 0, 1, 1]
        XCTAssertNil(exposure())
    }

    func testSceneLevelsRunOnceAndLeaveShadowMeteringIntact() throws {
        var facts = try phone()
        var state = EditingState()
        func plan(_ facts: RawFacts?) -> RenderPlan {
            RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, rawFacts: facts)
        }
        func tone(_ facts: RawFacts?) throws -> RenderPlan.ToneCurve {
            try XCTUnwrap(plan(facts).stages.compactMap { stage in
                if case .toneCurve(let t) = stage { return t }
                return nil
            }.first)
        }
        try state.set(["Whites2012": -66, "Blacks2012": 95, "Shadows2012": 35, "Contrast2012": 12])
        let scene = try XCTUnwrap(tone(facts).scene)
        XCTAssertLessThan(scene.whiteRate, 0)
        XCTAssertGreaterThan(scene.blackLift, 0)
        XCTAssertEqual(try tone(facts).levels, .init(whites: 0, blacks: 0, contrast: 12))
        let adaptive = try XCTUnwrap(plan(facts).stages.compactMap { stage in
            if case .adaptiveTone(let t) = stage { return t }
            return nil
        }.first)
        XCTAssertEqual(adaptive.shadowLevels, .init(whites: -66, blacks: 95, contrast: 12))
        try state.set(["Contrast2012": 0])
        XCTAssertNil(try tone(facts).levels)
        XCTAssertNil(try tone(nil).scene)
        XCTAssertEqual(try tone(nil).levels, .init(whites: -66, blacks: 95, contrast: 0))
        facts.isMosaic = false
        XCTAssertNil(try tone(facts).scene)
        facts.isMosaic = true
        try state.set(["ConvertToGrayscale": true])
        XCTAssertNil(try tone(facts).scene)
        try state.set(["ConvertToGrayscale": false, "Whites2012": 15, "Blacks2012": -10])
        XCTAssertNil(try tone(facts).scene)
        XCTAssertEqual(try tone(facts).levels, .init(whites: 15, blacks: -10, contrast: 0))
        // Above +15 raised Whites blends in its scene response and keeps its display curve.
        try state.set(["Whites2012": 20])
        XCTAssertEqual(try XCTUnwrap(tone(facts).scene).whiteBlend, 0.1, accuracy: 1e-12)
        XCTAssertEqual(try tone(facts).levels, .init(whites: 20, blacks: -10, contrast: 0))
        try state.set(["Whites2012": -50])
        XCTAssertEqual(try tone(facts).levels, .init(whites: 0, blacks: -10, contrast: 0))
        try state.set(["Whites2012": 20, "Blacks2012": 50])
        XCTAssertEqual(try tone(facts).levels, .init(whites: 20, blacks: 0, contrast: 0))
    }

    func testRaisedWhitesBlendsItsSceneResponseAboveFifteen() throws {
        let facts = try phone()
        var state = EditingState()
        func tone() throws -> RenderPlan.ToneCurve {
            let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, rawFacts: facts)
            return try XCTUnwrap(plan.stages.compactMap { stage in
                if case .toneCurve(let t) = stage { return t }
                return nil
            }.first)
        }
        for (whites, blend) in [(16.0, 0.02), (40, 0.5), (65, 1), (100, 1)] {
            try state.set(["Whites2012": .number(whites)])
            let t = try tone()
            XCTAssertEqual(try XCTUnwrap(t.scene).whiteBlend, blend, accuracy: 1e-12)
            XCTAssertEqual(t.levels, .init(whites: whites, blacks: 0, contrast: 0))
            XCTAssertNil(t.levelsWithoutWhites)
            XCTAssertTrue(t.measuresLevels)
        }
        // A grey ramp through the curve, with its own levels and frame white.
        let ramp = ReferenceImage(width: 257, height: 1) { x, _ in
            let y = 0.8 * Double(x) / 256
            return [y, y, y]
        }
        func render(_ whites: Double, white: Bool = true) throws -> ReferenceImage {
            try state.set(["Whites2012": .number(whites), "Blacks2012": 50])
            let t = try tone()
            var levels = ReferenceRenderer.imageLevels(ramp, curve: t.curve)
            if !white { levels.white = nil }
            var image = ramp
            ReferenceRenderer.toneCurve(&image, t, levels: levels) { _ in nil }
            return image
        }
        // Up to +15 the scene response is never worked out (here the scene gains come from Blacks).
        let start = try render(15)
        XCTAssertEqual(start, try render(15, white: false))
        // It starts from nothing, and at +100 it brightens the ramp, which stays in order.
        let next = try render(15.01)
        for x in 0..<257 { XCTAssertEqual(next[x, 0][1], start[x, 0][1], accuracy: 1e-3) }
        let full = try render(100)
        XCTAssertNotEqual(full, try render(100, white: false))
        for x in 1..<257 { XCTAssertGreaterThanOrEqual(full[x, 0][1], full[x - 1, 0][1]) }
        XCTAssertGreaterThan(full[128, 0][1], start[128, 0][1])
    }

    func testRaisedWhitesFollowsTheFramesWhiteAfterNegativeHighlights() throws {
        let facts = try phone()
        var state = EditingState()
        try state.set(["Whites2012": 100])
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 4.0 / 3, rawFacts: facts)
        let curve = try XCTUnwrap(plan.stages.compactMap { stage in
            if case .toneCurve(let t) = stage { return t }
            return nil
        }.first)
        XCTAssertEqual(try XCTUnwrap(curve.scene).whiteBlend, 1)
        // A dim frame with one small bright light, which sets the frame's white.
        let scene = ReferenceImage(width: 64, height: 48) { x, y in
            let v = hypot(Double(x - 20), Double(y - 14)) < 5 ? 0.25 : 0.002 + 0.01 * Double(x) / 63
            return [v, 0.9 * v, 0.8 * v]
        }
        let coarse = ReferenceRenderer.proxy(scene, edge: 64)
        let levels = ReferenceRenderer.imageLevels(scene, curve: curve.curve)
        let white = try XCTUnwrap(levels.white)
        func shift(_ highlights: Double) -> Double? {
            var image = scene
            var moved: Double?
            ReferenceRenderer.adaptiveTone(&image, .init(amounts: .init(highlights: highlights, shadows: 0.4)), weight: { _ in nil },
                                           coarse: coarse, white: white) { moved = $0 }
            return moved
        }
        // Negative Highlights lowers the white raised Whites follows, more as it goes further.
        let lowered = try XCTUnwrap(shift(-1))
        XCTAssertLessThan(lowered, -0.25)
        XCTAssertLessThan(lowered, try XCTUnwrap(shift(-0.3)))
        XCTAssertNil(shift(0))
        XCTAssertNil(shift(0.6))
        // In a run the stretch takes the white after the gain, which brightens the dim frame.
        let tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -1, shadows: 0.4))
        let run = ReferenceRenderer.run([.adaptiveTone(tone), .toneCurve(curve)], on: scene, weights: [], proxyEdge: 64, levels: levels)
        var toned = scene
        ReferenceRenderer.adaptiveTone(&toned, tone, weight: { _ in nil }, coarse: coarse)
        var before = toned
        ReferenceRenderer.toneCurve(&before, curve, levels: levels) { _ in nil }
        var after = toned
        ReferenceRenderer.toneCurve(&after, curve, levels: levels, whiteShift: lowered) { _ in nil }
        XCTAssertEqual(run, after)
        func mean(_ image: ReferenceImage) -> Float { image.pixels.reduce(0, +) / Float(image.pixels.count) }
        XCTAssertGreaterThan(mean(after), 1.5 * mean(before))
    }

    func testLinearProfilePreservesBlackAndDoesNotMoveTheLiftWhenWhitesStarts() throws {
        var facts = try phone()
        facts.profile.toneCurve = [0, 0, 1, 1]
        var state = EditingState()
        func tone() throws -> RenderPlan.ToneCurve {
            let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, rawFacts: facts)
            return try XCTUnwrap(plan.stages.compactMap { stage in
                if case .toneCurve(let t) = stage { return t }
                return nil
            }.first)
        }
        try state.set(["Whites2012": 0, "Blacks2012": 100])
        let first = try XCTUnwrap(tone().scene)
        XCTAssertEqual(try tone().middleGray(), pow(66.0 / 116.0, 3.0), accuracy: 1e-5)
        try state.set(["Whites2012": -0.01])
        let both = try XCTUnwrap(tone().scene)
        XCTAssertEqual(first.blackKnee, both.blackKnee)
        XCTAssertEqual(first.blackLift, both.blackLift)
        try state.set(["Whites2012": -100])
        let combined = try tone()
        var image = ReferenceImage(width: 1025, height: 1) { x, _ in
            let y = Double(x) / 1024
            return [y, 0.6 * y, 0.4 * y]
        }
        ReferenceRenderer.toneCurve(&image, combined) { _ in nil }
        XCTAssertEqual(image[0, 0], [0, 0, 0])
        for i in 1..<1025 {
            let p = image[i, 0]
            XCTAssertGreaterThan(p[0], image[i - 1, 0][0])
            XCTAssertEqual(p[1], 0.6 * p[0], accuracy: 0.00001)
            XCTAssertEqual(p[2], 0.4 * p[0], accuracy: 0.00001)
        }
    }

    func testSceneLevelsMatchTheMeasuredLinearRawRamp() throws {
        // Neutral 48 px squares on a generated RGGB DNG. The profile is
        // linear, with unit white balance, no default black and no NR.
        // Each reference is the mean of the three linear ProPhoto channels
        // in the central 14 × 14 pixels of a full-size Lightroom export.
        var facts = try phone()
        facts.profile.toneCurve = [0, 0, 1, 1]
        let input = [0.002, 0.008, 0.018, 0.032, 0.048, 0.072, 0.102, 0.140,
                     0.188, 0.242, 0.304, 0.376, 0.468, 0.546, 0.660, 0.792]
        func check(whites: Double, reference: [Double], peak: Double) throws {
            var state = EditingState()
            try state.set(["Whites2012": .number(whites), "Blacks2012": 50])
            let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, rawFacts: facts)
            let tone = try XCTUnwrap(plan.stages.compactMap { stage in
                if case .toneCurve(let t) = stage { return t }
                return nil
            }.first)
            var image = ReferenceImage(width: input.count, height: 1) { x, _ in
                [input[x], input[x], input[x]]
            }
            ReferenceRenderer.toneCurve(&image, tone) { _ in nil }
            XCTAssertEqual(reference.count, input.count)
            let stops = reference.indices.map { abs(log2(image[$0, 0][1] / reference[$0])) }
            XCTAssertLessThan(stops.reduce(0, +) / Double(stops.count), 0.036)
            XCTAssertLessThan(try XCTUnwrap(stops.max()), peak)
        }
        try check(whites: 0, reference: [
            0.002708, 0.010664, 0.023303, 0.040095, 0.058383, 0.084596, 0.116094, 0.154796,
            0.202698, 0.255849, 0.316514, 0.386797, 0.476631, 0.552908, 0.664633, 0.794454
        ], peak: 0.045)
        // The largest remaining difference is in the brightest square.
        try check(whites: -50, reference: [
            0.002708, 0.010579, 0.022923, 0.038993, 0.056075, 0.079832, 0.107324, 0.139667,
            0.177894, 0.218637, 0.263953, 0.316305, 0.385567, 0.448767, 0.552816, 0.697680
        ], peak: 0.21)
    }

    func testSharedPositiveGainFollowsTheSmallerControlAndScalesTogether() throws {
        let scale = ShadowResponse.sharedScale
        XCTAssertEqual(scale(0.35, 0.35), 1, accuracy: 1e-12)
        XCTAssertEqual(scale(0.6, 0.6), 60.0 / 35, accuracy: 1e-12)
        XCTAssertEqual(scale(0.3, 0.6), 0.375 * scale(0.6, 0.6), accuracy: 1e-12)
        XCTAssertEqual(scale(0.3, 0.6), scale(0.6, 0.3))
        XCTAssertEqual(scale(0, 0.6), 0)
        XCTAssertEqual(scale(0.6, 0), 0)
        XCTAssertEqual(scale(-0.2, 0.6), 0)
        XCTAssertEqual(scale(0.6, -0.2), 0)
        XCTAssertLessThan(scale(1e-10, 1), 2e-10)
    }

    func testMaskCanRemoveSharedGainWithoutChangingTheCurveShape() throws {
        var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: 0.6, shadows: 0.6))
        tone.shadowExposureEV = 0
        tone.shadowLevels = .init(whites: 0, blacks: 0, contrast: 0)
        let response = try XCTUnwrap(ShadowResponse(tone))
        let curve = response.curve(.zero, key: -3.24, p90: -2.24, midH: -2.5, midS: -3, p99: -1.84,
                                   spread: 0.27, dark: 0.54, saturation: 0.21) { _, _ in 0 }
        XCTAssertGreaterThan(curve.shared, 0.4)
        for g in [-16.0, -7, -4.25, -2, 0, 5] {
            XCTAssertEqual(curve.sample(g).x, curve.shared, accuracy: 1e-10)
            XCTAssertEqual(curve.sample(g).y, 0, accuracy: 1e-10)
        }
    }

    func testUpperShadowTaperKeepsTheToeAndOnlyChangesTheUnopposedLift() throws {
        var tone = RenderPlan.AdaptiveTone(amounts: .init(shadows: 1))
        tone.shadowExposureEV = 0
        tone.shadowLevels = .init(whites: 0, blacks: 0, contrast: 0)
        tone.shadowTaper = ShadowResponse.taper(highlights: 0, shadows: 1, exposure: 0)
        XCTAssertEqual(tone.shadowTaper, 0.3)
        for h in [-1.0, 1.0] {
            XCTAssertEqual(ShadowResponse.taper(highlights: h, shadows: 1, exposure: 0), 0)
        }
        XCTAssertEqual(ShadowResponse.taper(highlights: 0, shadows: 1, exposure: -1), 0)
        let response = try XCTUnwrap(ShadowResponse(tone))
        func curve(_ spread: Double, _ saturation: Double, p90: Double = -3) -> ShadowResponse.Curve {
            response.curve(.zero, key: -4, p90: p90, midH: -2, midS: -3, p99: -1,
                           spread: spread, saturation: saturation) { _, s in s }
        }
        let colour = curve(0.5, 0.5)
        XCTAssertEqual(colour.sample(-8).x, 1, accuracy: 1e-10)
        XCTAssertEqual(colour.sample(-4).x, 0.7, accuracy: 1e-10)
        XCTAssertEqual(colour.sample(-4).y, -0.3, accuracy: 1e-10)
        XCTAssertEqual(curve(2, 0.5).sample(-4).x, 1, accuracy: 1e-10)
        XCTAssertEqual(curve(0.5, 0.5, p90: -1).sample(-4).x, 1, accuracy: 1e-10)
        XCTAssertEqual(curve(0.5, 0).sample(-4).x, 1, accuracy: 1e-10)
    }

    func testMeteredShadowCurveUsesOnlyFittedPositiveGlobalLift() throws {
        var facts = try phone()
        var state = EditingState()
        func adaptive() throws -> RenderPlan.AdaptiveTone {
            let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1, rawFacts: facts)
            return try XCTUnwrap(plan.stages.compactMap { stage in
                if case .adaptiveTone(let tone) = stage { return tone }
                return nil
            }.first)
        }
        try state.set(["Exposure2012": 1.25, "Highlights2012": -68])
        XCTAssertNil(ShadowResponse(try adaptive()))
        try state.set(["Shadows2012": -12])
        XCTAssertNil(ShadowResponse(try adaptive()))
        try state.set(["Shadows2012": 35, "Contrast2012": 17, "Whites2012": -8, "Blacks2012": -10])
        let tone = try adaptive()
        let response = try XCTUnwrap(ShadowResponse(tone))
        let weights = response.coefficients(key: -4.5, p90: -2.25, p99: -0.75, bright: 1.2, dark: 1, saturation: 0.35)
        // Fixed row from the independent double-precision fit. All six adjustments
        // are nonzero to catch swapped columns and signs in the interaction terms.
        let expected = [-0.00797289, -0.00654486, -0.16286846, 0.01495030, 0.12467776, 0.02606624, -0.02599258]
        for i in expected.indices { XCTAssertEqual(weights[i], expected[i], accuracy: 1e-7) }
        let middle = log2(0.18)
        let curve = response.curve(weights, key: -4.5, p90: -2.25, midH: middle + 0.75 * (-2.25 - middle - 1.5),
                                   midS: (middle - 4.5) * 0.5) { _, _ in 0 }
        XCTAssertEqual(curve.sample(-8).x, 0.02706554, accuracy: 1e-7)
        XCTAssertEqual(curve.sample(-4).y, 0.01049561, accuracy: 1e-7)
        XCTAssertEqual(curve.sample(-32), curve.sample(-20))
        XCTAssertEqual(curve.sample(20), curve.sample(11.875))
        // Only the camera's baseline controls the taper. Keep the 1.25 stop
        // exposure edit fixed as the baseline crosses both boundaries.
        for (ev, scale) in [(1.5, 1.0), (2, 0.5), (2.5, 0), (4, 0)] {
            facts.baselineExposure = ev
            let faded = try XCTUnwrap(ShadowResponse(try adaptive()))
            XCTAssertEqual(faded.rows, response.rows.map { $0 * scale })
        }
        facts.isMosaic = false
        XCTAssertNil(ShadowResponse(try adaptive()))
        facts.isMosaic = true
        facts.profile.toneCurve = [0, 0, 1, 1]
        XCTAssertNil(ShadowResponse(try adaptive()))
    }

    func testShadowRecoveryOnlySuppliesMissingLightOnce() throws {
        var tone = RenderPlan.AdaptiveTone(amounts: .init(shadows: 1))
        tone.shadowExposureEV = 0
        tone.shadowLevels = .init(whites: 0, blacks: 0, contrast: 0)
        let response = try XCTUnwrap(ShadowResponse(tone))
        func gain(_ measured: Double, _ recovery: Double) -> Double {
            response.curve(.zero, key: -4, p90: -3, midH: -2, midS: -3, extra: measured,
                           recovery: recovery, p99: -1) { _, _ in 0 }.sample(-4).x
        }
        XCTAssertEqual(gain(0.8, 1), gain(0, 1), accuracy: 1e-10)
        XCTAssertEqual(gain(1.5, 1), gain(0.5, 0), accuracy: 1e-10)
        XCTAssertGreaterThan(gain(1.5, 1), gain(0, 1))
        XCTAssertEqual(gain(0.75, -1), gain(0.75, 0), accuracy: 1e-10)
    }

    func testDarkShadowResponseSeparatesScatteredSamplesFromSolidBlack() {
        func response(_ banded: Bool, blue: Bool = false, offset: Double = 0, balance: Double = 1) -> Double {
            let scene = ReferenceImage(width: 128, height: 256) { x, y in
                let low = banded ? y < 16 : x % 4 == 0 && y % 4 == 0
                let value = exp2((low ? -10.0 : -4.0) + offset)
                return [value, value, low && blue ? exp2(-4 + offset) : value]
            }
            return ShadowResponse.darkResponse(scene, key: -4 + offset, p90: -2 + offset, p99: -1 + offset,
                                               spread: 0.8, exposure: offset, balance: balance)
        }
        let noisy = response(false)
        XCTAssertGreaterThan(noisy, 1)
        XCTAssertEqual(noisy, response(false, offset: -2))
        XCTAssertEqual(0.5 * noisy, response(false, balance: 0.5), accuracy: 1e-10)
        XCTAssertEqual(response(false, balance: -0.5), 0)
        XCTAssertEqual(response(false, blue: true), 0)
        XCTAssertEqual(response(true), 0)
    }

    func testQuarterTurnsPreserveDarkSampleContrast() {
        let w = 135, h = 98
        var gains = [Double]()
        for rotation in 0..<4 {
            let swap = rotation % 2 == 1
            let scene = ReferenceImage(width: swap ? h : w, height: swap ? w : h) { x, y in
                let u = [x, y, w - 1 - x, w - 1 - y][rotation]
                let v = [y, h - 1 - x, h - 1 - y, x][rotation]
                let light = (u - v) % 16 == 0 ? 0.0007 : 0.08
                return [light, light, light]
            }
            let gain = ShadowResponse.darkResponse(scene, key: -4, p90: -2, p99: -1,
                                                    spread: 0.8, exposure: 0, balance: 1)
            gains.append(gain)
        }
        XCTAssertGreaterThan(gains[0], 1)
        for gain in gains { XCTAssertEqual(gain, gains[0], accuracy: 1e-10) }
    }

    func testOverlappingShadowAndHighlightKneesKeepTheCombinedResponseIncreasing() throws {
        var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -1, shadows: 1))
        tone.shadowLevels = .init(whites: -8, blacks: -10, contrast: 0)
        tone.shadowExposureEV = 0
        let fit = try XCTUnwrap(ShadowResponse(tone))
        let middle = log2(0.18)
        for key in [-12.0, -8, -4, -2, 0] {
            for span in [0.0, 0.5, 1.5, 4, 8] {
                let p90 = key + span
                let h = middle + 0.75 * (p90 - middle - 1.5), s = (middle + key) * 0.5
                let coefficients = fit.coefficients(key: key, p90: p90, p99: p90 + 2, bright: 1.5, dark: 2, saturation: 0.4)
                let curve = fit.curve(coefficients, key: key, p90: p90, midH: h, midS: s) { base, amount in
                    let x = base - key - 1.3217
                    let rise = max(x, 0) + 0.458 * log1p(exp(-abs(x) / 0.458))
                    let shadows = 1.5 * amount * (1 - ColorPipeline.smoothstep(s - 3, s + 0.375, base))
                    return shadows - (0.0888 + 0.8017 * rise)
                }
                var minimum = Double.infinity
                var previous = -20 + curve.sample(-20).x
                for i in 1...2048 {
                    let light = Double(i) / 64 - 20
                    let value = light + curve.sample(light).x
                    minimum = min(minimum, (value - previous) * 64)
                    previous = value
                }
                XCTAssertGreaterThanOrEqual(minimum, 0.03 - 1e-10)
            }
        }
    }

    func testOpposingMaskCancelsTheMeteredShadowCorrection() {
        let scene = ReferenceImage(width: 64, height: 32) { x, _ in
            let light = exp2(Double(x) * 0.125 - 8)
            return [light, 0.8 * light, 0.4 * light]
        }
        var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.65, shadows: 0.5),
                                          local: [.init(mask: 0, value: .init(shadows: -0.5))])
        tone.shadowExposureEV = -0.25
        func render(_ weight: Float) -> [Float] {
            var output = scene
            let weights = [Float](repeating: weight, count: scene.width * scene.height)
            ReferenceRenderer.adaptiveTone(&output, tone, weight: { _ in weights }, coarse: scene)
            return output.pixels
        }
        let cancelled = render(1), active = render(0)
        tone.shadowLevels = .init(whites: 0, blacks: 0, contrast: 0)
        XCTAssertEqual(render(1), cancelled)
        XCTAssertNotEqual(render(0), active)
    }

    func testDimSubjectWithADarkTailUsesOneFrameWideCorrection() {
        func adjustment(_ highlights: Double, _ shadows: Double, exposure: Double = 0,
                        level: Double = -2.5, warm: Double? = nil, raw: Bool = true) -> Double {
            var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: highlights, shadows: shadows))
            tone.shadowExposureEV = raw ? exposure : nil
            tone.recoveryEV = warm
            let logs = (0..<100).map { Float(level + exposure - ($0 < 5 ? 7 : 0)) }
            let image = ReferenceImage(width: 10, height: 10) { x, y in
                let light = exp2(Double(logs[10 * y + x]))
                return warm == nil ? [light, light, light] : [light, light * 0.1, light * 0.1]
            }
            let m = ReferenceRenderer.adaptiveMiddles(logs)
            return ReferenceRenderer.frameRecovery(tone, coarse: image, logLight: logs, key: m.key, p90: m.p90, p99: m.p99)
        }
        for exposure in [-2.0, 0, 1.25] {
            XCTAssertEqual(adjustment(-0.68, 0, exposure: exposure), -0.68 / 3, accuracy: 1e-6)
            XCTAssertEqual(adjustment(0, 0.35, exposure: exposure), 0.35 / 3, accuracy: 1e-6)
            XCTAssertEqual(adjustment(-0.68, 0.35, exposure: exposure), -0.11, accuracy: 1e-6)
            XCTAssertEqual(adjustment(-0.68, 0.68, exposure: exposure), 0)
            // Same distribution two stops darker. A few nearly black pixels
            // cannot justify a global lift on a low-contrast subject.
            XCTAssertEqual(adjustment(0, 0.65, exposure: exposure, level: -4.5), 0)
            XCTAssertEqual(adjustment(-0.38, 0.55, exposure: exposure, level: -4.5), 0)
            XCTAssertLessThan(adjustment(-0.68, 0.35, exposure: exposure, level: -4.5), 0)
            XCTAssertEqual(adjustment(0, 0.35, exposure: exposure, level: -4, warm: 0.4), 0.4, accuracy: 1e-6)
        }
        // Starting at −3, a +1.25 edit meters the warm lift at −2.375 stops.
        let weight = 1 - ColorPipeline.smoothstep(-3, 0.6, -2.375)
        XCTAssertEqual(adjustment(0, 0.35, exposure: 1.25, level: -3, warm: 0.4), 0.4 * weight, accuracy: 1e-6)
        XCTAssertEqual(adjustment(-1, 0, level: -3, warm: -0.8), -0.8, accuracy: 1e-6)
        XCTAssertEqual(adjustment(-1, 0, raw: false), 0)
        XCTAssertEqual(adjustment(-1, 0, level: -1), 0)
        XCTAssertEqual(adjustment(-1, 0, level: -6), -0.05, accuracy: 1e-6)
    }

    func testShadowMeterRejectsFlatLightWideContrastAndSingleBlackPixels() {
        let flat = [Float](repeating: -3, count: 1000)
        for light in [flat, [-20] + flat, (0..<1000).map({ $0 < 500 ? Float(-9) : -2 })] {
            let m = ReferenceRenderer.adaptiveMiddles(light)
            XCTAssertEqual(ReferenceRenderer.shadowTail(light, key: m.key, p90: m.p90), 0)
        }
    }

    /// Lightroom 16.0.1, process 15.4, backlit Bayer capture at ISO 100.
    /// Across both 0 EV and +1.25 EV, the linear-profile change at −6…−5
    /// stops averaged +0.78 EV. With Highlights −68, Shadows added +0.60
    /// stops relative to Highlights alone. Both exclude the bright roll-off.
    func testMeasuredBacklitShadowLiftAndItsInteractionWithHighlights() {
        let lift = ReferenceRenderer.backlitShadows
        XCTAssertEqual(0.35 * lift(-5.5, 0), 0.78, accuracy: 0.03)
        XCTAssertEqual(0.35 * lift(-5.5, -0.68), 0.60, accuracy: 0.03)
        XCTAssertEqual(lift(0, 0), 0)
        XCTAssertEqual(lift(1, -1), 0)
        XCTAssertEqual(lift(-20, 0), lift(-6, 0))
    }

    func testDeepShadowLiftStaysBoundedAndPreservesOrdering() {
        let lift = ReferenceRenderer.extraShadowLift
        let flat: [Float] = [-8, -8, -8, -8]
        XCTAssertEqual(ReferenceRenderer.brightSpread(flat, key: -8, exposure: 0), 0)
        let stops: [Float] = [-8, -8, -8, 4]
        let range = ReferenceRenderer.brightSpread(stops, key: -5, exposure: 0)
        XCTAssertEqual(range, log2((3.0 / 256 + 2) / 4) + 5, accuracy: 1e-10)
        XCTAssertEqual(range, ReferenceRenderer.brightSpread(stops.map { $0 + 1 }, key: -4, exposure: 1), accuracy: 1e-10)
        XCTAssertEqual(ReferenceRenderer.brightSpread([-12, -12, -12, 4], key: -8, exposure: 0), 5)
        XCTAssertEqual(lift(5, 4, -2.5, 0), 0)
        XCTAssertEqual(lift(5, 4, -3.5, 0), 0.625)
        XCTAssertEqual(lift(5, 4, 0, 0), 0)
        XCTAssertEqual(lift(20, 4, -20, 1.5), 0)
        XCTAssertEqual(lift(20, 4, -12, 1.5), 1.5)
        XCTAssertEqual(lift(20, 4, -10, 1.5), 3)
        XCTAssertEqual(lift(-2, 2, -8, 1.5), 0)
        // Both limits and the soft knee must preserve the order of a ramp.
        for anchor in stride(from: -8.0, through: -1, by: 0.5) {
            var previous = -Double.infinity
            for value in stride(from: -20.0, through: 2, by: 0.02) {
                let ordinary = 1.5 * (1 - ColorPipeline.smoothstep(-7, -3.625, value))
                let extra = lift(anchor - value, 4, value, ordinary)
                XCTAssertTrue((0...3.0).contains(extra))
                let result = value + ordinary + extra
                XCTAssertGreaterThan(result, previous)
                previous = result
            }
        }
    }

    func testLoweringShadowsMetersTheCaptureSeparatelyFromHighlightRecovery() throws {
        var facts = try phone()
        facts.noise = [NoiseModel(scale: 0.001, offset: 0.000003)]
        facts.baselineExposure = 1
        let defaults = PhotoDefaults(temperature: 2500, tint: 0)
        var state = EditingState(defaults: defaults)
        func tone() throws -> RenderPlan.AdaptiveTone {
            let plan = RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts)
            return try XCTUnwrap(plan.stages.compactMap { stage in
                if case .adaptiveTone(let value) = stage { return value }
                return nil
            }.first)
        }
        try state.set(["Shadows2012": -100])
        let negative = try tone()
        XCTAssertNil(negative.recoveryEV)
        XCTAssertEqual(negative.shadowBaselineEV, 1)
        XCTAssertNil(ShadowResponse(negative))
        XCTAssertEqual(try XCTUnwrap(negative.shadowDarkening), 1.5, accuracy: 1e-10)
        try state.set(["Temperature": 8000, "Exposure2012": -2, "Shadows2012": -35])
        XCTAssertEqual(try tone().shadowDarkening, negative.shadowDarkening)
        try state.set(["Highlights2012": -25])
        XCTAssertNil(try tone().shadowDarkening)
        try state.set(["Highlights2012": 10])
        facts.noise = []
        XCTAssertNil(try tone().shadowDarkening)
        facts.noise = [NoiseModel(scale: 0.001, offset: 0.000003)]
        facts.isMosaic = false
        XCTAssertNil(try tone().shadowDarkening)
    }

    func testShadowSignalIsMeasuredBeforeCameraAndUserGain() {
        let signal = ShadowResponse.recordedLight
        XCTAssertEqual(signal(-5, 0, 2), 0)
        XCTAssertEqual(signal(-4, 0, 2), 1)
        XCTAssertEqual(signal(-4.5, 0, 2), 0.5)
        for exposure in [-3.0, 0.0, 2.0] {
            for gain in [0.0, 1.0, 3.5] {
                XCTAssertEqual(signal(-6.5 + exposure + gain, exposure, gain), 0.5)
            }
        }
    }

    func testFlatDarkSubjectsDoNotTakeTwoExposureCorrections() {
        let scene = ReferenceImage(width: 8, height: 8) { _, _ in [0.01, 0.01, 0.01] }
        func lift(_ ev: Double, _ amount: Double) -> Double {
            ShadowResponse.darkResponse(scene, key: -6 + ev, p90: -5 + ev, p99: -4 + ev,
                                        spread: 0.2, exposure: ev, balance: amount)
        }
        XCTAssertEqual(lift(0, 1), -0.875, accuracy: 1e-9)
        XCTAssertEqual(lift(0, 0.25), 0)
        XCTAssertEqual(lift(-1, 1), 0)
        XCTAssertEqual(lift(-0.5, 1), 0.5 * lift(0, 1), accuracy: 1e-9)
    }

    func testWiderHighlightRecoveryNeedsNoiseColourAndHeadroom() throws {
        var facts = try phone()
        let defaults = PhotoDefaults(temperature: 2500, tint: 0)
        var state = EditingState(defaults: defaults)
        func correction() -> Double {
            let plan = RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts)
            for case .adaptiveTone(let tone) in plan.stages { return tone.recoveryEV ?? 0 }
            return 0
        }
        try state.set(["Highlights2012": -68])
        facts.noise = [NoiseModel(scale: 0.00001, offset: 1e-7)]
        XCTAssertEqual(correction(), 0)
        facts.noise = [NoiseModel(scale: 0.001, offset: 0.000003)]
        facts.baselineExposure = 1
        let recovery = correction()
        XCTAssertLessThan(recovery, -0.5)
        try state.set(["Shadows2012": 35])
        XCTAssertGreaterThan(correction(), recovery)
        XCTAssertLessThan(correction(), 0)
        facts.isMosaic = false
        XCTAssertEqual(correction(), 0)
        facts.isMosaic = true
        try state.set(["Highlights2012": 0])
        let lift = correction()
        XCTAssertGreaterThan(lift, 0)
        try state.set(["Shadows2012": 0, "Highlights2012": 68])
        XCTAssertEqual(correction(), 0)
        try state.set(["Shadows2012": -35, "Highlights2012": 0])
        XCTAssertEqual(correction(), 0)
        try state.set(["Shadows2012": 35])
        facts.noise = []
        XCTAssertEqual(correction(), 0)
        let red = ReferenceImage(width: 8, height: 8) { _, _ in [0.2, 0.04, 0.03] }
        let grey = ReferenceImage(width: 8, height: 8) { _, _ in [0.05, 0.05, 0.05] }
        XCTAssertEqual(ReferenceRenderer.recoveryWeight(red, p90: -3, key: -3), 1)
        XCTAssertEqual(ReferenceRenderer.recoveryWeight(grey, p90: -3, key: -7), 0)
        XCTAssertEqual(ReferenceRenderer.recoveryWeight(red, p90: 1, key: -4), 0)
    }

    func testHighlightRecoveryFollowsSubjectContrastInDimLight() {
        let warm = ReferenceImage(width: 8, height: 8) { _, _ in [0.125, 0.1, 0.0625] }
        func weight(_ stops: Double) -> Double {
            ReferenceRenderer.recoveryWeight(warm, p90: -3, key: -3 - stops)
        }
        XCTAssertLessThan(weight(1), weight(1.5))
        XCTAssertLessThan(weight(1.5), weight(2))
        XCTAssertEqual(weight(2), weight(6))
        XCTAssertEqual(weight(0), weight(1))
    }

    func testUnfilteredShadowProtectionIsContinuousAndBounded() throws {
        var facts = try phone()
        let defaults = PhotoDefaults(temperature: 2500, tint: 0)
        facts.baselineExposure = 1
        facts.noise = [NoiseModel(scale: 0.001, offset: 0.000003)]
        func protection(_ reduction: Double, _ highlights: Double = -68) throws -> Double {
            var state = EditingState(defaults: defaults)
            try state.set(["Highlights2012": .number(highlights), "Shadows2012": 35, "ColorNoiseReduction": .number(reduction)])
            let plan = RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts)
            for case .adaptiveTone(let tone) in plan.stages { return tone.shadowProtection ?? 0 }
            return 0
        }
        let off = try protection(0)
        XCTAssertGreaterThan(off, 0)
        XCTAssertEqual(try protection(0.5), 0.5 * off, accuracy: 1e-8)
        XCTAssertEqual(try protection(1), 0)
        XCTAssertEqual(try protection(25), 0)
        XCTAssertEqual(try protection(0, 0), 0)
        facts.isMosaic = false
        XCTAssertEqual(try protection(0), 0)
    }

    func testGlobalRecoveryCannotReverseALuminanceRamp() {
        // Bound the slope even if all three smoothsteps hit their steepest
        // point together. Sweep the entire range of the two global amounts.
        for hi in -100...0 {
            for sh in 0...100 {
                let h = Double(hi) / 100, s = Double(sh) / 100
                let limit = RenderPlan.AdaptiveTone.protectionLimit(highlights: h, shadows: s)
                let slope = 1 + 1.5 * (1.5 * h / 7 - 1.5 * s / 3.375 - limit / 2.25)
                XCTAssertGreaterThan(slope, 0)
                // The backlit curve has a wider transition. Both endpoints
                // of the blend must stay increasing at maximum strength.
                let backlit = ReferenceRenderer.backlitShadows(-6, highlights: h)
                XCTAssertGreaterThan(1 + 1.5 * (1.5 * h / 7 - backlit * s / 5.9 - limit / 2.25), 0)
            }
        }
    }

    func testExaggeratedNoiseInDaylightDoesNotChangeToneOrClipSignedColour() throws {
        var facts = try phone()
        let defaults = PhotoDefaults(temperature: 4695, tint: 32)
        var state = EditingState(defaults: defaults)
        try state.set(["Shadows2012": 60, "Highlights2012": -35])
        func plan() -> RenderPlan { RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts) }
        facts.noise = []
        let ordinary = plan()
        facts.noise = [NoiseModel(scale: 0.0132341, offset: 0.00197563)]
        XCTAssertEqual(plan(), ordinary)
    }

    func testHighGainPairUsesCaptureNoiseAcrossWhiteBalanceEdits() throws {
        var facts = try phone()
        facts.baselineExposure = 3.8
        facts.noise = [NoiseModel(scale: 0.001, offset: 0.000003)]
        let defaults = PhotoDefaults(temperature: 2500, tint: 0)
        var state = EditingState(defaults: defaults)
        func pair(_ kelvin: Double) throws -> RenderPlan.AdaptiveTone {
            try state.set(["Temperature": .number(kelvin), "Highlights2012": 60, "Shadows2012": 60])
            let plan = RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts)
            return try XCTUnwrap(plan.stages.compactMap { stage in
                if case .adaptiveTone(let tone) = stage { return tone }
                return nil
            }.first)
        }
        let warm = try pair(2500)
        XCTAssertEqual(warm.unpairedShadows, 0)
        XCTAssertEqual(warm.shadowAmplification, 1)
        XCTAssertEqual(try pair(8000).shadowAmplification, warm.shadowAmplification)
        facts.noise = []
        XCTAssertEqual(try pair(2500).shadowAmplification, 0)
    }

    func testWhiteBalanceDoesNotTurnDaylightIntoALowLightCapture() throws {
        var facts = try phone()
        func stages(captured: Double, edited: Double) throws -> [RenderPlan.Stage] {
            let defaults = PhotoDefaults(temperature: captured, tint: 0)
            var state = EditingState(defaults: defaults)
            try state.set(["Temperature": .number(edited)])
            try state.set(["Highlights2012": -55, "Shadows2012": 35])
            let plan = RenderPlan(state: state, defaults: defaults, aspect: 1, rawFacts: facts)
            if edited != captured {
                XCTAssertEqual(plan.raw.whiteBalance, .temperature(kelvin: edited, tint: 0))
            }
            return plan.stages
        }
        facts.baselineExposure = 1
        facts.noise = [NoiseModel(scale: 0.001, offset: 0.000003)]
        let standard = try stages(captured: 5000, edited: 5000)
        for stage in standard {
            switch stage {
            case .profile(let profile): XCTAssertNil(profile.blackFloorWeight)
            case .adaptiveTone(let tone): XCTAssertNil(tone.recoveryEV)
            case .toneCurve(let tone): XCTAssertNil(tone.shoulder)
            default: break
            }
        }
        XCTAssertEqual(try stages(captured: 5000, edited: 2800), standard)
        XCTAssertEqual(try stages(captured: 2800, edited: 5000), standard)
        let warm = try stages(captured: 2800, edited: 2800)
        XCTAssertNotEqual(warm, standard)
        // A well-exposed colour chart under tungsten stays on the standard response.
        facts.noise = [NoiseModel(scale: 0.0000262, offset: 0.00000035)]
        facts.baselineExposure = -0.53
        XCTAssertEqual(try stages(captured: 3080, edited: 3080), standard)
        facts.noise = [NoiseModel(scale: 0.0004, offset: 0.0000007)]
        facts.baselineExposure = 0
        let intermediate = try stages(captured: 2800, edited: 2800)
        XCTAssertNotEqual(intermediate, warm)
        XCTAssertNotEqual(intermediate, standard)
    }

    func testIlluminantBlendIsContinuousAndSpecificToApple() {
        let standard = FittedModelParameters.fitted.profile.colorLook
        XCTAssertEqual(FittedModel.colorLook(make: "SONY", kelvin: 2500).map, standard.map)
        XCTAssertEqual(FittedModel.colorLook(make: "Apple", kelvin: 5000).map, standard.map)
        var last = FittedModel.colorLook(make: "Apple", kelvin: 2800)
        XCTAssertNotEqual(last.map, standard.map)
        for t in 2801...3601 {
            let next = FittedModel.colorLook(make: "Apple", kelvin: Double(t))
            XCTAssertEqual(next.curve.count, standard.curve.count)
            XCTAssertEqual(next.curve, next.curve.sorted())
            for (a, b) in zip(last.map + [last.curve], next.map + [next.curve]) {
                XCTAssertTrue(zip(a, b).allSatisfy { abs($1 - $0) < 0.03 })
            }
            last = next
        }
        XCTAssertEqual(last.map, standard.map)
    }
}

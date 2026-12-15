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

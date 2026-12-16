import Foundation
import XCTest

@testable import OscuruCore

final class ReferenceRendererTests: XCTestCase {
    let identity: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

    func grey(_ value: Double, width: Int = 8, height: Int = 6) -> ReferenceImage {
        ReferenceImage(width: width, height: height) { _, _ in [value, value, value] }
    }

    func plan(_ stages: [RenderPlan.Stage], masks: [Mask] = []) -> RenderPlan {
        RenderPlan(raw: RenderPlan.RawDevelopment(whiteBalance: .asShot), masks: masks.map(RenderPlan.MaskPlan.init), stages: stages)
    }

    func testAPlanWithNoStagesOnlyEncodesTheOutput() {
        let out = ReferenceRenderer.render(plan([]), developed: grey(0.18), width: 8, height: 6)
        // A neutral stays neutral through the white-point adaptation, sRGB-encoded.
        for channel in 0..<3 { XCTAssertEqual(out[3, 3][channel], ColorPipeline.encode(0.18), accuracy: 2e-4) }
    }

    func testNegativeShadowsFollowTheSceneAndRemainFiniteAtBlack() {
        let values = [0.0, 0.001, 0.03, 0.18, 0.72]
        let scene = ReferenceImage(width: 50, height: 12) { x, _ in
            Array(repeating: values[x / 10], count: 3)
        }
        func develop(amount: Double) -> ReferenceImage {
            var result = scene
            let tone = RenderPlan.AdaptiveTone(amounts: .init(shadows: amount))
            ReferenceRenderer.adaptiveTone(&result, tone, weight: { _ in nil }, coarse: scene)
            return result
        }
        let full = develop(amount: -1)
        let half = develop(amount: -0.5)
        XCTAssertEqual(full[4, 6][0], 0)
        XCTAssertGreaterThan(full[14, 6][0], 0)
        XCTAssertLessThan(full[14, 6][0] / 0.001, full[34, 6][0] / 0.18)
        XCTAssertEqual(pow(half[24, 6][0], 2), 0.03 * full[24, 6][0], accuracy: 1e-8)
    }

    func testAirlightSharesTiesAtTheCutoff() {
        // Two pixels' worth of light. One is above the cutoff and three
        // differently coloured samples share the second place.
        let colours: [[Double]] = [[1, 1, 1], [1, 0.25, 0.25], [0.25, 1, 0.25], [0.25, 0.25, 1]]
        for order in [colours, Array(colours.reversed())] {
            let proxy = ReferenceImage(width: 50, height: 40) { x, y in
                y == 0 && x < 4 ? order[x] : [0, 0, 0]
            }
            let dark = ReferenceRenderer.channel(proxy) { min($0, $1, $2) }
            let light = ReferenceRenderer.airlight(proxy, dark: dark)
            XCTAssertEqual(light.color, SIMD3(repeating: 0.75))
            XCTAssertEqual(light.confidence, 0)
        }
    }

    func testASmallColouredLightCannotSetTheAirlightForTheWholeFrame() {
        let proxy = ReferenceImage(width: 101, height: 43) { x, y in
            if x == 0 && y == 0 { return [5, 2, 4] }
            if x > 40 && x < 60 && y > 10 && y < 30 { return [0.5, 0.625, 0.75] }
            return [0.1, 0.1, 0.1]
        }
        let least = ReferenceRenderer.channel(proxy) { min($0, $1, $2) }
        let dark = ReferenceRenderer.darkChannel(least, width: 101, height: 43, radius: 1)
        XCTAssertEqual(dark.first, Float(0.1))
        let light = ReferenceRenderer.airlight(proxy, dark: dark)
        XCTAssertEqual(light.color, SIMD3(0.5, 0.625, 0.75))
        XCTAssertEqual(light.confidence, 1)
    }

    func testAirlightUsesTheColourAroundAWhiteCore() {
        // The large grey background wins the dark-channel ranking. Only the
        // narrow surround still records the colour of the brighter light.
        func estimate(width: Int, side: Int, rim: [Double]) -> ReferenceRenderer.Airlight {
            let proxy = ReferenceImage(width: width, height: 160) { x, y in
                if (80..<(80 + side)).contains(x), (80..<(80 + side)).contains(y) { return [2, 2, 2] }
                if (72..<92).contains(x), (72..<92).contains(y) { return rim }
                return [0.1875, 0.1875, 0.1875]
            }
            let least = ReferenceRenderer.channel(proxy) { min($0, $1, $2) }
            let radius = Int(RenderPlan.AdaptiveTone.airlightRadius(edge: width).rounded())
            let dark = ReferenceRenderer.darkChannel(least, width: width, height: 160, radius: radius)
            return ReferenceRenderer.airlight(proxy, dark: dark)
        }
        let warm = [0.625, 0.375, 0.15625]
        // Both sides of the transition from a two- to a three-pixel radius.
        let a = estimate(width: 312, side: 4, rim: warm)
        let b = estimate(width: 313, side: 4, rim: warm)
        let blue = estimate(width: 313, side: 4, rim: Array(warm.reversed()))
        XCTAssertEqual(a.color.sum(), warm.reduce(0, +), accuracy: 1e-10)
        XCTAssertGreaterThan(a.color.x, a.color.y)
        XCTAssertGreaterThan(a.color.y, a.color.z)
        XCTAssertEqual(a.confidence, 1)
        for i in 0..<3 {
            XCTAssertEqual(a.color[i], b.color[i], accuracy: 1e-10)
            XCTAssertEqual(a.color[i], blue.color[2 - i], accuracy: 1e-10)
        }
        let isolated = estimate(width: 313, side: 1, rim: warm)
        XCTAssertEqual(isolated.color, SIMD3(repeating: 0.1875))
        XCTAssertEqual(isolated.confidence, 0)
    }

    func testAirlightSeparatesAColorCastFromCompetingLights() {
        func estimate(_ a: [Double], _ b: [Double]) -> ReferenceRenderer.Airlight {
            let image = ReferenceImage(width: 2, height: 1) { x, _ in x == 0 ? a : b }
            return ReferenceRenderer.airlight(image, dark: [0.25, 0.25])
        }
        let mixed = estimate([0.25, 0.5, 1], [0.25, 1, 0.5])
        let even = estimate([0.25, 0.75, 0.75], [0.25, 0.75, 0.75])
        XCTAssertEqual(mixed.color, even.color)
        XCTAssertEqual(even.confidence, 0.5, accuracy: 1e-10)
        XCTAssertEqual(mixed.confidence, 2.0 / 7, accuracy: 1e-10)
        XCTAssertEqual(estimate([0, 0, 1], [0, 0, 1]).confidence, 0)
        XCTAssertEqual(estimate([1, 2, 3], [1, 2, 3]).confidence, 0.25, accuracy: 1e-10)
    }

    func testLocalDehazeHasMorePositiveRangeAndStopsAtTheMeasuredAir() {
        let light = ReferenceRenderer.Airlight(color: SIMD3(0.5, 0.625, 0.75), confidence: 1)
        func adjusted(_ amount: Double) -> SIMD3<Double> {
            ReferenceRenderer.dehazed(SIMD3(repeating: 0.25), amount: amount, dark: 0.1, air: light)
        }
        XCTAssertLessThan(adjusted(1.1).y, adjusted(1).y)
        XCTAssertGreaterThan(adjusted(1).x, adjusted(1).z)
        XCTAssertEqual(adjusted(1.35), adjusted(1.1))
        XCTAssertEqual(adjusted(-1.35), adjusted(-1))
        let black = ReferenceRenderer.Airlight(color: .zero, confidence: 0)
        XCTAssertEqual(ReferenceRenderer.dehazed(.zero, amount: 1, dark: 0.1, air: black), .zero)
    }

    func testRemovingHazeDoesNotSubtractAnUndimmedVeilFromDimmedHighlights() {
        let white = ReferenceImage(width: 32, height: 24) { _, _ in [1, 1, 1] }
        func render(_ amount: Double) -> Double {
            var result = white
            let tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -1, dehaze: amount))
            ReferenceRenderer.adaptiveTone(&result, tone, weight: { _ in nil }, coarse: white)
            return result[16, 12][0]
        }
        let dimmed = render(0)
        XCTAssertGreaterThan(dimmed, 0)
        XCTAssertLessThan(dimmed, 1)
        // A flat white field equals its own airlight. No haze amount
        // should introduce contrast or change the highlight gain.
        for amount in [0.25, 1, 1.1] {
            XCTAssertEqual(render(amount), dimmed, accuracy: 1e-6)
        }
    }

    func testPositiveGlobalDehazeFollowsTheFramesBrightness() {
        let strength = RenderPlan.AdaptiveTone.dehazeStrength
        XCTAssertEqual(strength(-1.3061), exp(0.0142), accuracy: 1e-12)
        XCTAssertLessThan(strength(-2.34), strength(-0.1))
        XCTAssertEqual(strength(-30), 0.25)
        XCTAssertEqual(strength(30), 1.5)
        let global = RenderPlan.AdaptiveTone.globalDehaze
        XCTAssertEqual(global(-0.6, -3), -0.6)
        XCTAssertEqual(global(0, -3), 0)
        XCTAssertEqual(global(1, 6), 1.1)
        XCTAssertEqual(global(0.5, -2), 0.5 * strength(-2), accuracy: 1e-12)

        // A dim, hazy frame: global Dehaze removes what a whole-frame
        // mask removes at the scaled amount. Masks keep their own amounts.
        let scene = ReferenceImage(width: 48, height: 32) { x, y in
            let level = 0.02 + 0.03 * Double(x) / 48
            return y < 8 ? [0.09, 0.1, 0.11] : [level, 0.8 * level, 0.6 * level]
        }
        let light = ReferenceRenderer.channel(scene) { r, g, b in log2(Swift.max(ReferenceRenderer.luminance(r, g, b), 0x1p-20)) }
        let p90 = ReferenceRenderer.adaptiveMiddles(light).p90
        XCTAssertLessThan(strength(p90), 0.95)
        let full = [Float](repeating: 1, count: scene.width * scene.height)
        func render(_ tone: RenderPlan.AdaptiveTone) -> ReferenceImage {
            var result = scene
            ReferenceRenderer.adaptiveTone(&result, tone, weight: { _ in full }, coarse: scene)
            return result
        }
        let global60 = render(RenderPlan.AdaptiveTone(amounts: .init(dehaze: 0.6)))
        let masked = render(RenderPlan.AdaptiveTone(amounts: .init(), local: [.init(mask: 0, value: .init(dehaze: 0.6 * strength(p90)))]))
        let unscaled = render(RenderPlan.AdaptiveTone(amounts: .init(), local: [.init(mask: 0, value: .init(dehaze: 0.6))]))
        var moved = 0.0
        for i in 0..<global60.pixels.count {
            XCTAssertEqual(global60.pixels[i], masked.pixels[i], accuracy: 1e-6)
            moved = Swift.max(moved, Double(abs(unscaled.pixels[i] - global60.pixels[i])))
        }
        XCTAssertGreaterThan(moved, 1e-4)
    }

    func testEvenAnOverestimatedVeilLeavesSomeOfTheStrongestChannel() {
        let light = ReferenceRenderer.Airlight(color: SIMD3(1.0, 0.9, 0.8), confidence: 1)
        for level in [1e-7, 0.002, 0.06, 0.25, 0.48, 0.6, 1, 4] {
            for tint in [1.0, 0.2] {
                let c = SIMD3<Double>(level, level * tint, level * tint)
                for amount in [0.25, 1, 1.1, 2] {
                    let result = ReferenceRenderer.dehazed(c, amount: amount, dark: 10, air: light, slope: 1)
                    XCTAssertGreaterThanOrEqual(result.max(), 0.00999 * level)
                    XCTAssertGreaterThanOrEqual(result.min(), 0)
                    XCTAssertTrue(result.max().isFinite)
                }
            }
        }
    }

    func testDehazePreservesClearPixelsAndBoundsSaturation() {
        let light = ReferenceRenderer.Airlight(color: SIMD3(0.6, 0.7, 0.8), confidence: 1)
        let rgb = SIMD3<Double>(1.2, 0.4, 0.1)
        for amount in [-1.0, 0, 1] {
            XCTAssertEqual(ReferenceRenderer.dehazed(rgb, amount: amount, dark: 0, air: light), rgb)
        }
        let clear = ReferenceRenderer.dehazed(rgb, amount: 1, dark: 0.6, air: light)
        XCTAssertGreaterThan(clear.x, 1)
        XCTAssertGreaterThan(clear.x, clear.y)
        XCTAssertGreaterThan(clear.y, clear.z)
        XCTAssertEqual(clear.z / clear.x, 0.392 * rgb.z / rgb.x, accuracy: 1e-10)
        let hazy = ReferenceRenderer.dehazed(rgb, amount: -1, dark: 0.6, air: light)
        let half = ReferenceRenderer.dehazed(rgb, amount: -0.5, dark: 0.6, air: light)
        for c in 0..<3 {
            XCTAssertEqual(half[c] * half[c], rgb[c] * hazy[c], accuracy: 1e-10)
        }
    }

    func testClippingOneChannelLeavesTheOthersAlone() {
        for space in [RenderPlan.Output.Space.displayP3, .sRGB] {
            let inverse = ProfileTables.toProPhoto(space == .displayP3 ? 3 : 0)
            for red in [-0.1, 1.4] {
                let light = ReferenceImage(width: 1, height: 1) { _, _ in
                    ProfileTables.times(inverse, [red, 0.25, 0.1])
                }
                let pixel = ReferenceRenderer.output(light, space: space)[0, 0]
                XCTAssertEqual(pixel[0], red < 0 ? 0 : 1, accuracy: 1e-6)
                XCTAssertEqual(pixel[1], ColorPipeline.encode(0.25), accuracy: 1e-6)
                XCTAssertEqual(pixel[2], ColorPipeline.encode(0.1), accuracy: 1e-6)
            }
        }
    }

    func testGeometryFollowsFlipsAndCrops() {
        // A ramp across: value = column.
        let ramp = ReferenceImage(width: 16, height: 8) { x, _ in [Double(x), 0, 0] }
        var crop = Crop()
        crop.flipHorizontal = true
        let flipped = RenderPlan.geometry(crop, aspect: 2)
        let out = ReferenceRenderer.resample(ramp, geometry: flipped, width: 16, height: 8)
        XCTAssertEqual(out[0, 4][0], 15, accuracy: 1e-6)
        XCTAssertEqual(out[15, 4][0], 0, accuracy: 1e-6)

        var left = Crop()
        left.width = 0.5
        let half = RenderPlan.geometry(left, aspect: 2)
        XCTAssertEqual(half.outputAspect, 1, accuracy: 1e-9)
        let cropped = ReferenceRenderer.resample(ramp, geometry: half, width: 8, height: 8)
        XCTAssertEqual(cropped[0, 4][0], 0, accuracy: 1e-6)
        XCTAssertEqual(cropped[7, 4][0], 7, accuracy: 1e-6)
    }

    func testAQuarterTurnMovesTheTopToTheRight() {
        let rows = ReferenceImage(width: 8, height: 4) { _, y in [Double(y), 0, 0] }
        var crop = Crop()
        crop.rotation = 90
        let turned = RenderPlan.geometry(crop, aspect: 2)
        XCTAssertEqual(turned.outputAspect, 0.5, accuracy: 1e-9)
        let out = ReferenceRenderer.resample(rows, geometry: turned, width: 4, height: 8)
        // Turned clockwise: the source's top row (0) is now the right-hand column.
        XCTAssertEqual(out[3, 4][0], 0, accuracy: 1e-6)
        XCTAssertEqual(out[0, 4][0], 3, accuracy: 1e-6)
    }

    func testShrinkingAveragesInsteadOfSkipping() {
        // A fine checkerboard shrinks to its mean grey, not to one of its squares.
        let checks = ReferenceImage(width: 32, height: 32) { x, y in (x + y) % 2 == 0 ? [1, 1, 1] : [0, 0, 0] }
        let out = ReferenceRenderer.resample(checks, geometry: RenderPlan.Geometry(outputAspect: 1, homography: identity), width: 4, height: 4)
        XCTAssertEqual(out[1, 1][0], 0.5, accuracy: 0.02)
    }

    func testLocalExposureFollowsItsMask() {
        var area = MaskArea(type: "radial")
        area.width = 0.5
        area.height = 0.5
        area.feather = 0
        let stages: [RenderPlan.Stage] = [.exposure(RenderPlan.Exposure(gain: 1, local: [RenderPlan.Local(mask: 0, value: [2, 2, 2])]))]
        let out = ReferenceRenderer.renderLinear(plan(stages, masks: [Mask(area: area)]), developed: grey(0.1, width: 20, height: 20), width: 20, height: 20)
        XCTAssertEqual(out[10, 10][0], 0.2, accuracy: 1e-6)
        XCTAssertEqual(out[0, 0][0], 0.1, accuracy: 1e-6)
    }

    func testMasksJoinCutAndInvert() {
        func area(_ type: String, from: [Double], to: [Double]) -> MaskArea {
            var area = MaskArea(type: type)
            area.from = from
            area.to = to
            return area
        }
        // Full on the left half, nothing on the right.
        let left = area("linear", from: [0.45, 0.5], to: [0.55, 0.5])
        let linear = ReferenceRenderer.mask(Mask(area: left), width: 20, height: 4, measured: nil, inputs: .init())
        XCTAssertEqual(linear[2 * 20 + 2], 1)
        XCTAssertEqual(linear[2 * 20 + 17], 0)

        var cut = Mask(area: MaskArea(type: "frame"))
        cut.subtract = [left]
        let subtracted = ReferenceRenderer.mask(cut, width: 20, height: 4, measured: nil, inputs: .init())
        XCTAssertEqual(subtracted[2 * 20 + 2], 0)
        XCTAssertEqual(subtracted[2 * 20 + 17], 1)

        var inverted = Mask(area: left)
        inverted.invert = true
        XCTAssertEqual(ReferenceRenderer.mask(inverted, width: 20, height: 4, measured: nil, inputs: .init()), subtracted)

        var shrunk = Mask(area: left)
        shrunk.grow = -0.1
        let smaller = ReferenceRenderer.mask(shrunk, width: 20, height: 4, measured: nil, inputs: .init(), proxyEdge: 20)
        XCTAssertEqual(smaller[2 * 20 + 9], 0)
        XCTAssertEqual(smaller[2 * 20 + 4], 1)
    }

    func testBrushStrokesAndOutlinesCoverWhatTheyDraw() {
        // A soft edge follows a Gaussian-blurred straight edge: half strength on the edge itself.
        var soft = MaskArea(type: "outline")
        soft.points = [[0.5, -0.5], [1.5, -0.5], [1.5, 1.5], [0.5, 1.5]]
        soft.feather = 0.1
        let edge = ReferenceRenderer.mask(Mask(area: soft), width: 100, height: 10, measured: nil, inputs: .init())
        XCTAssertEqual(Double(edge[5 * 100 + 49] + edge[5 * 100 + 50]) / 2, 0.5, accuracy: 1e-6)
        XCTAssertEqual(Double(edge[5 * 100 + 55]), 0.5 * erfc(-5.5 / (5 * 2.0.squareRoot())), accuracy: 1e-6)

        var brush = MaskArea(type: "brush")
        brush.strokes = [[[0.1, 0.5], [0.9, 0.5]]]
        brush.size = 0.1
        brush.feather = 0
        let stroke = ReferenceRenderer.mask(Mask(area: brush), width: 40, height: 40, measured: nil, inputs: .init())
        XCTAssertEqual(stroke[20 * 40 + 20], 1, accuracy: 0.01)
        XCTAssertEqual(stroke[5 * 40 + 20], 0)

        var outline = MaskArea(type: "outline")
        outline.points = [[0.25, 0.25], [0.75, 0.25], [0.75, 0.75], [0.25, 0.75]]
        outline.feather = 0
        let square = ReferenceRenderer.mask(Mask(area: outline), width: 40, height: 40, measured: nil, inputs: .init())
        XCTAssertEqual(square[20 * 40 + 20], 1)
        XCTAssertEqual(square[2 * 40 + 2], 0)
    }

    func testFoundAreasAndDepthComeFromThePhoto() {
        let matte = ReferenceMatte(width: 2, height: 1, values: [1, 0])
        let inputs = ReferenceRenderer.MaskInputs(matte: { _ in matte }, depth: ReferenceMatte(width: 1, height: 2, values: [0, 1]))
        let subject = ReferenceRenderer.mask(Mask(area: MaskArea(type: "subject")), width: 10, height: 10, measured: nil, inputs: inputs)
        XCTAssertEqual(subject[5 * 10 + 0], 1)
        XCTAssertEqual(subject[5 * 10 + 9], 0)
        var near = Mask(area: MaskArea(type: "frame"))
        near.depth = ValueRange(from: 0, to: 0.3, feather: 0.05)
        let weights = ReferenceRenderer.mask(near, width: 10, height: 10, measured: nil, inputs: inputs)
        XCTAssertEqual(weights[0 * 10 + 5], 1, accuracy: 1e-6)
        XCTAssertEqual(weights[9 * 10 + 5], 0, accuracy: 1e-6)
        // Without a depth estimate a depth band is empty.
        XCTAssertEqual(ReferenceRenderer.mask(near, width: 10, height: 10, measured: nil, inputs: .init()).max(), 0)
        // Measured: with no subject found, the background (the subject inverted) is empty too.
        var background = MaskArea(type: "subject")
        background.invert = true
        let nothing = ReferenceRenderer.MaskInputs(matte: { _ in ReferenceMatte(width: 2, height: 1, values: [0.1, 0]) })
        for found in [ReferenceRenderer.MaskInputs(), nothing] {
            XCTAssertEqual(ReferenceRenderer.mask(Mask(area: background), width: 10, height: 10, measured: nil, inputs: found).max(), 0)
        }
        XCTAssertEqual(ReferenceRenderer.mask(Mask(area: background), width: 10, height: 10, measured: nil, inputs: inputs)[5 * 10 + 9], 1)
    }

    /// Centre samples from the dark synthetic Bayer chart at the 0.25 step,
    /// Lightroom Classic 16.0.1, Adobe Color, with all detail and other tone
    /// adjustments off. Test the change from Lightroom's own base colour.
    func testGlobalContrastOnColouredPatches() {
        let levels = FittedModel.ImageLevels(p1: 0, p50: 0.146, p999: 0.98494, mean: 0.35324)
        let patches: [(base: [Double], less: [Double], more: [Double])] = [
            ([0.49672, 0.41460, 0.25702], [0.39743, 0.35343, 0.26310], [0.63995, 0.49910, 0.24857]),
            ([0.28419, 0.33032, 0.56373], [0.27543, 0.30509, 0.44597], [0.29915, 0.36544, 0.72253]),
            ([0.41102, 0.62412, 0.09637], [0.36090, 0.48016, 0.15261], [0.46969, 0.82224, 0.04407]),
            ([0.42338, 0.17446, 0.04570], [0.35365, 0.19951, 0.09754], [0.52854, 0.14747, 0.01016]),
            ([0.43329, 0.15207, 0.46329], [0.36143, 0.19868, 0.37691], [0.53626, 0.09928, 0.58969]),
            ([0.25542, 0.50284, 0.55170], [0.26262, 0.40815, 0.43498], [0.24500, 0.63120, 0.71319])
        ]
        for contrast in [-100.0, 100.0] {
            let settings = RenderPlan.Levels(whites: 0, blacks: 0, contrast: contrast)
            var error = 0.0
            for patch in patches {
                let rgb = ReferenceRenderer.toneLevels(patch.base, settings, levels)
                let expected = contrast < 0 ? patch.less : patch.more
                for c in 0..<3 { error += abs(rgb[c] - expected[c]) }
                let order = (0..<3).sorted { patch.base[$0] < patch.base[$1] }
                func fraction(_ p: [Double]) -> Double {
                    (p[order[1]] - p[order[0]]) / (p[order[2]] - p[order[0]])
                }
                XCTAssertEqual(fraction(rgb), fraction(patch.base), accuracy: 1e-10)
            }
            XCTAssertLessThan(error / Double(patches.count * 3), contrast < 0 ? 0.030 : 0.037)
        }
    }

    func testLevelLiftApproachesNeutralBlackWithoutChangingTargetLuminance() {
        let image = FittedModel.ImageLevels(p1: 0, p50: 0.146, p999: 0.98494, mean: 0.35324)
        for (whites, blacks) in [(0.0, 100.0), (-100.0, 0.0), (15.0, 43.0)] {
            let levels = RenderPlan.Levels(whites: whites, blacks: blacks, contrast: 0)
            func apply(_ p: [Double]) -> [Double] { ReferenceRenderer.toneLevels(p, levels, image) }
            let black = apply([0, 0, 0])
            if blacks == 100 { XCTAssertGreaterThan(black[0], 0) }
            for primary in 0..<3 {
                for signal in [0.0, 1e-12, 1e-8, 0.000185, 0.001, 0.05, 0.4] {
                    var p = [0.0, 0.0, 0.0]
                    p[primary] = signal
                    let y = ReferenceRenderer.prophotoLuminance(p)
                    let neutral = apply([y, y, y])
                    let result = apply(p)
                    XCTAssertEqual(ReferenceRenderer.prophotoLuminance(result), neutral[0], accuracy: 1e-12)
                    XCTAssertTrue(result.allSatisfy { $0.isFinite && $0 >= 0 })
                    if signal < 1e-7 {
                        for c in 0..<3 { XCTAssertEqual(result[c], black[c], accuracy: 1e-6) }
                    }
                    if signal == 0.000185 {
                        XCTAssertLessThan(result[primary] - result[(primary + 1) % 3], 0.005)
                    }
                }
            }
        }
    }

    /// Same six Lightroom patches as the Contrast test. The weakest channel
    /// can go to zero while the other two still carry colour.
    func testLowerBlacksOnColouredPatches() {
        let levels = FittedModel.ImageLevels(p1: 0, p50: 0.146, p999: 0.98494, mean: 0.35324)
        let settings = RenderPlan.Levels(whites: 0, blacks: -100, contrast: 0)
        let patches: [(base: [Double], lowered: [Double])] = [
            ([0.49672, 0.41460, 0.25702], [0.40567, 0.31303, 0.15398]),
            ([0.28419, 0.33032, 0.56373], [0.18149, 0.22645, 0.48497]),
            ([0.41102, 0.62412, 0.09637], [0.30325, 0.55178, 0.01924]),
            ([0.42338, 0.17446, 0.04570], [0.30745, 0.06644, 0.00000]),
            ([0.43329, 0.15207, 0.46329], [0.33409, 0.06351, 0.36656]),
            ([0.25542, 0.50284, 0.55170], [0.15520, 0.41478, 0.47002])
        ]
        var error = 0.0
        for patch in patches {
            let rgb = ReferenceRenderer.toneLevels(patch.base, settings, levels)
            for c in 0..<3 { error += abs(rgb[c] - patch.lowered[c]) }
        }
        XCTAssertLessThan(error / Double(patches.count * 3), 0.011)
    }

    func testToneCurvesKeepHues() {
        let curve = RenderPlan.table(.sRGB) { pow($0, 0.5) }
        let p = ReferenceRenderer.rgbTone([0.4, 0.1, 0.2], curve.evaluate)
        XCTAssertEqual(p[0], 0.4.squareRoot(), accuracy: 1e-3)
        XCTAssertEqual(p[1], 0.1.squareRoot(), accuracy: 1e-3)
        XCTAssertEqual((p[2] - p[1]) / (p[0] - p[1]), (0.2 - 0.1) / (0.4 - 0.1), accuracy: 1e-9)
    }

    /// Orange patches of a synthetic Bayer exposure ladder, Adobe Color at +1.25 EV,
    /// detail and other adjustments zero. Input after our profile, target green
    /// from the centres of Lightroom's 16-bit ProPhoto patches, decoded to linear.
    func testFittedRawCurveFollowsTheWarmRamp() throws {
        let plan = RenderPlan(state: EditingState(), defaults: PhotoDefaults(), aspect: 1, camera: "")
        guard case .toneCurve(let tone) = plan.stages.last else { return XCTFail("Missing fitted RAW tone") }
        let knee = try XCTUnwrap(tone.greenKnee)
        let patches: [([Double], Double)] = [
            ([0.409462, 0.174828, 0.081472], 0.43436),
            ([0.589396, 0.251703, 0.117319], 0.56791),
            ([0.818924, 0.349656, 0.162943], 0.69084),
            ([1.113361, 0.475438, 0.221557], 0.79389),
            ([1.408844, 0.601510, 0.280267], 0.85955),
            ([1.637848, 0.699312, 0.325886], 0.89557),
        ]
        for (input, green) in patches {
            let result = ReferenceRenderer.rgbTone(input, tone.curve.evaluate, greenKnee: knee)
            XCTAssertEqual(result[1], green, accuracy: 0.04)
        }
    }

    func testWarmResponseStaysMonotoneAndMeetsTheHueLineAtTies() {
        let curve = RenderPlan.baseToneCurve(FittedModel.colorLook(tungstenWeight: 0))
        for shoulder in [0.0, 0.8] {
            for blue in [-0.05, 0, 0.25] {
                var previous = -1.0
                for i in 0...1024 {
                    let p = [1.25, blue + (1.25 - blue) * Double(i) / 1024, blue]
                    let normal = ReferenceRenderer.rgbTone(p, curve.evaluate, shoulder: shoulder)
                    let warm = ReferenceRenderer.rgbTone(p, curve.evaluate, shoulder: shoulder, greenKnee: 0.035)
                    XCTAssertEqual(warm[0], normal[0])
                    XCTAssertEqual(warm[2], normal[2])
                    XCTAssertGreaterThanOrEqual(warm[1], previous - 1e-12)
                    XCTAssertLessThanOrEqual(warm[1], max(normal[1], curve.evaluate(p[1])) + 1e-12)
                    if i == 0 || i == 1024 { XCTAssertEqual(warm, normal) }
                    previous = warm[1]
                }
            }
        }
        for p in [[0.4, 0.4, 0.4], [0.2, 0.4, 0.8], [0.8, 0.2, 0.4], [0.4, 0.8, 0.2], [0.8, 0.4, 0], [1, 0.5, 0.05], [1, 0.5, -0.02]] {
            XCTAssertEqual(ReferenceRenderer.rgbTone(p, curve.evaluate, greenKnee: 0.035), ReferenceRenderer.rgbTone(p, curve.evaluate))
        }
    }

    func testAnIdentityCubeChangesNothing() {
        for encoding in [RenderPlan.Encoding.sRGB, .gamma18] {
            let n = 17
            var values: [Float] = []
            for b in 0..<n {
                for g in 0..<n {
                    for r in 0..<n { values += [r, g, b].map { Float(Double($0) / Double(n - 1)) } }
                }
            }
            let cube = RenderPlan.Cube(size: n, input: encoding, output: encoding, values: values)
            let out = ReferenceRenderer.lookup(cube, [0.03, 0.5, 0.91])
            XCTAssertEqual(out[0], 0.03, accuracy: 1e-6)
            XCTAssertEqual(out[1], 0.5, accuracy: 1e-6)
            XCTAssertEqual(out[2], 0.91, accuracy: 1e-6)
        }
    }

    func testAdaptiveMiddlesFollowTheMeanAndLowerRankOfTheNinetiethPercentile() {
        let m = log2(0.18)
        let flat = ReferenceRenderer.adaptiveMiddles([Float](repeating: Float(m), count: 100))
        XCTAssertEqual(flat.highlights, m - 1.125, accuracy: 1e-6)
        XCTAssertEqual(flat.shadows, m, accuracy: 1e-6)
        let mixed = ReferenceRenderer.adaptiveMiddles([2, -1, -20, -1, 0, -4, -2, -1, -1, -2])
        XCTAssertEqual(mixed.highlights, m + 0.75 * (0 - m - 1.5), accuracy: 1e-6)
        XCTAssertEqual(mixed.shadows, (m - 3) / 2, accuracy: 1e-6)
    }

    func testHighlightTailUsesLowerRanksAndCanExcludeOneHotPixel() {
        let single = ReferenceRenderer.adaptiveMiddles([-5])
        XCTAssertEqual(single.p90, -5)
        XCTAssertEqual(single.p99, -5)
        let tail = ReferenceRenderer.adaptiveMiddles([Float](repeating: -4, count: 95) + [1, 1, 1, 1, 8])
        XCTAssertEqual(tail.p90, -4)
        XCTAssertEqual(tail.p99, 1)
        let outlier = ReferenceRenderer.adaptiveMiddles([Float](repeating: -4, count: 99) + [8])
        XCTAssertEqual(outlier.p99, -4)
    }

    func testSparseLightsCanReachTheShoulderEvenWhenTheFrameIsDark() {
        let night = ReferenceImage(width: 128, height: 96) { x, y in
            let level = y < 8 ? (x < 64 ? 0.125 : 0.25) : 1.0 / 1024
            return [level, level, level]
        }
        var image = night
        let tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -1))
        ReferenceRenderer.adaptiveTone(&image, tone, weight: { _ in nil }, coarse: night)
        XCTAssertGreaterThan(image[32, 3][0], image[32, 48][0])
        XCTAssertGreaterThan(image[96, 3][0], image[32, 3][0])
        XCTAssertLessThan(image[96, 3][0], 0.25 / 8)
    }

    func testLoweringExposureDoesNotTurnAFlatSubjectIntoDeepShadows() {
        let level = 1.0 / 64
        let scene = grey(level)
        func stops(_ ev: Double?, global: Double = 1, local: Double = 0) -> Double {
            var result = scene
            var tone = RenderPlan.AdaptiveTone(amounts: .init(shadows: global))
            tone.shadowExposureEV = ev
            tone.local = [.init(mask: 0, value: .init(shadows: local))]
            let mask = [Float](repeating: 1, count: scene.width * scene.height)
            ReferenceRenderer.adaptiveTone(&result, tone, weight: { _ in mask }, coarse: scene)
            return log2(result[3, 3][0] / level)
        }
        let lift = stops(-2)
        XCTAssertGreaterThan(lift, 0)
        XCTAssertLessThan(lift, 0.2)
        XCTAssertGreaterThan(stops(0), 0.9)
        XCTAssertEqual(stops(0), stops(nil), accuracy: 1e-6)
        XCTAssertEqual(stops(-2, local: -1), 0, accuracy: 1e-6)
        XCTAssertEqual(stops(-2, global: 0, local: 1), stops(nil), accuracy: 1e-6)
        XCTAssertEqual(stops(-2, local: -0.5), 0.5 * lift, accuracy: 1e-6)
    }

    func testShadowsLiftTheDarkAndLeaveTheBright() {
        let halves = ReferenceImage(width: 40, height: 10) { x, _ in x < 20 ? [0.01, 0.01, 0.01] : [0.9, 0.9, 0.9] }
        var image = halves
        let imageCoarse = ReferenceRenderer.proxy(image, edge: 1024)
        ReferenceRenderer.adaptiveTone(&image, RenderPlan.AdaptiveTone(amounts: .init(shadows: 1)), weight: { _ in nil }, coarse: imageCoarse)
        XCTAssertGreaterThan(image[5, 5][0], 0.015)
        XCTAssertEqual(image[35, 5][0], 0.9, accuracy: 0.01)
    }

    func testPositiveClarityPreservesUniformColoursAndSignedSamples() {
        for (width, height) in [(1, 1), (2, 1), (1, 13), (31, 37)] {
            let frame = ReferenceImage(width: width, height: height) { _, _ in [-0.01, 0.21, 0.6] }
            var changed = frame
            ReferenceRenderer.adaptiveTone(
                &changed, RenderPlan.AdaptiveTone(amounts: .init(clarity: 1)), weight: { _ in nil }, coarse: frame)
            for i in frame.pixels.indices {
                XCTAssertEqual(changed.pixels[i], frame.pixels[i], accuracy: 1e-6)
            }
        }
    }

    func testPositiveClarityBoostsDetailWithinAnExposureBand() {
        // Equal fractional texture in two patches six stops apart. The transition
        // between the patches should not also gain six stops of local contrast.
        let frame = ReferenceImage(width: 128, height: 32) { x, y in
            let light = x < 64 ? 0.01 : 0.64
            let detail = (x + y).isMultiple(of: 2) ? 1.04 : 0.96
            return Array(repeating: light * detail, count: 3)
        }
        var result = frame
        ReferenceRenderer.adaptiveTone(
            &result, RenderPlan.AdaptiveTone(amounts: .init(clarity: 1)), weight: { _ in nil }, coarse: frame)
        for x in [24, 96] {
            let ratio = result[x, 16][0] / result[x + 1, 16][0]
            XCTAssertGreaterThan(ratio, 1.12)
            XCTAssertLessThan(ratio, 1.22)
        }
        XCTAssertTrue(result.pixels.allSatisfy { $0.isFinite && $0 > 0 })
        XCTAssertLessThan(result[64, 16][0] / result[63, 16][0], 95)
    }

    func testPositiveClarityAddsAFrameScaleResponsePastItsStart() {
        XCTAssertEqual(Clarity.percentiles((0...100).map(Float.init)).0, 1)
        XCTAssertEqual(Clarity.percentiles((0...100).map(Float.init)).1, 50)
        XCTAssertEqual(Clarity.percentiles([4, 0, 2]).2, 3.96, accuracy: 1e-6)
        XCTAssertEqual(Clarity.statisticLevel(1024, 683), 3)
        XCTAssertEqual(Clarity.statisticLevel(100, 60), 0)
        // A bright window in a dim room: light changes at the scale of the frame.
        let room = ReferenceImage(width: 160, height: 120) { x, y in
            let window = (40..<90).contains(x) && (20..<70).contains(y)
            let level = window ? 0.7 : 0.03 + 0.02 * Double(y) / 120
            let grain = (x * 7 + y * 3) % 5 == 0 ? 1.05 : 1.0
            return Array(repeating: level * grain, count: 3)
        }
        let light = ReferenceRenderer.channel(room) { r, g, b in log2(Swift.max(ReferenceRenderer.luminance(r, g, b), 0x1p-20)) }
        let plain = Clarity.analyse(light, width: room.width, height: room.height, frame: false)
        let full = Clarity.analyse(light, width: room.width, height: room.height, frame: true)
        XCTAssertEqual(plain.detail, full.detail)
        XCTAssertTrue(plain.frame.isEmpty)
        XCTAssertEqual(full.frame.count, room.width * room.height)
        XCTAssertTrue(full.frame.allSatisfy(\.isFinite))
        XCTAssertGreaterThan(full.frame.max()! - full.frame.min()!, 0.05)
        // Only the part past `frameStart` adds it, so Clarity 8 renders as before.
        func render(_ clarity: Double) -> ReferenceImage {
            var image = room
            ReferenceRenderer.adaptiveTone(&image, RenderPlan.AdaptiveTone(amounts: .init(clarity: clarity)), weight: { _ in nil }, coarse: room)
            return image
        }
        let at = render(Clarity.frameStart), past = render(0.6)
        for (x, y) in [(10, 100), (60, 40), (150, 10)] {
            let i = y * room.width + x
            // Past the start, the frame response adds (c − start) · F stops on top of the ordinary detail.
            let ordinary = log2(Double(at[x, y][0]) / room[x, y][0]) / Clarity.frameStart * 0.6
            let added = log2(Double(past[x, y][0]) / room[x, y][0]) - ordinary
            XCTAssertEqual(added, (0.6 - Clarity.frameStart) * Double(full.frame[i]), accuracy: 1e-4, "\(x), \(y)")
        }
    }

    func testClarityAndTextureLeaveAFlatPictureAlone() {
        var image = grey(0.3, width: 30, height: 20)
        let imageCoarse = ReferenceRenderer.proxy(image, edge: 1024)
        ReferenceRenderer.adaptiveTone(&image, RenderPlan.AdaptiveTone(amounts: .init(clarity: 1, texture: 1)), weight: { _ in nil }, coarse: imageCoarse)
        XCTAssertEqual(image[15, 10][0], 0.3, accuracy: 1e-6)
    }

    func testSharpeningFollowsThePresetAndLeavesAFlatFieldAlone() {
        var detail = RenderPlan.Detail(sharpen: 80.0 / 150, radius: 0.55 / 1024)
        let preview = FittedModel.sharpening(detail, longEdge: 1024)
        XCTAssertEqual(preview.gain, 0.494, accuracy: 1e-6)
        XCTAssertEqual(preview.threshold, 0)
        detail.sharpenRadius = 3
        detail.sharpenDetail = 100
        detail.edgeMasking = 100
        let full = FittedModel.sharpening(detail, longEdge: 4096)
        XCTAssertEqual(full.sigma, 1.8, accuracy: 1e-6)
        XCTAssertGreaterThan(full.threshold, 0)
        XCTAssertEqual(preview.nativeWeight, 0)
        XCTAssertEqual(full.nativeWeight, 1)
        detail.sharpenDetail = 0
        XCTAssertGreaterThan(FittedModel.sharpening(detail, longEdge: 4096).sigma, full.sigma)
        var flat = grey(0.3, width: 40, height: 20)
        ReferenceRenderer.detail(&flat, detail, weight: { _ in nil })
        XCTAssertEqual(flat[15, 5][0], 0.3, accuracy: 1e-6)
    }

    func testSharpeningPreservesTheColourOfSaturatedEdgesAndShadows() {
        let scene = ReferenceImage(width: 31, height: 7) { x, _ in
            let red = [0.0, 0.0000008, 0.03, 0.7][x % 4]
            return [red, red / 8, 0]
        }
        for masking in [0.0, 50.0] {
            var detail = RenderPlan.Detail(sharpen: 0.7, radius: 1.0 / 31)
            detail.edgeMasking = masking
            var image = scene
            ReferenceRenderer.detail(&image, detail, weight: { _ in nil })
            XCTAssertGreaterThan(image[3, 3][0], scene[3, 3][0])
            for x in 0..<image.width {
                let rgb = image[x, 3]
                XCTAssertTrue(rgb.allSatisfy { $0.isFinite && $0 >= -1e-6 })
                XCTAssertEqual(rgb[1], rgb[0] / 8, accuracy: 1e-7)
                XCTAssertEqual(rgb[2], 0)
            }
        }
        var softened = scene
        ReferenceRenderer.detail(&softened, RenderPlan.Detail(sharpen: -0.5, radius: 1.0 / 31), weight: { _ in nil })
        XCTAssertGreaterThan(softened[4, 3][0], 0, "softening can still lift pure black")
    }

    func testNativeSharpeningPreservesPositiveShadowSamplesBesideBrightEdges() {
        var detail = RenderPlan.Detail(sharpen: 95.0 / 150)
        detail.sharpenRadius = 1
        detail.sharpenDetail = 55
        detail.edgeMasking = 0
        let scene = ReferenceImage(width: 4032, height: 3) { x, _ in
            let encoded = [0.0, 0.9, 0.001, 0.9, 0.01, 0.9, 0.02, 0.9][x % 8]
            return Array(repeating: ColorPipeline.decode(encoded), count: 3)
        }
        var result = scene
        ReferenceRenderer.detail(&result, detail, weight: { _ in nil })
        XCTAssertEqual(result[8, 1][0], 0)
        for x in [10, 12, 14] {
            XCTAssertGreaterThan(result[x, 1][0], 0.99 * scene[x, 1][0])
            XCTAssertLessThanOrEqual(result[x, 1][0], scene[x, 1][0])
        }
        XCTAssertGreaterThan(result[11, 1][0], scene[11, 1][0])
    }

    func testNativeSharpeningGetsStrongerWithoutReversingAtHighContrast() {
        for contrast in [0.002, 0.05, 0.5] {
            var last = 0.0
            for amount in 0...150 {
                let detail = RenderPlan.Detail(sharpen: Double(amount) / 150)
                let response = FittedModel.sharpening(detail, longEdge: 4096)
                let change = contrast * response.gain / (1 + response.rolloff * contrast)
                XCTAssertGreaterThanOrEqual(change, last)
                last = change
            }
        }
    }

    func testSharpeningMaskRespondsToSurroundingEdges() {
        // Two centres with the same high-pass residual in encoded light. Only the second
        // is on a real edge. Using the residual itself as the mask sharpens both equally.
        let scene = ReferenceImage(width: 32, height: 7) { x, _ in
            let level = x == 8 || x == 24 ? 0.508 : x < 20 ? 0.5 : x < 24 ? 0.25 : 0.75
            return Array(repeating: ColorPipeline.decode(level), count: 3)
        }
        var detail = RenderPlan.Detail(sharpen: 0.7, radius: 1.0 / 32)
        var open = scene
        ReferenceRenderer.detail(&open, detail, weight: { _ in nil })
        let gain = open[8, 3][0] - scene[8, 3][0]
        XCTAssertGreaterThan(gain, 0)
        XCTAssertEqual(open[24, 3][0] - scene[24, 3][0], gain, accuracy: 1e-6)
        var masked = scene
        detail.edgeMasking = 50
        ReferenceRenderer.detail(&masked, detail, weight: { _ in nil })
        XCTAssertLessThan(abs(masked[8, 3][0] - scene[8, 3][0]), gain * 0.2)
        XCTAssertGreaterThan(masked[24, 3][0] - scene[24, 3][0], gain * 0.8)
    }

    func testHeavyGrainSpreadAndAdjacentPixelCorrelation() {
        let grain = FittedModel.grain(amount: 92, size: 39, frequency: 40)
        var field = grey(0.18, width: 1024, height: 48)
        ReferenceRenderer.grain(&field, grain)
        let lightness = stride(from: 0, to: field.pixels.count, by: 3).map {
            116 * (cbrt(Double(field.pixels[$0])) - cbrt(0.18))
        }
        let energy = lightness.reduce(0) { $0 + $1 * $1 }
        let lag = zip(lightness, lightness.dropFirst()).reduce(0.0) { $0 + $1.0 * $1.1 }
        XCTAssertEqual(sqrt(energy / Double(lightness.count)), 2.3, accuracy: 0.25)
        XCTAssertEqual(lag / energy, 0.14, accuracy: 0.03)
    }

    func testGrainIsTheSameEveryTimeAndCentredOnNothing() {
        let a = ReferenceRenderer.grainNoise(12.5, 7.5, cell: 2, roughness: 0.5, seed: 7)
        XCTAssertEqual(a, ReferenceRenderer.grainNoise(12.5, 7.5, cell: 2, roughness: 0.5, seed: 7))
        XCTAssertNotEqual(a, ReferenceRenderer.grainNoise(12.5, 7.5, cell: 2, roughness: 0.5, seed: 8))
        var sum = 0.0
        var squares = 0.0
        for y in 0..<200 {
            for x in 0..<200 {
                let n = ReferenceRenderer.grainNoise(Double(x) * 3.7 + 0.5, Double(y) * 3.7 + 0.5, cell: 2, roughness: 0, seed: 1)
                sum += n
                squares += n * n
            }
        }
        XCTAssertEqual(sum / 40000, 0, accuracy: 0.03)
        // Between nodes the interpolation softens it below the nodes' unit spread.
        XCTAssert((0.5...1).contains((squares / 40000).squareRoot()))
    }

    func testAVignetteDarkensCornersNotTheMiddle() {
        var image = grey(0.5, width: 30, height: 20)
        ReferenceRenderer.vignette(&image, RenderPlan.Vignette(amount: -1))
        XCTAssertEqual(image[15, 10][0], 0.5, accuracy: 5e-3)
        XCTAssertLessThan(image[0, 0][0], 0.1)
    }

    func testAPlanFromSettingsRendersAndSurvivesCoding() throws {
        var state = EditingState()
        try state.set(["Exposure2012": .number(0.5), "Shadows2012": .number(30), "Saturation": .number(20), "PostCropVignetteAmount": .number(-20), "GrainAmount": .number(20)])
        try state.setLocal(name: "sky", settings: ["mask": ["area": ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.5]]], "settings": ["LocalExposure2012": -0.5]])
        var plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1.5, camera: "")
        plan.proxyEdge = 12
        XCTAssertEqual(plan.raw.whiteBalance, .asShot)
        let kinds = plan.stages.map { stage -> String in
            switch stage {
            case .exposure: return "exposure"
            case .profile: return "profile"
            case .adaptiveTone: return "adaptiveTone"
            case .toneCurve: return "toneCurve"
            case .pointColor: return "pointColor"
            case .vignette: return "vignette"
            case .grain: return "grain"
            default: return "other"
            }
        }
        XCTAssertEqual(kinds, ["exposure", "profile", "adaptiveTone", "toneCurve", "pointColor", "vignette", "grain"])
        let decoded = try JSONDecoder().decode(RenderPlan.self, from: JSONEncoder().encode(plan))
        XCTAssertEqual(decoded, plan)

        let chart = ReferenceImage(width: 24, height: 16) { x, y in [Double(x) / 24, Double(y) / 16, 0.1] }
        let out = ReferenceRenderer.render(plan, developed: chart, width: 24, height: 16)
        XCTAssert(out.pixels.allSatisfy { (0...1).contains($0) })
        // The sky's darkening reaches the top and not the bottom.
        let top = ReferenceRenderer.renderLinear(plan, developed: grey(0.18, width: 24, height: 16), width: 24, height: 16)
        XCTAssertLessThan(top[12, 0][1], top[12, 15][1])
    }

    func testTablesPlaceTheirEntriesByTheirEncoding() {
        for encoding in [RenderPlan.TableEncoding.log2(minEV: -16, maxEV: 8), .linear(min: -1, max: 3), .gamma18, .sRGB] {
            let table = RenderPlan.table(encoding, count: 257) { $0 }
            for index in [0, 1, 2, 100, 256] { XCTAssertEqual(table.position(table.input(index)), Double(index), accuracy: 1e-9) }
            // An identity table gives back its input between entries too, up to the interpolation.
            XCTAssertEqual(table.evaluate(table.input(100)), table.input(100), accuracy: 1e-6)
        }
        let scene = RenderPlan.table(.log2(minEV: -16, maxEV: 8), count: 4097) { $0 }
        XCTAssertEqual(scene.evaluate(0.18), 0.18, accuracy: 0.18 * 1e-4)
        XCTAssertEqual(scene.evaluate(1000), 256, accuracy: 1e-3)
    }

    func testCubesInterpolateTetrahedrally() {
        // A cube of r · g · b: tetrahedral interpolation is exact along the grey diagonal and
        // linear along each path between corners.
        let n = 2
        var values: [Float] = []
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n { values += [Float(r * g * b), 0, 0] }
            }
        }
        let cube = RenderPlan.Cube(size: n, input: .linear, output: .linear, values: values)
        XCTAssertEqual(ReferenceRenderer.lookup(cube, [0.3, 0.3, 0.3])[0], 0.3, accuracy: 1e-12)
        // fr > fg > fb: 000 → 100 → 110 → 111, only the last step rises, by fb.
        XCTAssertEqual(ReferenceRenderer.lookup(cube, [0.9, 0.5, 0.2])[0], 0.2, accuracy: 1e-12)
    }

    func testTheFileLensWarpComposesWithTheRest() {
        let ramp = ReferenceImage(width: 21, height: 21) { x, y in [Double(x), Double(y), 0] }
        let flat = RenderPlan.Geometry(outputAspect: 1, homography: identity, lens: RenderPlan.WarpRectilinear(radial: [1, 0, 0, 0]))
        XCTAssertEqual(ReferenceRenderer.resample(ramp, geometry: flat, width: 21, height: 21), ReferenceRenderer.resample(ramp, geometry: RenderPlan.Geometry(outputAspect: 1, homography: identity), width: 21, height: 21))
        // Barrel correction takes the corners from farther out: the middle stays.
        let barrel = RenderPlan.Geometry(outputAspect: 1, homography: identity, lens: RenderPlan.WarpRectilinear(radial: [0.9, 0.1, 0, 0]))
        let out = ReferenceRenderer.resample(ramp, geometry: barrel, width: 21, height: 21)
        XCTAssertEqual(out[10, 10][0], 10, accuracy: 1e-9)
        XCTAssertLessThan(out[15, 10][0], 15)
    }

    func testAreaResamplingKeepsTheMean() {
        let values: [Float] = (0..<35).map { Float($0 % 7) }
        let out = ReferenceRenderer.areaResample(values, channels: 1, width: 7, height: 5, to: 3, 2)
        XCTAssertEqual(Double(out.reduce(0, +)) / 6, Double(values.reduce(0, +)) / 35, accuracy: 1e-5)
    }

    func testThePreviewAndTheExportGetTheSameAdaptiveTone() {
        // A gradient with a bright bump, at two sizes: the coarse tier sees the same picture.
        func scene(_ size: Int) -> ReferenceImage {
            ReferenceImage(width: size, height: size) { x, y in
                let u = (Double(x) + 0.5) / Double(size)
                let v = (Double(y) + 0.5) / Double(size)
                let value = 0.02 + 0.1 * u + 0.8 * exp(-pow(hypot(u - 0.6, v - 0.4) / 0.1, 2))
                return [value, value, value]
            }
        }
        let tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.8, shadows: 0.6, clarity: 0.5))
        var small = scene(32)
        var large = scene(64)
        let smallCoarse = ReferenceRenderer.proxy(small, edge: 32)
        ReferenceRenderer.adaptiveTone(&small, tone, weight: { _ in nil }, coarse: smallCoarse)
        let largeCoarse = ReferenceRenderer.proxy(large, edge: 32)
        ReferenceRenderer.adaptiveTone(&large, tone, weight: { _ in nil }, coarse: largeCoarse)
        let shrunk = ReferenceRenderer.areaResample(large.pixels, channels: 3, width: 64, height: 64, to: 32, 32)
        var worst = 0.0
        for index in stride(from: 0, to: shrunk.count, by: 3) where Double(small.pixels[index]) > 0 {
            let e = abs(log2(Double(shrunk[index]) / Double(small.pixels[index])))
            worst = max(worst, e)
        }
        // Within a twentieth of a stop everywhere.
        XCTAssertLessThan(worst, 0.05)
    }

    func testRefinedMasksSnapToThePicture() {
        // A hard circle a little larger than a bright square: snapping pulls the mask in to the square.
        let picture = ReferenceImage(width: 200, height: 200) { x, y in (50..<150).contains(x) && (50..<150).contains(y) ? [0.9, 0.9, 0.9] : [0.1, 0.1, 0.1] }
        var area = MaskArea(type: "radial")
        area.width = 0.56
        area.height = 0.56
        area.feather = 0
        var mask = Mask(area: area)
        mask.refine = 1
        let snapped = ReferenceRenderer.mask(mask, width: 200, height: 200, measured: picture, inputs: .init(), proxyEdge: 100)
        let loose = ReferenceRenderer.mask(Mask(area: area), width: 200, height: 200, measured: picture, inputs: .init())
        XCTAssertGreaterThan(loose[100 * 200 + 47], 0.5)
        XCTAssertLessThan(snapped[100 * 200 + 47], 0.5)
        XCTAssertGreaterThan(snapped[100 * 200 + 53], 0.9)
    }

    // MARK: The fitted model in the plan

    func testTheBaseIsTheFittedProfileAndCurve() {
        let plan = RenderPlan(state: EditingState(), defaults: PhotoDefaults(), aspect: 1, camera: "")
        let fitted = FittedModelParameters.fitted.profile
        for colour in [[0.18, 0.18, 0.18], [0.3, 0.1, 0.05], [0.02, 0.05, 0.2], [1.5, 0.9, 0.4]] {
            let image = ReferenceImage(width: 1, height: 1) { _, _ in colour }
            let out = ReferenceRenderer.renderLinear(plan, developed: image, width: 1, height: 1)[0, 0]
            let gain = pow(2, FittedModel.defaultExposure(make: ""))
            var p = FittedModel.RGB(colour[0] * gain, colour[1] * gain, colour[2] * gain)
            p = FittedModel.hueSatMap(FittedModel.hueSatMap(p, fitted.standard), fitted.colorLook)
            func curve(_ value: Double) -> Double { FittedModel.interp(value, fitted.curveKnots, fitted.colorLook.curve) }
            var expected = FittedModel.rgbTone(FittedModel.RGB(max(p.x, 0), max(p.y, 0), max(p.z, 0)), curve)
            if p.x > p.y, p.y > p.z, p.z > 0 {
                let gap = max(0, curve(p.y) - expected.y)
                let fraction = ColorPipeline.smoothstep(0.05, 0.20, p.z / p.x) * gap / (gap + 0.035)
                expected.y += fraction * gap
            }
            for c in 0..<3 { XCTAssertEqual(out[c], expected[c], accuracy: 2e-4) }
        }
    }

    func testPointColourIsTheFittedModelThroughACube() throws {
        var state = EditingState()
        try state.set(["Vibrance": .number(40), "SaturationAdjustmentBlue": .number(-50), "SplitToningShadowHue": .number(200), "SplitToningShadowSaturation": .number(30)])
        let cube = try XCTUnwrap(RenderPlan.pointColorCube(state))
        let settings = RenderPlan.fittedSettings(state.develop)
        var worst = 0.0
        for colour in [[0.18, 0.18, 0.18], [0.4, 0.2, 0.1], [0.05, 0.1, 0.4], [0.6, 0.55, 0.3]] {
            let looked = ReferenceRenderer.lookup(cube, colour)
            let direct = FittedModel.point(settings, FittedModel.RGB(colour[0], colour[1], colour[2]))
            for c in 0..<3 { worst = max(worst, abs(ColorPipeline.encode(looked[c]) - ColorPipeline.encode(max(0, direct[c])))) }
        }
        // Within a hundredth of the encoded range: the cube's sampling, not a different model.
        XCTAssertLessThan(worst, 0.01)
    }

    func testARawStartsAtItsMakesExposureAndTurnsGreyTheFittedWay() throws {
        func gain(_ plan: RenderPlan) -> Double? {
            for stage in plan.stages { if case .exposure(let e) = stage { return e.gain } }
            return nil
        }
        XCTAssertNil(gain(RenderPlan(state: EditingState(), defaults: PhotoDefaults(), aspect: 1)))
        let apple = try XCTUnwrap(gain(RenderPlan(state: EditingState(), defaults: PhotoDefaults(), aspect: 1, camera: "Apple")))
        XCTAssertEqual(log2(apple), FittedModel.defaultExposure(make: "Apple"), accuracy: 1e-12)

        var state = EditingState()
        try state.set(["ConvertToGrayscale": true, "GrayMixerBlue": -40])
        let cube = try XCTUnwrap(RenderPlan.pointColorCube(state, raw: true))
        let settings = RenderPlan.fittedSettings(state.develop)
        var worst = 0.0
        for colour in [[0.18, 0.18, 0.18], [0.4, 0.2, 0.1], [0.05, 0.1, 0.4]] {
            let looked = ReferenceRenderer.lookup(cube, colour)
            let direct = FittedModel.point(settings, FittedModel.RGB(colour[0], colour[1], colour[2]), raw: true)
            for c in 0..<3 { worst = max(worst, abs(ColorPipeline.encode(looked[c]) - ColorPipeline.encode(max(0, direct[c])))) }
        }
        XCTAssertLessThan(worst, 0.01)

        // A fitted black and white profile is rendered by name inside the same cube.
        state.profile = CreativeProfile(name: "B&W 11", amount: 1.2, tables: nil)
        let looked = try XCTUnwrap(RenderPlan.pointColorCube(state, raw: true))
        let colour = [0.4, 0.2, 0.1]
        let direct = FittedModel.point(settings, FittedModel.RGB(colour[0], colour[1], colour[2]), raw: true, look: "B&W 11", lookAmount: 1.2)
        let out = ReferenceRenderer.lookup(looked, colour)
        for c in 0..<3 { XCTAssertEqual(ColorPipeline.encode(out[c]), ColorPipeline.encode(max(0, direct[c])), accuracy: 0.01) }
        XCTAssertNotEqual(ReferenceRenderer.lookup(cube, colour), out)
        XCTAssertNoThrow(try CreativeProfile.parse("profile", state.profile!.json))
        XCTAssertThrowsError(try CreativeProfile.parse("profile", ["name": "Vintage 07", "amount": 1]))
    }

    func testAnUnchangedWhiteBalanceIsAsShotEvenWhenItStartsRounded() {
        let defaults = PhotoDefaults(temperature: 5234.7, tint: 3.4)
        XCTAssertEqual(RenderPlan(state: EditingState(defaults: defaults), defaults: defaults, aspect: 1, camera: "").raw.whiteBalance, .asShot)
    }

    func testAPictureThatIsNotARawKeepsItsOwnColoursAndTones() {
        let plan = RenderPlan(state: EditingState(), defaults: PhotoDefaults(), aspect: 1)
        XCTAssertEqual(plan.stages, [])
        let image = ReferenceImage(width: 2, height: 1) { x, _ in x == 0 ? [0.18, 0.1, 0.05] : [0.7, 0.8, 0.9] }
        let out = ReferenceRenderer.renderLinear(plan, developed: image, width: 2, height: 1)
        for (a, b) in zip(out.pixels, image.pixels) { XCTAssertEqual(a, b, accuracy: 1e-6) }
    }

    func testFrameAreasLieOverThePictureByTheirMasks() throws {
        var state = EditingState()
        var lower = MaskArea(type: "linear")
        lower.from = [0.5, 0.9]
        lower.to = [0.5, 0.5]
        state.frames = FrameMerge(way: .single(1), areas: [FrameMerge.Area(mask: Mask(area: lower), way: .single(2))])
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1)
        XCTAssertEqual(plan.raw.frames, FrameMerge(way: .single(1)))
        XCTAssertEqual(plan.areas, [RenderPlan.FrameArea(mask: 0, way: .single(2))])
        let base = ReferenceImage(width: 8, height: 8) { _, _ in [0.2, 0.2, 0.2] }
        let other = ReferenceImage(width: 8, height: 8) { _, _ in [0.6, 0.6, 0.6] }
        let out = ReferenceRenderer.renderLinear(plan, developed: base, areas: [other], width: 8, height: 8)
        XCTAssertEqual(out[4, 0][1], 0.2, accuracy: 1e-6)
        XCTAssertEqual(out[4, 7][1], 0.6, accuracy: 0.02)
    }

    func testManualTransformRevealsWhiteAfterExposure() throws {
        var state = EditingState()
        try state.set(["PerspectiveScale": .number(50)])
        var g = RenderPlan.geometry(state.crop, aspect: 4.0 / 3, develop: state.develop)
        // The file warp maps some covered pixels beyond the sensor. These still clamp.
        g.lens = .init(radial: [1.5, 0, 0, 0])
        let out = ReferenceRenderer.renderLinear(
            plan([.geometry(g), .exposure(.init(gain: 0.25))]), developed: grey(0.5), width: 16, height: 12)
        // Lightroom at Scale 50 leaves exactly the central quarter of the canvas covered.
        for y in 0..<12 {
            for x in 0..<16 {
                let covered = (4..<12).contains(x) && (3..<9).contains(y)
                XCTAssertEqual(out[x, y][0], covered ? 0.125 : 1, accuracy: 1e-6)
            }
        }
    }

    func testCanvasFollowsManualDistortionOnly() throws {
        var state = EditingState()
        try state.set(["LensManualDistortionAmount": .number(100)])
        let manual = RenderPlan.geometry(state.crop, aspect: 4.0 / 3, develop: state.develop)
        var file = RenderPlan.geometry(state.crop, aspect: 4.0 / 3)
        file.lens = .init(radial: manual.distortion)
        func render(_ g: RenderPlan.Geometry) -> ReferenceImage {
            ReferenceRenderer.renderLinear(plan([.geometry(g)]), developed: grey(0.25), width: 64, height: 48)
        }
        let result = render(manual)
        // The polynomial returns to unity at the corner. The top middle crosses the edge.
        XCTAssertEqual(result[32, 0], [1, 1, 1])
        XCTAssertEqual(result[0, 0][0], 0.25, accuracy: 1e-6)
        XCTAssertEqual(result[32, 24][0], 0.25, accuracy: 1e-6)
        XCTAssertEqual(render(file)[32, 0][0], 0.25, accuracy: 1e-6)
    }

    func testPerspectiveShiftInFractionsOfTheUprightFrame() {
        // Offsets from the white border on Lightroom charts at X = Y = 40.
        // An antialiased boundary can occupy part of the next pixel.
        for (width, height, left, bottom) in [(768, 512, 248, 165), (512, 768, 165, 248), (640, 640, 162, 162), (896, 448, 360, 179)] {
            let w = Double(width), h = Double(height)
            for sign in [-1.0, 1.0] {
                let m = FittedModel.perspective(x: sign * 40, y: sign * 40, imageAspect: w / h)
                XCTAssertEqual(-sign * m[2] * w, Double(left), accuracy: 1.5)
                XCTAssertEqual(sign * m[5] * h, Double(bottom), accuracy: 1.5)
            }
        }
    }

    func testTiltUsesEquivalentFocalLengthAndAnUntaggedFallback() {
        // Measured axis scale and projective term from two Lightroom exports and a line grid.
        let settings = FittedSettings(["PerspectiveHorizontal": 100])
        for (mm, scale, slope) in [(26.0, 0.757928, 0.454758), (29, 0.695760, 0.417481), (35, 0.595259, 0.357289), (105, 0.498618, 0.142429)] {
            let m = FittedModel.perspectiveMatrix(settings, focalLength35mm: mm)
            XCTAssertEqual(m[0, 0], scale, accuracy: 0.0002)
            XCTAssertEqual(m[2, 0], slope, accuracy: 0.0002)
            XCTAssertEqual(m[1, 1], 1)
        }
        let grid = FittedModel.perspectiveMatrix(settings, focalLength35mm: 35)
        for missing in [nil, 0.0, -1.0, Double.nan, Double.infinity] {
            XCTAssertEqual(FittedModel.perspectiveMatrix(settings, focalLength35mm: missing), grid)
        }
    }

    func testTransformMovesThePivotBeforeScalingAndTilting() {
        let ratio = 4.0 / 3
        let m = FittedModel.perspective(vertical: -27, horizontal: 50, rotate: 7, scale: 64, aspect: -54,
                                        x: -21, y: 14, imageAspect: ratio)
        let g = RenderPlan.Geometry(outputAspect: ratio, homography: m)
        // The shifted origin still maps to the source centre after any of these operations.
        let unit = 0.009 * hypot(ratio, 1.0) / 2
        let pivot = ReferenceRenderer.place(g, 0.5 - 21 * unit, 0.5 - 14 * unit, sourceWidth: 768, sourceHeight: 576)
        XCTAssertEqual(pivot.0, 0.5, accuracy: 1e-12)
        XCTAssertEqual(pivot.1, 0.5, accuracy: 1e-12)
        // Two independent grid combinations checked against Lightroom's checkerboard and borders.
        let centre = ReferenceRenderer.place(g, 0.5, 0.5, sourceWidth: 768, sourceHeight: 576)
        XCTAssertEqual(centre.0, 0.7174432, accuracy: 1e-6)
        XCTAssertEqual(centre.1, 0.6386738, accuracy: 1e-6)
        let n = FittedModel.perspective(vertical: 60, horizontal: -50, rotate: -6, scale: 135, aspect: 72,
                                        x: 16, y: -24, imageAspect: ratio)
        let other = RenderPlan.Geometry(outputAspect: ratio, homography: n)
        let p = ReferenceRenderer.place(other, 0.24, 0.76, sourceWidth: 768, sourceHeight: 576)
        XCTAssertEqual(p.0, 0.2676372, accuracy: 1e-6)
        XCTAssertEqual(p.1, 0.4625411, accuracy: 1e-6)
    }

    func testHorizontalTiltFollowsTheSensorOnAPortrait() throws {
        var state = EditingState()
        try state.set(["PerspectiveHorizontal": 100])
        let g = RenderPlan.geometry(state.crop, aspect: 2.0 / 3, develop: state.develop, focalLength35mm: 24, orientation: 8)
        // The Lightroom export of the rotated 24 mm frame has its contraction on the vertical axis.
        let expected = RenderPlan.Geometry(outputAspect: 2.0 / 3, homography: FittedModel.perspective(vertical: -100, imageAspect: 2.0 / 3, focalLength35mm: 24))
        for (u, v) in [(0.5, 0.5), (0.25, 0.75), (0.75, 0.25)] {
            let p = ReferenceRenderer.place(g, u, v, sourceWidth: 4000, sourceHeight: 6000)
            let q = ReferenceRenderer.place(expected, u, v, sourceWidth: 4000, sourceHeight: 6000)
            XCTAssertEqual(p.0, q.0, accuracy: 1e-10)
            XCTAssertEqual(p.1, q.1, accuracy: 1e-10)
        }
    }

    func testFractionalCanvasCoverageOnAShiftedChart() throws {
        var state = EditingState()
        try state.set(["PerspectiveX": 40])
        let g = RenderPlan.geometry(state.crop, aspect: 4.0 / 3, develop: state.develop)
        let image = ReferenceRenderer.renderLinear(plan([.geometry(g)]), developed: grey(0.25, width: 128, height: 96), width: 64, height: 48)
        // Shift 19.2 pixels. Pixel centre 18.5 is 0.7 pixels outside the source.
        XCTAssertEqual(image[17, 24][0], 1)
        XCTAssertEqual(image[18, 24][0], 0.7225, accuracy: 1e-5)
        XCTAssertEqual(image[19, 24][0], 0.25, accuracy: 1e-5)
    }

    func testLensSettingsBecomeTheFittedGeometry() throws {
        var state = EditingState()
        try state.set(["PerspectiveVertical": .number(30), "LensManualDistortionAmount": .number(40), "VignetteAmount": .number(-50)])
        let geometry = RenderPlan.geometry(state.crop, aspect: 1.5, develop: state.develop)
        let perspective = FittedModel.perspective(vertical: 30, imageAspect: 1.5)
        for (a, b) in zip(geometry.homography, perspective) { XCTAssertEqual(a, b, accuracy: 1e-12) }
        let k = FittedModel.manualDistortion(amount: 40)
        XCTAssertEqual(geometry.distortion[0], k[0], accuracy: 1e-12)
        XCTAssertEqual(geometry.distortion[1], k[0] * k[1], accuracy: 1e-12)
        let vignette = try XCTUnwrap(geometry.vignette)
        for r in [0.0, 0.5, 0.9, 1.0] {
            XCTAssertEqual(vignette.gain(r), FittedModel.vignetteGain(radius: r, amount: -50, midpoint: 50), accuracy: 1e-9)
        }
        // A perspective, like a crop, stays with its photo when a style is saved from it.
        XCTAssertNil(Look(state: state, defaults: PhotoDefaults()).settings["PerspectiveVertical"])
    }

    func testLargeFramesTakeTheirCoarseFieldsFromASmallerPass() throws {
        var state = EditingState()
        try state.set(["Shadows2012": .number(60), "Highlights2012": .number(-60)])
        var plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1)
        plan.proxyEdge = 8
        let scene = ReferenceImage(width: 40, height: 40) { x, y in
            let v = 0.02 + 0.6 * exp(-pow(hypot(Double(x) - 25, Double(y) - 15) / 8, 2))
            return [v, v, v]
        }
        // 40 px is past twice the coarse edge: its fields come from a 16 px pass.
        let large = ReferenceRenderer.renderLinear(plan, developed: scene, width: 40, height: 40)
        plan.proxyEdge = 20
        let direct = ReferenceRenderer.renderLinear(plan, developed: scene, width: 40, height: 40)
        XCTAssertEqual(large.width, 40)
        var worst = 0.0
        for index in stride(from: 0, to: large.pixels.count, by: 3) {
            worst = max(worst, abs(ColorPipeline.encode(Double(large.pixels[index])) - ColorPipeline.encode(Double(direct.pixels[index]))))
        }
        XCTAssertLessThan(worst, 0.05)
    }
}

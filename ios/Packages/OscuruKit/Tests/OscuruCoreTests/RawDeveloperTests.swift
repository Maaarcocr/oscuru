import Foundation

#if canImport(Android)
    import Android
#endif
import XCTest

@testable import OscuruCore
import RawTestFiles

final class RawDeveloperTests: XCTestCase {
    func testCameraFramingTurnsWithTheImageAndCanBeExpanded() throws {
        let image = TestRaw(width: 64, height: 48, samples: Array(repeating: 100, count: 64 * 48))
        var negative = try RawFile(data: image.data()).negative
        negative.defaultCrop = (3, 5, 56, 32)
        // A non-centred rectangle so that mirrors and rotations are distinct.
        negative.defaultUserCrop = (0.25, 0.125, 0.625, 0.75)
        let origins = [(1, 2), (2, 2), (2, 3), (1, 3), (2, 1), (3, 1), (3, 2), (2, 2)]
        for (index, point) in origins.enumerated() {
            negative.orientation = index + 1
            let facts = try RawDeveloper.layout(negative).facts
            XCTAssertEqual(facts.width, index < 4 ? 56 : 32)
            XCTAssertEqual(facts.height, index < 4 ? 32 : 56)
            let defaults = facts.photoDefaults
            var state = EditingState(defaults: defaults)
            XCTAssertEqual(state.crop.x, Double(point.0) / 8)
            XCTAssertEqual(state.crop.y, Double(point.1) / 8)
            XCTAssertEqual(state.crop.width, index < 4 ? 0.625 : 0.375)
            XCTAssertEqual(state.crop.height, index < 4 ? 0.375 : 0.625)
            try state.setCrop(["x": 0, "y": 0, "width": 1, "height": 1])
            XCTAssertEqual(state.crop, Crop())
            try state.reset(section: "crop", defaults: defaults)
            XCTAssertEqual(state.crop, defaults.framing)
        }
    }

    func testInvalidCameraFramingLeavesTheWholeImageAvailable() throws {
        let image = TestRaw(width: 64, height: 48, samples: Array(repeating: 100, count: 64 * 48))
        var negative = try RawFile(data: image.data()).negative
        for crop: (Double, Double, Double, Double) in [
            (0, 0, 1, 1), (-0.1, 0, 0.8, 1), (0, 0, 1, 1.1), (0, 0.6, 1, 0.2),
            (0, 0, 0.01, 1), (0, 0, .nan, 1), (0, 0, 1, .infinity)
        ] {
            negative.defaultUserCrop = crop
            XCTAssertNil(try RawDeveloper.layout(negative).facts.photoDefaults.framing)
        }
    }

    func testDemosaicExtendsEachPhaseFromItsNearestAvailableSite() {
        for size in [4, 5, 16, 17] {
            for i in -5..<(size + 5) {
                let expected = (0..<size).filter { ($0 - i).isMultiple(of: 2) }
                    .min { abs($0 - i) < abs($1 - i) }
                XCTAssertEqual(Demosaic.site(i, count: size), expected)
            }
        }
    }

    func testGreenSamplingLimitIsIndependentOfOrientationAndBayerLayout() {
        let w = 17
        let low: Float = 0.02, high: Float = 0.72
        for pattern in [[0, 1, 1, 2], [1, 0, 2, 1], [1, 2, 0, 1], [2, 1, 1, 0]] {
            let cfa = ColorFilterArray(rows: 2, columns: 2, colors: pattern)
            for vertical in [true, false] {
                let samples = (0..<(w * w)).map { i in
                    (vertical ? i % w : i / w).isMultiple(of: 2) ? low : high
                }
                let rgb = Demosaic.bayer(samples, width: w, height: w, cfa: cfa)
                for i in 0..<(w * w) {
                    // Opposite green phases should converge even at the border.
                    XCTAssertEqual(rgb[i * 3 + 1], 0.15693, accuracy: 0.0001)
                    let channel = cfa.color(i % w, i / w)
                    if channel != 1 { XCTAssertEqual(rgb[i * 3 + channel], samples[i], accuracy: 1e-6) }
                }
            }
        }
    }

    func testGreenSamplingLimitPreservesPointsAndResolvedStripes() {
        let w = 19, cfa = NoiseCalibration.rggb
        let point = 9 * w + 8
        for period in [0, 2, 4] {
            var mosaic = [Float](repeating: 0.02, count: w * w)
            if period == 0 { mosaic[point] = 0.72 }
            else {
                for i in mosaic.indices where !(i % w / period).isMultiple(of: 2) { mosaic[i] = 0.72 }
            }
            let rgb = Demosaic.bayer(mosaic, width: w, height: w, cfa: cfa)
            for i in mosaic.indices {
                let channel = cfa.color(i % w, i / w)
                XCTAssertEqual(rgb[3 * i + channel], mosaic[i], accuracy: 1e-6)
            }
        }
    }

    func develop(_ raw: TestRaw, _ settings: RenderPlan.RawDevelopment = RenderPlan.RawDevelopment(whiteBalance: .asShot)) throws -> ReferenceImage {
        try RawDeveloper(data: raw.data()).develop(settings)
    }

    func pixel(_ image: ReferenceImage, _ x: Int, _ y: Int) -> SIMD3<Double> {
        let i = (y * image.width + x) * 3
        return SIMD3(Double(image.pixels[i]), Double(image.pixels[i + 1]), Double(image.pixels[i + 2]))
    }

    func testAGreyDevelopsToANeutralAtItsLevel() throws {
        let width = 64, height = 48
        let raw = TestRaw(width: width, height: height, samples: TestRaw.mosaic(width: width, height: height, black: 64) { _, _ in SIMD3(repeating: 0.4) }, black: 64)
        let image = try develop(raw)
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)
        for (x, y) in [(5, 5), (32, 24), (58, 40)] {
            let p = pixel(image, x, y)
            for c in 0..<3 { XCTAssertEqual(p[c], 0.4, accuracy: 0.004, "(\(x), \(y)) channel \(c)") }
        }
    }

    /// What a camera showed beyond its file (a phone's viewfinder) brightens it after the
    /// development, which stays the file's own, and counts as its baseline exposure.
    func testTheCamerasBaselineExposureAddsToTheFiles() throws {
        let width = 64, height = 48
        let raw = TestRaw(width: width, height: height, samples: TestRaw.mosaic(width: width, height: height, black: 64) { _, _ in SIMD3(repeating: 0.2) }, black: 64)
        let facts = try RawDeveloper(data: raw.data()).facts
        let defaults = facts.photoDefaults
        var shown = defaults
        shown.baselineExposure = 1.5
        func gain(_ plan: RenderPlan) -> Double {
            for case .exposure(let step) in plan.stages { return step.gain }
            return 1
        }
        let plain = RenderPlan(state: EditingState(defaults: defaults), defaults: defaults, aspect: 1, rawFacts: facts)
        let brighter = RenderPlan(state: EditingState(defaults: shown), defaults: shown, aspect: 1, rawFacts: facts)
        XCTAssertEqual(brighter.raw, plain.raw, "developed as the file says")
        XCTAssertEqual(gain(brighter) / gain(plain), pow(2, 1.5), accuracy: 1e-9)
    }

    /// Flat noisy near-black keeps its level and colour through the demosaic: an iPhone at ISO 3200
    /// under tungsten light, where the blue photosites carry the most noise after white balance.
    func testNoisyNearBlackKeepsItsLevelAndColour() {
        let side = 512
        let noise = NoiseReductionTests.iso3200
        let knee = Demosaic.knee(for: noise)
        XCTAssertGreaterThan(knee, 0.05)
        XCTAssertEqual(Demosaic.knee(for: NoiseReduction.Model(scale: SIMD3(repeating: 1e-5), offset: SIMD3(repeating: 1e-9))), Demosaic.knee)
        for level: Float in [0.002, 0.01, 0.05] {
            let picture = NoiseCalibration.flat(
                bayer: true, side: side, mean: SIMD3(repeating: level), deviation: noise.variance(SIMD3(repeating: level)).squareRoot(), seed: 13, knee: knee)
            var rgb = [Float](repeating: 0, count: side * side * 3)
            picture.write(&rgb)
            let means = NoiseReductionTests.means(rgb, side: side, margin: 8)
            for c in 0..<3 { XCTAssertEqual(means[c], level, accuracy: 0.02 * max(level, 0.002), "channel \(c) at \(level)") }
        }
    }

    /// A correction the file requires that the developer doesn't know, or can't read, refuses the
    /// file (the app then opens it with the system's decoder); an optional one is left out.
    func testACorrectionTheFileRequiresAndTheDeveloperDoesNotKnowRefusesTheFile() throws {
        let width = 32, height = 32
        var raw = TestRaw(width: width, height: height, samples: TestRaw.mosaic(width: width, height: height) { _, _ in SIMD3(repeating: 0.2) })
        // An opcode from a later DNG version, and a FixVignetteRadial short of its five coefficients.
        let unknown = TestOpcodes.Opcode(id: 99, parameters: TestOpcodes.u32(7))
        let short = TestOpcodes.Opcode(id: 3, parameters: [0.3, 0.5, 0.5].flatMap(TestOpcodes.f64))
        for opcode in [unknown, short] {
            raw.opcodeList3 = TestOpcodes.list([opcode])
            XCTAssertThrowsError(try RawDeveloper(data: raw.data()), "opcode \(opcode.id)") { error in
                guard case RawNegative.Failure.unsupported = error else { return XCTFail("\(error)") }
            }
            var optional = opcode
            optional.optional = true
            raw.opcodeList3 = TestOpcodes.list([optional])
            let p = pixel(try develop(raw), 16, 16)
            for c in 0..<3 { XCTAssertEqual(p[c], 0.2, accuracy: 0.002, "optional opcode \(opcode.id)") }
        }
    }

    func testBaselineExposureScalesTheDevelopedLight() throws {
        let width = 32, height = 32
        var raw = TestRaw(width: width, height: height, samples: TestRaw.mosaic(width: width, height: height) { _, _ in SIMD3(repeating: 0.2) })
        raw.baselineExposure = 1
        let p = pixel(try develop(raw), 16, 16)
        for c in 0..<3 { XCTAssertEqual(p[c], 0.4, accuracy: 0.004) }
    }

    func testOrientationTurnsThePictureUpright() throws {
        // A bright square in the stored picture's top left corner.
        let width = 48, height = 32
        let samples = TestRaw.mosaic(width: width, height: height) { x, y in SIMD3(repeating: x < 12 && y < 8 ? 0.8 : 0.1) }
        let corners: [Int: (Int, Int)] = [1: (0, 0), 3: (1, 1), 6: (1, 0), 8: (0, 1)]   // where it ends up, as (right?, bottom?)
        for (orientation, corner) in corners {
            var raw = TestRaw(width: width, height: height, samples: samples)
            raw.orientation = orientation
            let image = try develop(raw)
            let quarter = orientation >= 5
            XCTAssertEqual(image.width, quarter ? height : width)
            XCTAssertEqual(image.height, quarter ? width : height)
            let x = corner.0 == 1 ? image.width - 3 : 2, y = corner.1 == 1 ? image.height - 3 : 2
            XCTAssertGreaterThan(pixel(image, x, y).y, 0.6, "orientation \(orientation)")
        }
    }

    // MARK: Developing at 1/k

    func testDarkNoisyPreviewsKeepTheFineLevels() throws {
        let width = 128, height = 96
        let samples = TestRaw.mosaic(width: width, height: height) { _, _ in SIMD3(repeating: 0.006) }
        let developer = try RawDeveloper(data: TestRaw(width: width, height: height, samples: samples).data())
        XCTAssertEqual(developer.noiseScale(2), 1)
        XCTAssertEqual(developer.noiseScale(4), 1)
        XCTAssertEqual(developer.noiseScale(8), 4)
        let settings = NoiseReductionTests.settings(luminance: 50, color: 25)
        let full = try developer.develop(settings)
        XCTAssertEqual(try developer.develop(settings, k: 2), ReferenceRenderer.blockAverage(full, 2))
        let bright = try RawDeveloper(data: noisyScene().data())
        XCTAssertEqual(bright.noiseScale(2), 2)
        XCTAssertEqual(bright.noiseScale(4), 4)
    }

    /// Previews at another balance make the coarse levels' small picture at the as-shot one
    /// (RawDeveloper.smallSettings) with the measured response chosen for it, as the photo opened
    /// as shot develops; low-light photos and exports make their own; tiles carry the whole
    /// reduction.
    /// Black and white leaves out the measured camera response, and a calibration turns the
    /// camera's primaries: at the same balance each development is the colour one times a matrix
    /// (RawDeveloper.recolouring), so a kept colour development serves them.
    func testBlackAndWhiteAndCalibrationRecolourTheColourDevelopment() throws {
        let width = 64, height = 48
        var writer = DNGWriter(width: width, height: height, colorMatrix: [
            0.881, -0.340, -0.122, -0.410, 1.289, 0.097, -0.093, 0.188, 0.479,
        ], asShotNeutral: [0.405, 1, 0.579])
        writer.make = "Apple"
        writer.model = "iPhone 18 Pro"
        writer.uniqueCameraModel = "iPhone19,2 back camera"
        writer.black = 64
        writer.white = 65535
        writer.cfa = [2, 1, 1, 0]
        let samples = TestRaw.mosaic(width: width, height: height, neutral: writer.asShotNeutral, cfa: writer.cfa, black: writer.black, white: writer.white) { x, y in
            SIMD3(0.05 + 0.5 * Double(x) / Double(width), 0.1 + 0.4 * Double(x * y) / Double(width * height), 0.6 - 0.5 * Double(y) / Double(height))
        }
        let developer = try RawDeveloper(data: writer.data(samples: samples))
        let facts = developer.facts
        let defaults = facts.photoDefaults
        func raw(_ changes: JSONValue) throws -> RenderPlan.RawDevelopment {
            var state = EditingState(defaults: defaults)
            try state.set(changes)
            return RenderPlan(
                state: state, defaults: defaults, aspect: Double(width) / Double(height), camera: facts.make, orientation: facts.orientation, rawFacts: facts
            ).raw
        }
        let colour = try raw(.object([:]))
        XCTAssertNotNil(colour.response)
        for (label, changes) in [("black and white", JSONValue.object(["ConvertToGrayscale": true])), ("calibration", .object(["RedHue": 30, "BlueSaturation": -20]))] {
            let other = try raw(changes)
            XCTAssertNotEqual(other, colour, label)
            let (baseSettings, m) = try XCTUnwrap(developer.recolouring(for: other), label)
            XCTAssertEqual(baseSettings, colour, label)
            for k in [1, 2] {
                let base = try developer.develop(colour, k: k), own = try developer.develop(other, k: k)
                var worst: Float = 0
                for i in 0..<(own.width * own.height) {
                    for r in 0..<3 {
                        let made = (0..<3).reduce(Float(0)) { $0 + m[r * 3 + $1] * base.pixels[i * 3 + $1] }
                        worst = max(worst, abs(made - own.pixels[i * 3 + r]))
                    }
                }
                XCTAssertLessThan(worst, 1e-4, "\(label) at 1/\(k)")
            }
        }
        // Another balance changes the picture itself.
        XCTAssertNil(try developer.recolouring(for: raw(.object(["Temperature": .number(defaults.temperature + 1500)]))))
        XCTAssertNil(try developer.recolouring(for: colour))
    }

    func testPreviewsCarryNoiseReductionFromTheAsShotBalance() throws {
        let width = 64, height = 48
        var writer = DNGWriter(width: width, height: height, colorMatrix: [
            0.881, -0.340, -0.122, -0.410, 1.289, 0.097, -0.093, 0.188, 0.479,
        ], asShotNeutral: [0.405, 1, 0.579])
        writer.make = "Apple"
        writer.model = "iPhone 18 Pro"
        writer.uniqueCameraModel = "iPhone19,2 back camera"
        writer.black = 64
        writer.white = 65535
        writer.cfa = [2, 1, 1, 0]
        let samples = TestRaw.mosaic(width: width, height: height, neutral: writer.asShotNeutral, cfa: writer.cfa, black: writer.black, white: writer.white) { x, y in
            SIMD3(repeating: 0.1 + 0.4 * Double(x * y) / Double(width * height))
        }
        let data = writer.data(samples: samples)
        let developer = try RawDeveloper(data: data)
        let facts = developer.facts
        XCTAssertNotNil(facts.measuredCapture)
        XCTAssertFalse(developer.isLowLight)
        let defaults = facts.photoDefaults
        func raw(_ changes: JSONValue) throws -> RenderPlan.RawDevelopment {
            var state = EditingState(defaults: defaults)
            try state.set(changes)
            return RenderPlan(
                state: state, defaults: defaults, aspect: Double(width) / Double(height), camera: facts.make, orientation: facts.orientation, rawFacts: facts
            ).raw
        }
        let opened = try raw(.object([:])), warm = try raw(.object(["Temperature": .number(defaults.temperature + 1500)]))
        XCTAssertNil(developer.smallSettings(opened, k: 2))
        XCTAssertNil(developer.smallSettings(warm, k: 1))
        let carried = try XCTUnwrap(developer.smallSettings(warm, k: 2))
        XCTAssertEqual(try developer.values(carried).balance, try developer.values(opened).balance)
        XCTAssertNotEqual(try developer.values(warm).balance, try developer.values(opened).balance)
        // Black and white develops without the response, and carries the colour photo's.
        let mono = try raw(.object(["ConvertToGrayscale": true]))
        let monoSmall = try XCTUnwrap(developer.smallSettings(mono, k: 8))
        XCTAssertEqual(try developer.values(monoSmall).balance, try developer.values(opened).balance)
        XCTAssertTrue(developer.carriesReduction(8))
        XCTAssertFalse(developer.carriesReduction(2))
        let dark = try RawDeveloper(data: TestRaw(width: 128, height: 96, samples: TestRaw.mosaic(width: 128, height: 96) { _, _ in SIMD3(repeating: 0.006) }).data())
        XCTAssertNil(dark.smallSettings(RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: 4000, tint: 0)), k: 2))
    }

    /// A noisy made-up scene: colour patches, a diagonal edge and a ramp, with a sensor's noise at a
    /// high ISO (shot noise and read noise), cropped at odd places so the blocks of a development at
    /// 1/k start at odd places of the active area.
    func noisyScene(orientation: Int = 1, width: Int = 160, height: Int = 120) -> TestRaw {
        let clean = TestRaw.mosaic(width: width, height: height) { x, y in
            let u = Double(x) / Double(width), v = Double(y) / Double(height)
            if u + v < 0.5 { return SIMD3(0.35, 0.18, 0.08) }
            if u > 0.7 && v > 0.5 { return SIMD3(0.06, 0.12, 0.3) }
            if (Int(u * 8) + Int(v * 6)) % 2 == 0 { return SIMD3(repeating: 0.02 + 0.5 * u) }
            return SIMD3(0.2, 0.25, 0.15)
        }
        var random = NoiseCalibration.Gaussian(seed: 21)
        var noisy = clean
        for i in 0..<noisy.count {
            let v = Float(clean[i]) / 4095
            let sigma = (5e-4 * v + 1e-6).squareRoot()
            noisy[i] = UInt16(min(max(((v + sigma * random.next()) * 4095).rounded(), 0), 4095))
        }
        return TestRaw(width: width, height: height, samples: noisy, orientation: orientation, defaultCrop: (x: 3, y: 5, width: width - 9, height: height - 11))
    }

    /// A development at 1/k is the whole development averaged over k × k blocks, exactly, without
    /// noise reduction or when k is odd (the reduction is then made on the picture's own pixels).
    func testADevelopmentAtAFractionIsTheWholeOneAveraged() throws {
        let off = NoiseReductionTests.settings(luminance: 0, color: 0), on = NoiseReductionTests.settings(luminance: 50, color: 25)
        for orientation in [1, 6] {
            let developer = try RawDeveloper(data: noisyScene(orientation: orientation).data())
            let whole = try developer.develop(off)
            for k in [2, 3, 4, 8] {
                XCTAssertEqual(try developer.develop(off, k: k).pixels, ReferenceRenderer.blockAverage(whole, k).pixels, "orientation \(orientation), k \(k)")
            }
            XCTAssertEqual(try developer.develop(on, k: 3).pixels, ReferenceRenderer.blockAverage(try developer.develop(on), 3).pixels, "orientation \(orientation)")
        }
    }

    /// With k even, the noise reduction is made on 2 × 2 or 4 × 4 blocks (docs/pipeline.md, stage 1):
    /// closer to the whole reduction averaged than to no reduction at all. (On a picture this small,
    /// much of it is near an edge, where the levels see less of the picture: the difference halves
    /// at four times the area. pipeline.md has what 12 MP photos measured.)
    func testANoiseReductionAtAFractionIsCloseToTheWholeOne() throws {
        let off = NoiseReductionTests.settings(luminance: 0, color: 0), on = NoiseReductionTests.settings(luminance: 50, color: 25)
        for orientation in [1, 6] {
            let developer = try RawDeveloper(data: noisyScene(orientation: orientation, width: 480, height: 360).data())
            let wholeOff = try developer.develop(off), wholeOn = try developer.develop(on)
            for (k, bound) in [(2, 0.4), (4, 0.8), (8, 0.8)] {
                let fraction = try developer.develop(on, k: k).pixels
                let exact = ReferenceRenderer.blockAverage(wholeOn, k).pixels, none = ReferenceRenderer.blockAverage(wholeOff, k).pixels
                var error = 0.0, effect = 0.0
                for i in 0..<exact.count {
                    error += abs(Double(fraction[i] - exact[i]))
                    effect += abs(Double(none[i] - exact[i]))
                }
                if ProcessInfo.processInfo.environment["OSCURU_RAW_REPORT"] != nil { print("orientation \(orientation), k \(k): \(error / effect) of the reduction's own change") }
                XCTAssertLessThan(error, bound * effect, "orientation \(orientation), k \(k)")
            }
        }
    }

    /// Where the reduction's blocks start on the active area, worked out by hand for a crop at
    /// (3, 5) of 21 × 14: each development block, turned back onto the stored picture, starts a block.
    func testTheReductionsBlocksStartWhereTheDevelopmentsDo() throws {
        let width = 40, height = 30
        let samples = TestRaw.mosaic(width: width, height: height) { _, _ in SIMD3(repeating: 0.2) }
        let expected: [(orientation: Int, k: Int, origin: (Int, Int))] = [
            (1, 4, (-1, -3)), (3, 4, (0, -1)), (6, 4, (-1, -1)), (8, 4, (0, -3)),
            (1, 8, (-1, -3)), (3, 8, (0, -1)), (1, 2, (-1, -1)), (3, 2, (0, -1)),
        ]
        for e in expected {
            let raw = TestRaw(width: width, height: height, samples: samples, orientation: e.orientation, defaultCrop: (x: 3, y: 5, width: 21, height: 14))
            let developer = try RawDeveloper(data: raw.data())
            let origin = developer.blockOrigin(e.k, scale: NoiseReduction.workingScale(e.k))
            XCTAssertEqual(origin.x, e.origin.0, "orientation \(e.orientation), k \(e.k)")
            XCTAssertEqual(origin.y, e.origin.1, "orientation \(e.orientation), k \(e.k)")
        }
    }

    // MARK: Highlights

    /// Light rising from 0.5 to 3 times the green clip, left to right, in a picture `height` high.
    func ramp(_ colour: SIMD3<Double>, width: Int = 160, height: Int = 32) -> TestRaw {
        let samples = TestRaw.mosaic(width: width, height: height) { x, _ in colour * (0.5 + 2.5 * Double(x) / Double(width - 1)) }
        return TestRaw(width: width, height: height, samples: samples)
    }

    func testANeutralLightPastTheGreenClipStaysNeutral() throws {
        let width = 160
        let image = try develop(ramp(SIMD3(repeating: 1), width: width))
        for x in stride(from: 4, to: width - 4, by: 4) {
            let light = 0.5 + 2.5 * Double(x) / Double(width - 1)
            let p = pixel(image, x, 16)
            // Green clips at 1, blue at 1 / 0.6 and red at 2: past that, every channel is a bound.
            let expected = min(light, 2)
            for c in 0..<3 { XCTAssertEqual(p[c], expected, accuracy: 0.04 * expected, "x \(x), light \(light), channel \(c)") }
        }
    }

    func testAWarmLightPastTheGreenClipTakesTheColourBesideIt() throws {
        // An amber surface, just under the clip on the left and 1.3 times brighter on the right, where
        // green clips and red and blue are still read. Near the edge the clipped side takes the
        // colour of the side beside it; far from it, the colour fades to the neutral's estimate.
        let colour = SIMD3<Double>(1.4, 1, 0.6)
        let width = 1024, height = 32, edge = 512
        let samples = TestRaw.mosaic(width: width, height: height) { x, _ in colour * (x < edge ? 0.95 : 1.3) }
        let image = try develop(TestRaw(width: width, height: height, samples: samples))
        let reference = pixel(image, edge / 2, 16) / 0.95
        let truth = reference * 1.3
        // With the field neutral, green would be the geometric mean of red and blue: √(1.4 · 0.6) = 0.917.
        for x in stride(from: edge + 2, to: width - 4, by: 2) {
            let p = pixel(image, x, 16)
            let tolerance = x < edge + 6 ? 0.03 : 0.1
            for c in 0..<3 { XCTAssertEqual(p[c] / truth[c], 1, accuracy: tolerance, "x \(x), channel \(c)") }
            // Never more magenta than the neutral estimate allows.
            XCTAssertGreaterThan(p.y / truth.y, 0.9, "x \(x)")
        }
    }

    func testClippedPhotositesOnlyGetBrighter() throws {
        let width = 96, height = 32
        // Uneven light across a clip edge: stripes of colour, some channels clipped.
        let samples = TestRaw.mosaic(width: width, height: height) { x, y in
            SIMD3(1.2 + 0.6 * sin(Double(x) / 5), 1.4 + 0.5 * cos(Double(y) / 3), 0.8 + 0.9 * sin(Double(x + y) / 7))
        }
        let raw = TestRaw(width: width, height: height, samples: samples)
        let developer = try RawDeveloper(data: raw.data())
        let sensor = try developer.linearized()
        let clipped = developer.clippedSamples(sensor)
        XCTAssertTrue(clipped.contains(true))
        var mosaic = sensor
        let balance: [Float] = [2, 1, 1 / 0.6]
        for y in 0..<height { for x in 0..<width { mosaic.samples[y * width + x] *= balance[developer.negative.cfa!.color(x, y)] } }
        let before = mosaic.samples
        Highlights.reconstruct(&mosaic, clipped: clipped, cfa: developer.negative.cfa, balance: balance, levels: [0.99, 0.99, 0.99])
        for i in before.indices {
            if clipped[i] { XCTAssertGreaterThanOrEqual(mosaic.samples[i], before[i]) } else { XCTAssertEqual(mosaic.samples[i], before[i]) }
        }
    }

    func testClipLevelsFollowWhereTheSamplesPileUp() {
        // Green photosites clip anywhere from 0.975 to 1 (as iPhones do), red exactly at 1, blue never.
        let width = 200, height = 200
        var image = RawImage(width: width, height: height, planes: 1)
        var state: UInt64 = 42
        for y in 0..<height {
            for x in 0..<width {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let random = Float(state >> 40) / Float(1 << 24)
                let position = (y & 1) * 2 + (x & 1)
                let light = Float(x) / Float(width) * 1.6
                let value: Float
                switch position {
                case 0: value = min(light, 1)                                  // red
                case 3: value = light * 0.5                                    // blue, never clipped
                default: value = light >= 0.975 ? 0.975 + 0.025 * random : light  // greens
                }
                image.samples[y * width + x] = value
            }
        }
        let levels = Highlights.clipLevels(image, cfa: ColorFilterArray(rows: 2, columns: 2, colors: [0, 1, 1, 2]), isFloat: false)
        XCTAssertEqual(levels[0], 0.9925, accuracy: 0.003)
        XCTAssertEqual(levels[1], 0.97, accuracy: 0.003)
        XCTAssertEqual(levels[2], 0.97, accuracy: 0.003)
        XCTAssertEqual(levels[3], 0.998)
        XCTAssertEqual(Highlights.clipLevels(image, cfa: nil, isFloat: true), [.infinity])
    }

    func testNoisePlanesIncludeEveryBayerSite() {
        let cfa = ColorFilterArray(rows: 2, columns: 2, colors: [0, 1, 1, 2])
        for (width, height) in [(16, 16), (17, 16), (16, 17), (31, 31), (4032, 3024)] {
            let blocks = NoiseReduction.NoiseBlocks(width: width, height: height, planes: 1, cfa: cfa)
            var sites = 0
            for p in 0..<4 {
                let size = blocks.plane(p)
                XCTAssertEqual(size.width, Array(stride(from: p & 1, to: width, by: 2)).count)
                XCTAssertEqual(size.height, Array(stride(from: p >> 1, to: height, by: 2)).count)
                sites += size.width * size.height
            }
            XCTAssertEqual(sites, width * height)
        }
    }

    func testLastGreenBlockContributesToNoiseSurvey() {
        let cfa = ColorFilterArray(rows: 2, columns: 2, colors: [0, 1, 1, 2])
        // Leave only the last complete block of one green below the clipping threshold.
        // At 31 sites the two greens have different numbers of complete rows and columns.
        for (side, phase, left, top) in [(16, 1, 1, 0), (16, 2, 0, 1), (31, 1, 1, 16), (31, 2, 16, 1)] {
            var samples = [Float](repeating: 1, count: side * side)
            for y in stride(from: top, to: top + 16, by: 2) {
                for x in stride(from: left, to: left + 16, by: 2) { samples[y * side + x] = 0.25 }
            }
            var blocks = NoiseReduction.NoiseBlocks(width: side, height: side, planes: 1, cfa: cfa)
            samples.withUnsafeBufferPointer {
                for row in 0..<blocks.blockRows {
                    let start = max(0, row * blocks.rowsPerBlockRow - blocks.margin)
                    let end = min(side, (row + 1) * blocks.rowsPerBlockRow + blocks.margin)
                    blocks.add(row..<(row + 1), samples: $0.baseAddress! + start * side, rows: start..<end)
                }
            }
            XCTAssertEqual(blocks.medianGreen, 0.25, "side \(side), green \(phase)")
        }
    }

    /// Opening a file finds its clip levels and noise a few rows at a time: the same as on the
    /// whole linearized picture. The sensor that pass keeps for a graphics processor is the one
    /// made afterwards.
    func testTheSurveyOfTheSensorIsTheWholePicturesAndKeepsTheSameSensor() throws {
        // Noisy light at three levels down the picture, past the clip on the right.
        let width = 646, height = 615
        var state: UInt64 = 7
        func normal() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let u = (Double(state >> 11) + 0.5) / Double(1 << 53)
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let v = Double(state >> 11) / Double(1 << 53)
            return (-2 * log(u)).squareRoot() * cos(2 * Double.pi * v)
        }
        func light(_ x: Int, _ y: Int) -> SIMD3<Double> {
            let level: Double = x > width - 80 ? 1.3 : [0.02, 0.1, 0.4][min(3 * y / height, 2)]
            let sigma = (2e-4 * level + 1e-6).squareRoot()
            return SIMD3(level + sigma * normal(), level + sigma * normal(), level + sigma * normal())
        }
        let mosaic = TestRaw(width: width, height: height, samples: TestRaw.mosaic(width: width, height: height, black: 64, light: light), black: 64)
        let planes = TestRaw(width: width, height: height, samples: TestRaw.planes(width: width, height: height, light: light), planes: 3, white: 65535)
        // And a mosaic whose list 2 changes each sample by its place.
        var shaded = mosaic
        shaded.tags[TIFFTag.opcodeList2] = TestOpcodes.list([TestOpcodes.fixVignetteRadial([0.6, 0.2], centre: (0.4, 0.6))])
        for (name, raw) in [("mosaic", mosaic), ("mosaic with a list 2", shaded), ("three planes", planes)] {
            let file = try RawFile(data: raw.data())
            let n = file.negative, stored = try file.stored()
            let whole = RawDeveloper.linearized(n, stored)
            let levels = Highlights.clipLevels(whole, cfa: n.cfa, isFloat: false)
            let noise = NoiseReduction.estimate(whole, cfa: n.cfa, profile: n.noiseProfile)
            XCTAssertLessThan(levels.min()!, 0.998, "\(name): the pile at the green clip is found")
            XCTAssertEqual(Double(noise.scale.y), 2e-4, accuracy: 1e-4, "\(name): the noise is measured")
            let survey = RawDeveloper.survey(n, stored)
            XCTAssertEqual(survey.clipLevels, levels, name)
            XCTAssertEqual(survey.noise.scale, noise.scale, name)
            XCTAssertEqual(survey.noise.offset, noise.offset, name)
            XCTAssertNil(survey.sensor)
            // The sensor the survey's pass keeps is the one made afterwards, and is handed out once.
            let plain = try RawDeveloper(file: file), keeping = try RawDeveloper(file: file, layout: RawDeveloper.layout(n), keepingSensor: true)
            XCTAssertEqual(keeping.clipLevels, plain.clipLevels, name)
            XCTAssertEqual(keeping.noise.scale, plain.noise.scale, name)
            XCTAssertEqual(keeping.noise.offset, plain.noise.offset, name)
            let channels = n.planes == 1 ? 1 : 4
            func sensor(_ developer: RawDeveloper, strip: Int) throws -> (halves: [UInt16], bits: [UInt32], any: Bool) {
                var halves: [UInt16] = []
                let marks = try developer.halfSensor(channels: channels, stripSamples: strip) { _, strip in halves.append(contentsOf: strip) }
                return (halves, marks.clipped, marks.any)
            }
            let expected = try sensor(plain, strip: 1 << 22)
            XCTAssertTrue(expected.any, name)
            for strip in [30_000, 1 << 22] {
                let made = try sensor(keeping, strip: strip)
                XCTAssertEqual(made.halves, expected.halves, "\(name), strips of \(strip)")
                XCTAssertEqual(made.bits, expected.bits, "\(name), strips of \(strip)")
                XCTAssertEqual(made.any, expected.any, "\(name), strips of \(strip)")
            }
            // And the processor's own sensor, sample for sample.
            let whole2 = try plain.sensor()
            XCTAssertEqual(whole2.samples.samples.count * channels / n.planes, expected.halves.count, name)
            for i in stride(from: 0, to: whole2.samples.samples.count, by: 7) {
                let pixel = i / n.planes, plane = i % n.planes
                XCTAssertEqual(expected.halves[pixel * channels + plane], Float16(whole2.samples.samples[i]).bitPattern, name)
                XCTAssertEqual(expected.bits[i >> 5] >> UInt32(i & 31) & 1 == 1, whole2.clipped[i], name)
            }
        }
    }

    func testTheSurveysShortcutsCountAndChooseAsThePlainWays() {
        var state: UInt64 = 11
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        // A percentile found by selection is the sorted values' own, with ties and at any size.
        for count in [1, 2, 3, 17, 300, 1001, 5000] {
            for ties in [false, true] {
                let values = (0..<count).map { _ in ties ? (random() * 12).rounded() : random() * random() }
                for q in [0.0, 5, 30, 50, 99.9, 100] {
                    XCTAssertEqual(NoiseReduction.percentile(of: values, q), NoiseReduction.percentile(values.sorted(), q), "\(count) values, \(q)")
                }
            }
        }
        // The clip histograms skip sixteen samples at a time when none counts: the same counts as
        // sample by sample, with samples at the first bin's edge, below zero and not numbers.
        let width = 53, height = 6
        let odd: [Float] = [0.85, 0.8499999, -0.9, .infinity, -.infinity, .nan, 0.9999, 1.2, 7]
        let samples = (0..<(width * height)).map { _ in random() < 0.03 ? odd[Int(random() * 9)] : Float(random() * 0.86) }
        let bins = Highlights.ClipHistograms.bins
        var counts = [Int](repeating: 0, count: 4 * bins), plain = counts
        samples.withUnsafeBufferPointer { s in
            counts.withUnsafeMutableBufferPointer { c in
                Highlights.ClipHistograms.count(s.baseAddress!, rows: 3..<(3 + height), width: width, planes: 1, bayer: true, into: c.baseAddress!)
            }
        }
        for (i, v) in samples.enumerated() where v >= Highlights.ClipHistograms.start || !v.isFinite {
            let position = ((3 + i / width) & 1) * 2 + (i % width & 1)
            plain[position * bins + (v.isFinite ? min(Int((v - Highlights.ClipHistograms.start) / Highlights.ClipHistograms.binWidth), bins - 1) : bins - 1)] += 1
        }
        XCTAssertEqual(counts, plain)
        XCTAssertGreaterThan(counts.reduce(0, +), 10)
    }

    /// A developer that let go of its picture (a graphics processor holds it) decodes it again for
    /// what needs it on the processor.
    func testADeveloperThatLetGoOfItsPictureDecodesItAgain() throws {
        let width = 64, height = 48
        let raw = TestRaw(width: width, height: height, samples: TestRaw.mosaic(width: width, height: height) { x, y in
            SIMD3(0.2 + Double(x) / 100, 0.3, 0.1 + Double(y) / 80)
        })
        let developer = try RawDeveloper(data: raw.data())
        let settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let before = try developer.develop(settings)
        developer.letGoOfPicture()
        XCTAssertEqual(try developer.develop(settings).pixels, before.pixels)
    }

    func testClippedPrimaryDoesNotExtrapolateFromBlack() {
        let field = SIMD3<Float>(1.5, 1, 0.75)
        for primary in [0, 2] {
            let opposite = 2 - primary
            for dark: Float in [0, 1e-6, 1 / 4095, 0.5] {
                var light = SIMD3<Float>(repeating: 1)
                light[opposite] = dark
                var clipped = SIMD3<Float>.zero
                clipped[primary] = 1
                for green: Float in [0, 1] {
                    clipped.y = green
                    let result = Highlights.estimate(light * field, clipped: clipped, ratio: field)
                    XCTAssertEqual(result[primary], field[primary] * exp2(0.8), accuracy: 1e-5)
                    XCTAssertEqual(result.y, 1, accuracy: 1e-5)
                }
            }
        }
        // The measured lower bound still wins, even above the extrapolation limit.
        let blue = Highlights.estimate(SIMD3(0, 0.194, 1.5), clipped: SIMD3(0, 0, 1), ratio: field)
        XCTAssertEqual(blue.z, 1.5, accuracy: 1e-5)
    }

    func testLeastChromaKeepsWhatIsKnownAndMovesAlongTemperature() {
        func solve(_ values: SIMD3<Float>, _ clipped: (Bool, Bool, Bool)) -> SIMD3<Float> {
            let y = Highlights.leastChroma(SIMD3(log(values.x), log(values.y), log(values.z)), clipped: clipped)
            return SIMD3(exp(y.x), exp(y.y), exp(y.z))
        }
        func near(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ message: String) {
            for c in 0..<3 { XCTAssertEqual(a[c], b[c], accuracy: 0.002, message) }
        }
        // A sky: red read, green and blue clipped with blue's bound above red. Green goes between.
        near(solve(SIMD3(1.5, 0.948, 1.746), (false, true, true)), SIMD3(1.5, 1.6183, 1.746), "sky")
        // A warm object: blue read, red and green clipped. Green between, on the temperature line.
        near(solve(SIMD3(2.44, 0.975, 0.6), (true, true, false)), SIMD3(2.44, 1.2100, 0.6), "warm")
        // Only green clipped: the geometric mean of red and blue, or its bound.
        near(solve(SIMD3(1.7, 1.0, 1.38), (false, true, false)), SIMD3(1.7, 1.5317, 1.38), "green")
        near(solve(SIMD3(0.7, 1.0, 0.4), (false, true, false)), SIMD3(0.7, 1.0, 0.4), "green at its bound")
        // Only red clipped: extrapolated along temperature from green and blue, or its bound.
        near(solve(SIMD3(1.0, 1.0, 0.8), (true, false, false)), SIMD3(1.1952, 1.0, 0.8), "red")
        near(solve(SIMD3(2.0, 1.0, 0.8), (true, false, false)), SIMD3(2.0, 1.0, 0.8), "red at its bound")
        // Everything clipped: neutral at the highest bound. Nothing clipped: as it is.
        near(solve(SIMD3(1.0, 1.2, 0.8), (true, true, true)), SIMD3(1.2, 1.2, 1.2), "all")
        near(solve(SIMD3(1.0, 1.2, 0.8), (false, false, false)), SIMD3(1.0, 1.2, 0.8), "none")
        // Two clipped below the known channel: they follow it.
        near(solve(SIMD3(1.0, 0.9, 1.3), (true, true, false)), SIMD3(1.3, 1.3, 1.3), "follow")
    }
}

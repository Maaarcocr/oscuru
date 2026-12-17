import Foundation
import Testing

@testable import OscuruCore
@testable import OscuruGPU

/// The renderer against `ReferenceRenderer`, stage by stage and end to end, on synthetic charts,
/// within docs/pipeline.md's tolerances (ΔE2000).
@Suite(.serialized)
struct RendererTests {
    let gpu: GPU
    let renderer: Renderer

    init() throws {
        gpu = try GPU.shared()
        renderer = try Renderer(gpu: gpu)
    }

    @Test func everyKernelCompiles() throws {
        let kernels: [(String, String, PixelFormat?)] = [
            ("render", "run", .rgba16Float), ("render", "run", .rgba32Float), ("render", "run", .rgba8Unorm), ("block", "block_average", .rgba16Float),
            ("area", "area_resample", nil), ("blur", "blur_rows", .r32Float), ("blur", "blur_columns", .r32Float),
            ("blur", "blur_rows", .rgba32Float), ("blur", "blur_columns", .rgba32Float), ("blur", "blur_rows_tiled", .r32Float),
            ("blur", "blur_columns_tiled", .r32Float), ("blur", "blur_rows_tiled", .rgba32Float), ("blur", "blur_columns_tiled", .rgba32Float),
            ("blur", "blur_rows_single", .r32Float), ("blur", "blur_columns_single", .r32Float), ("box", "box_rows_tiled", .rgba32Float), ("box", "box_columns_tiled", .rgba32Float),
            ("blur", "blur_rows_pair", .rg32Float), ("blur", "blur_columns_pair", .rg32Float), ("blur", "blur_rows", .rg32Float),
            ("blur", "blur_columns", .rg32Float), ("extract", "extract", .rg32Float),
            ("blur", "blur_short", .r32Float), ("blur", "blur_short", .rg32Float), ("box", "box_rows_shared", .rgba32Float),
            ("box_terms", "box_rows_shared", .rgba32Float), ("box_coefficients", "box_rows_shared", .rg32Float),
            ("box", "box_rows", .rgba32Float), ("box", "box_columns", .rgba32Float),
            ("box_terms", "box_rows", .rgba32Float), ("box_terms", "box_rows_tiled", .rgba32Float), ("box_coefficients", "box_rows", .rg32Float),
            ("box_coefficients", "box_rows_tiled", .rg32Float), ("extract", "extract", .r32Float),
            ("extract", "extract", .rgba32Float), ("morph_init", "morph_init", nil), ("morph_level", "morph_level", nil),
            ("morph_query", "morph_query", nil), ("mask_evaluate", "mask_evaluate", nil), ("mask_compose", "mask_compose", nil),
            ("overlay", "paint", nil), ("cover", "cover", nil), ("ranks", "rank_histogram", nil), ("ranks", "rank_table", nil),
            ("levels_blocks", "levels_blocks", nil), ("levels_rank", "levels_rank", nil), ("levels_finish", "levels_finish", nil),
            ("box_terms", "box_rows_shared", .rg32Float), ("box_terms", "box_rows", .rg32Float), ("box_terms", "box_rows_tiled", .rg32Float),
            ("box", "box_columns", .rg32Float), ("box", "box_columns_tiled", .rg32Float),
            ("middles", "histogram", nil), ("middles", "select_byte", nil), ("shadow", "fit", nil),
        ]
        for (file, entry, format) in kernels {
            do { _ = try renderer.kernel(file, entry, format: format) } catch { Issue.record("\(file).\(entry): \(error)") }
        }
    }

    // MARK: Per-pixel stages

    let developed = chart(width: 96, height: 64)

    func perPixel(_ stages: [RenderPlan.Stage], space: RenderPlan.Output.Space = .displayP3, encoded: Bool = false, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let difference = try compare(renderer, plan(stages, space: space), developed: developed, width: 96, height: 64, encoded: encoded)
        #expect(difference.meetsPerPixel, "\(difference)", sourceLocation: sourceLocation)
    }

    @Test(arguments: [RenderPlan.Output.Space.displayP3, .sRGB])
    func output(space: RenderPlan.Output.Space) throws {
        try perPixel([], space: space, encoded: true)
        try perPixel([.exposure(RenderPlan.Exposure(gain: 3))], space: space, encoded: true)
    }

    @Test func processedExposure() throws {
        for ev in [-2.0, -0.35, 0, 0.7, 2.6, 5] {
            var state = EditingState()
            try state.set(["Exposure2012": .number(ev), "GreenHue": -23, "RedSaturation": 40, "BlueSaturation": -100])
            let processed = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1.5)
            try perPixel(processed.stages)
        }
    }

    @Test func processedExposureWithLevelsAndLocalGains() throws {
        var state = EditingState()
        try state.set(["Exposure2012": -0.73, "BlueHue": 43, "Whites2012": 34, "Contrast2012": 12])
        try state.setLocal(name: "edge", settings: [
            "mask": ["area": ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.45]], "color": ["hue": 220, "range": 90]],
            "settings": ["LocalExposure2012": 0.8],
        ])
        var processed = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1.5)
        processed.proxyEdge = 32
        let difference = try compare(renderer, processed, developed: developed, width: 96, height: 64)
        #expect(difference.meetsSpatial, "\(difference)")
        let frame = try FrameRender(renderer: renderer, plan: processed, source: ImageSource(developed),
                                    width: 96, height: 64, mattes: MaskMattes(), output: .linear)
        let whole = try rgb(of: try frame.render(frame.bounds), gpu: gpu)
        let region = PixelRect(x: 29, y: 7, width: 31, height: 50)
        let part = try rgb(of: try frame.render(region), gpu: gpu)
        for y in 0..<region.height {
            let offset = ((y + region.y) * 96 + region.x) * 3
            let count = region.width * 3
            let row = part[(y * count)..<((y + 1) * count)]
            #expect(whole[offset..<(offset + count)].elementsEqual(row))
        }
    }

    @Test func exposure() throws {
        try perPixel([.exposure(RenderPlan.Exposure(gain: 1.7))])
        try perPixel([.exposure(RenderPlan.Exposure(gain: 0.3))])
    }

    @Test(arguments: ["iPhone19,2 back telephoto camera", "Nikon Z 6", "Canon EOS 5D Mark IV"])
    func measuredCameraProfile(_ name: String) throws {
        let response = CameraResponse(name: name, x: 0.3457, y: 0.3585)
        let camera = try #require(response.camera)
        var profile = RenderPlan.Profile(shadowTint: 0.12)
        profile.response = response
        profile.sceneGain = 2.3
        var tone = RenderPlan.ToneCurve(curve: camera.curve)
        tone.response = response
        try perPixel([.profile(profile), .toneCurve(tone)])
        try perPixel([.exposure(.init(gain: 3)), .profile(profile), .toneCurve(tone)], space: .sRGB, encoded: true)
    }

    @Test func profile() throws {
        func map(_ hues: Int, _ sats: Int, seed: UInt32) -> RenderPlan.HueSatMap {
            let nodes = hues * sats
            return RenderPlan.HueSatMap(
                hueNodes: hues, saturationNodes: sats, hueShift: (0..<nodes).map { 8 * wobble($0, seed) },
                logSaturation: (0..<nodes).map { 0.25 * wobble($0, seed + 1) }, logValue: (0..<nodes).map { 0.15 * wobble($0, seed + 2) })
        }
        try perPixel([.profile(RenderPlan.Profile(maps: [map(6, 4, seed: 3)]))])
        try perPixel([.profile(RenderPlan.Profile(maps: [map(90, 30, seed: 11), map(1, 2, seed: 17)], shadowTint: 0.6))])
        try perPixel([.profile(RenderPlan.Profile(maps: [], shadowTint: -0.8))])
    }

    /// Linear DNG charts in Lightroom Classic, with two iPhone matrices, as-shot white and no
    /// detail adjustments. The targets are mean L* at five unclipped levels, rounded to one unit.
    /// At each level a 0.01%–1% colour cast swept through the hues moved L* by <1 peak to peak.
    @Test(arguments: [false, true])
    func nearlyNeutralLightMatchesLightroom(monochrome: Bool) throws {
        let levels = [0.018, 0.07, 0.18, 0.38, 0.7]
        let targets: [Double] = monochrome ? [11, 40, 69, 87, 95] : [8, 40, 70, 89, 97]
        let saturations = [0.0001, 0.001, 0.005, 0.01]
        let chart = ReferenceImage(width: 360, height: levels.count * saturations.count) { x, y in
            let p = FittedModel.rgb(Double(x), saturations[y % saturations.count], levels[y / saturations.count])
            return [p.x, p.y, p.z]
        }
        let defaults = PhotoDefaults(sharpening: 0, noiseReduction: 0, colorNoiseReduction: 0)
        var state = EditingState(defaults: defaults)
        if monochrome { try state.set(["ConvertToGrayscale": true]) }
        let plan = RenderPlan(state: state, defaults: defaults, aspect: Double(chart.width) / Double(chart.height), camera: "Apple")
        let pixels = try renderOnGPU(renderer, plan, chart, width: chart.width, height: chart.height, encoded: false)
        for y in 0..<chart.height {
            let target = targets[y / saturations.count]
            let lightness = (0..<chart.width).map { x in
                let i = (y * chart.width + x) * 3
                return Lab(proPhoto: pixels[i..<(i + 3)].map(Double.init)).l
            }
            // Allow a small difference in the fitted base curve. Keep a much tighter limit
            // on variation within a strip so a local band cannot hide in the average.
            #expect(lightness.allSatisfy { $0.isFinite && abs($0 - target) < 5 }, "row \(y), target L* \(target)")
            #expect(lightness.max()! - lightness.min()! < 1, "row \(y)")
        }
    }

    /// Linear DNG with its own identity curve at −1 EV. Compare the GPU
    /// directly with the Lightroom patch centres in RawOpeningTests.
    @Test func embeddedCurveWithNegativePrimary() throws {
        var floor = RenderPlan.Profile()
        floor.blackFloorWeight = 1
        let curve = RenderPlan.Table(encoding: .linear(min: 0, max: 1), values: [0, 1])
        let stages: [RenderPlan.Stage] = [.exposure(.init(gain: 0.5)), .profile(floor), .toneCurve(.init(curve: curve))]
        let chart = ReferenceImage(width: 5, height: 1) { x, _ in [0.25, 0.065, Double(x - 4) * 0.01] }
        let pixels = try renderOnGPU(renderer, plan(stages), chart, width: 5, height: 1, encoded: false)
        for x in 0..<5 {
            #expect(abs(pixels[x * 3] - 0.12525) < 0.0004)
            #expect(abs(pixels[x * 3 + 1] - 0.03257) < 0.0001)
            #expect(abs(pixels[x * 3 + 2]) < 0.00003)
        }
    }

    /// Other cameras' toe, metered by the picture's darkest percent: on encoded values after a
    /// measured camera's finishing curve, and in display light after the matrices' curve.
    @Test func otherCamerasToe() throws {
        let response = CameraResponse(name: "Canon EOS 5D Mark IV", x: 0.3457, y: 0.3585)
        let camera = try #require(response.camera)
        var measured = RenderPlan.ToneCurve(curve: camera.curve)
        measured.response = response
        for toe in [RenderPlan.Toe.library(dehaze: 0), .library(dehaze: -20), .library(dehaze: 30)] {
            measured.toe = toe
            try perPixel([.exposure(.init(gain: 2)), .toneCurve(measured)])
        }
        var matrix = RenderPlan.ToneCurve(curve: curves[0], levels: .init(whites: 20, blacks: -10, contrast: 0))
        matrix.toe = .matrix(dehaze: 0)
        try perPixel([.exposure(.init(gain: 0.6)), .toneCurve(matrix)])
        matrix.levels = nil
        try perPixel([.exposure(.init(gain: 3)), .toneCurve(matrix)])
    }

    @Test func rawSceneLevels() throws {
        let response = CameraResponse(name: "iPhone19,2 back telephoto camera", x: 0.3457, y: 0.3585)
        let camera = try #require(response.camera)
        var tone = RenderPlan.ToneCurve(curve: camera.curve)
        tone.response = response
        let gray = tone.middleGray()
        for (whites, blacks) in [(-100.0, 0.0), (0, 100), (-100, 100), (-0.01, 50)] {
            tone.scene = .init(whites: whites, blacks: blacks, gray: gray, linear: false)
            try perPixel([.exposure(.init(gain: 4)), .toneCurve(tone)])
        }
        // Raised Whites: the scene response (with the frame's white from the levels pass) through
        // the display controls but Whites, blended with the display Whites and its white map.
        for (whites, blacks) in [(15.0, 30.0), (40, 0), (100, 30)] {
            tone.scene = .init(whites: whites, blacks: blacks, gray: gray, linear: false)
            tone.levels = .init(whites: whites, blacks: -20, contrast: 15)
            try perPixel([.exposure(.init(gain: 4)), .toneCurve(tone)])
            tone.levels = nil
            try perPixel([.exposure(.init(gain: 4)), .toneCurve(tone)])
        }
    }

    /// Raised Whites after negative Highlights follows the frame's white after the tone gain
    /// (`ReferenceRenderer.adaptiveTone`'s white shift), with Shadows and without; raised
    /// Highlights leaves it where it was measured.
    @Test func raisedWhitesAfterHighlights() throws {
        let response = CameraResponse(name: "iPhone19,2 back telephoto camera", x: 0.3457, y: 0.3585)
        let camera = try #require(response.camera)
        var curve = RenderPlan.ToneCurve(curve: camera.curve)
        curve.response = response
        curve.scene = .init(whites: 100, blacks: 0, gray: curve.middleGray(), linear: false)
        for (highlights, shadows) in [(-1.0, 0.0), (-0.8, 0.6), (0.5, 0.3)] {
            let tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: highlights, shadows: shadows))
            try spatial([.exposure(.init(gain: 0.25)), .adaptiveTone(tone), .toneCurve(curve)], proxyEdges: [160, 96])
        }
    }

    @Test func toneCurves() throws {
        let encodings: [RenderPlan.TableEncoding] = [.log2(minEV: -12, maxEV: 4), .linear(min: 0, max: 2), .gamma18, .sRGB]
        for encoding in encodings {
            var table = RenderPlan.Table(encoding: encoding, values: [Float](repeating: 0, count: 257))
            table.values = (0..<257).map { (index: Int) -> Float in
                let x: Double = table.input(index)
                let y: Double = 1.08 * x / (x + 0.16) + 0.002 * wobble(index)
                return Float(y)
            }
            try perPixel([.toneCurve(RenderPlan.ToneCurve(curve: table))])
        }
    }

    @Test func fittedWarmRamp() throws {
        let ramp = ReferenceImage(width: 96, height: 12) { x, y in
            [Double(y + 1) / 8, Double(x) / 64, Double(y - 2) / 32]
        }
        for weight in [0.0, 0.5, 1.0] {
            var tone = RenderPlan.ToneCurve(curve: RenderPlan.baseToneCurve(FittedModel.colorLook(tungstenWeight: weight)))
            tone.shoulder = 0.8 * weight
            tone.greenKnee = 0.035
            let difference = try compare(renderer, plan([.toneCurve(tone)]), developed: ramp, width: ramp.width, height: ramp.height)
            #expect(difference.meetsPerPixel, "\(difference)")
        }
    }

    @Test func cubes() throws {
        func cube(_ size: Int, input: RenderPlan.Encoding, output: RenderPlan.Encoding) -> RenderPlan.Cube {
            var values: [Float] = []
            for b in 0..<size {
                for g in 0..<size {
                    for r in 0..<size {
                        let (x, y, z) = (Double(r) / Double(size - 1), Double(g) / Double(size - 1), Double(b) / Double(size - 1))
                        let index = (b * size + g) * size + r
                        values += [
                            Float(0.85 * x + 0.12 * y + 0.01 * wobble(index)), Float(pow(y, 1.1) + 0.03 * z), Float(0.8 * z + 0.15 * x + 0.01 * wobble(index, 3)),
                        ]
                    }
                }
            }
            return RenderPlan.Cube(size: size, input: input, output: output, values: values)
        }
        // Cubes come after the tone curve, where values are 0…1: the chart is brought there first.
        let squeeze = RenderPlan.Exposure(gain: 0.25)
        try perPixel([.exposure(squeeze), .creativeProfile(cube(17, input: .sRGB, output: .sRGB))])
        try perPixel([.exposure(squeeze), .pointColor(RenderPlan.PointColor(cube: cube(9, input: .gamma18, output: .linear)))])
        try perPixel([.exposure(squeeze), .creativeProfile(cube(2, input: .linear, output: .gamma18))])
    }

    @Test func vignette() throws {
        try perPixel([.vignette(RenderPlan.Vignette(amount: -0.6, midpoint: 0.4, roundness: 0.3, feather: 0.7))])
        try perPixel([.exposure(RenderPlan.Exposure(gain: 0.3)), .vignette(RenderPlan.Vignette(amount: 0.5, midpoint: 0.6, roundness: -0.8, feather: 0.2))])
        // The strongest darkening and lightening, from the centre out, over a portrait frame: the
        // ellipse follows the frame. Darkening goes back to scene light through the base curve's
        // inverse, whose top (display 0.97 to 1) spans scene 2.5 to 14.6, so near white it
        // magnifies a difference in its input about a hundredfold: the frame needs no block
        // average, so both renderers start from the same pixels (a half-float development at
        // k = 2 differs from the reference's average by up to 3 parts in 10 000, ΔE 0.9 here).
        let (width, height) = (50, 80)
        let identity = RenderPlan.Geometry(outputAspect: Double(width) / Double(height), homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])
        #expect(ReferenceRenderer.blockSize(identity, sourceWidth: developed.width, sourceHeight: developed.height, width: width, height: height) == 1)
        for amount in [-1.0, 1.0] {
            let strongest = plan([.exposure(RenderPlan.Exposure(gain: 0.3)), .vignette(RenderPlan.Vignette(amount: amount, midpoint: 0, roundness: 1, feather: 0.1))])
            let portrait = try compare(renderer, strongest, developed: developed, width: width, height: height)
            #expect(portrait.meetsPerPixel, "amount \(amount): \(portrait)")
        }
    }

    @Test func brightRawVignetteKeepsTheSpatialToneGain() throws {
        let tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.68, shadows: 0.35))
        let curve = RenderPlan.ToneCurve(curve: .init(encoding: .sRGB, values: [0, 0.35, 1]))
        for r in [-0.85, 0.0, 1.0] {
            let v = RenderPlan.Vignette(amount: 0.75, midpoint: 0.45, roundness: r, feather: 0.55,
                                        light: .init(white: 1.75, roundness: r))
            try spatial([.vignette(v), .toneCurve(curve)], proxyEdges: [96])
            try spatial([.adaptiveTone(tone), .vignette(v), .toneCurve(curve)], proxyEdges: [160, 96])
        }
    }

    @Test func grain() throws {
        try perPixel([.exposure(RenderPlan.Exposure(gain: 0.4)), .grain(RenderPlan.Grain(strength: 0.4, size: 0.02, roughness: 0.5))])
        try perPixel([.exposure(RenderPlan.Exposure(gain: 0.4)), .grain(RenderPlan.Grain(strength: 0.6, size: 0.002, roughness: 0, seed: 42))])
    }

    // MARK: Geometry

    /// Output (u, v) to the developed image: turned by `degrees`, each output pixel spanning
    /// `scale` source pixels, with a touch of perspective.
    func homography(turn degrees: Double, scale: Double, output: (Int, Int), source: (Int, Int), perspective: Double = 0) -> [Double] {
        let (c, s) = (cos(degrees * .pi / 180), sin(degrees * .pi / 180))
        let (wo, ho, ws, hs) = (Double(output.0), Double(output.1), Double(source.0), Double(source.1))
        let a = scale * c * wo / ws
        let b = -scale * s * ho / ws
        let d = scale * s * wo / hs
        let e = scale * c * ho / hs
        let g = 0.6 * perspective
        let h = -0.4 * perspective
        let w = 1 - 0.5 * g - 0.5 * h
        return [a, b, 0.5 * w - 0.5 * a - 0.5 * b, d, e, 0.5 * w - 0.5 * d - 0.5 * e, g, h, w]
    }

    @Test func geometry() throws {
        let source = chart(width: 190, height: 127)
        // Shrinking by about two and a quarter (blocks of 2, the last ones partial), turned, with
        // perspective, manual distortion, the file's own lens warp and lens vignetting.
        var g = RenderPlan.Geometry(
            outputAspect: 80.0 / 56, homography: homography(turn: 7, scale: 2.2, output: (80, 56), source: (190, 127), perspective: 0.08),
            distortion: [1.01, -0.08, 0.02, 0.004], centre: [0.52, 0.48],
            lens: RenderPlan.WarpRectilinear(radial: [1, 0.03, -0.01, 0.002], tangential: [0.001, -0.0005], centre: [0.49, 0.51]),
            vignette: RenderPlan.LensVignette(coefficients: [0.3, -0.1], exponent: 1.2))
        #expect(ReferenceRenderer.blockSize(g, sourceWidth: 190, sourceHeight: 127, width: 80, height: 56) == 2)
        var difference = try compare(renderer, plan([.geometry(g)]), developed: source, width: 80, height: 56)
        #expect(difference.meetsPerPixel, "\(difference)")
        // Enlarging, past the edges (clamped).
        g.homography = homography(turn: -20, scale: 0.6, output: (120, 90), source: (190, 127))
        g.outputAspect = 120.0 / 90
        difference = try compare(renderer, plan([.geometry(g)]), developed: source, width: 120, height: 90)
        #expect(difference.meetsPerPixel, "\(difference)")
        // Shrinking a lot: 10 source pixels to one, so blocks of 8 (the power of two at least 5).
        let small = RenderPlan.Geometry(outputAspect: 190.0 / 127, homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])
        #expect(ReferenceRenderer.blockSize(small, sourceWidth: 190, sourceHeight: 127, width: 19, height: 13) == 8)
        difference = try compare(renderer, plan([.geometry(small)]), developed: source, width: 19, height: 13)
        #expect(difference.meetsPerPixel, "\(difference)")
    }

    // MARK: Spatial stages

    let scene = chart(width: 160, height: 120, seed: 5)

    func spatial(_ stages: [RenderPlan.Stage], masks: [Mask] = [], proxyEdges: [Int] = [1024, 96, 64], sourceLocation: SourceLocation = #_sourceLocation) throws {
        for edge in proxyEdges {
            let difference = try compare(renderer, plan(stages, masks: masks, proxyEdge: edge), developed: scene, width: 160, height: 120)
            #expect(difference.meetsSpatial, "proxy edge \(edge): \(difference)", sourceLocation: sourceLocation)
        }
    }

    @Test func clarityUsesOnlyTheRequiredDirections() throws {
        func fields(_ global: Double, _ local: Double, masks: Int) throws -> RenderRun.ToneFields {
            let tone = RenderPlan.AdaptiveTone(amounts: .init(clarity: global), local: [
                .init(mask: 0, value: .init(clarity: local))
            ])
            var program = RenderProgram()
            let run = program.run([.adaptiveTone(tone)], frame: (96, 64), locals: true, masks: masks, ending: .linear)
            for segment in run.segments {
                if case .adaptiveTone(_, _, let needs) = segment.spatial { return needs }
            }
            return []
        }
        let positive = try fields(0.5, -0.75, masks: 0)
        #expect(positive.needsProxy && !positive.needsBase)
        #expect(positive.contains(.clarity) && !positive.contains(.soften))
        let negative = try fields(-0.5, 0.75, masks: 0)
        #expect(negative.needsBase && !negative.contains(.clarity))
        #expect(negative.contains(.soften))
        let mixed = try fields(0.5, -0.75, masks: 1)
        #expect(mixed.contains([.clarity, .soften]))
        var split = Mask(area: MaskArea(type: "linear"))
        split.area.from = [0.1, 0.5]
        split.area.to = [0.9, 0.5]
        for sign: Double in [-1, 1] {
            let tone = RenderPlan.AdaptiveTone(amounts: .init(clarity: sign * 0.5), local: [
                .init(mask: 0, value: .init(clarity: -sign))
            ])
            try spatial([.adaptiveTone(tone)], masks: [split], proxyEdges: [160, 101, 63])
        }
    }

    @Test func clarityAtReflectedEdges() throws {
        let tone = RenderPlan.AdaptiveTone(amounts: .init(clarity: 0.8))
        for (w, h) in [(1, 1), (2, 1), (1, 15), (3, 5), (17, 16), (39, 67), (127, 95)] {
            let input = ReferenceImage(width: w, height: h) { x, y in
                let l = (x + 2 * y).isMultiple(of: 7) ? 0.00005 : 0.4
                return [l, l * 0.75, l * 0.3]
            }
            let diff = try compare(renderer, plan([.adaptiveTone(tone)]), developed: input, width: w, height: h)
            #expect(diff.meetsSpatial, "\(w) × \(h) · \(diff)")
        }
    }

    @Test func adaptiveFieldsFollowOnlyActiveAmountsAndMasks() throws {
        let tone = RenderPlan.AdaptiveTone(amounts: .init(texture: 0.3), local: [
            .init(mask: 0, value: .init(highlights: 0.2)), .init(mask: 1, value: .init(clarity: 0.2)),
        ])
        for count in 0...2 {
            var program = RenderProgram()
            let run = program.run([.adaptiveTone(tone)], frame: (96, 64), locals: true, masks: count, ending: .linear)
            guard case .adaptiveTone(_, _, let fields) = run.segments.last?.spatial else {
                Issue.record("missing texture operation")
                return
            }
            #expect(fields.contains(.texture))
            #expect(fields.needsProxy == (count > 0))
            #expect(fields.needsBase == (count > 0))
            #expect(fields.contains(.middles) == (count > 0))
            #expect(fields.contains(.clarity) == (count == 2))
        }
        try spatial([.adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(texture: 0.7)))])
    }

    @Test func lowLightHighlightRecoveryUsesTheWholeFrame() throws {
        let wall = ReferenceImage(width: 160, height: 120) { x, y in
            let level = 0.02 + 0.18 * Double(x + y) / 280
            return x < 36 ? [level, level, level] : [level, level * 0.26, level * 0.17]
        }
        var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.68, shadows: 0.35))
        let subject = ReferenceImage(width: 160, height: 120) { x, _ in
            let level = x < 96 ? 0.01 : 0.13
            return [level, level * 0.8, level * 0.56]
        }
        for ev in [-0.5, 0.45] {
            tone.recoveryEV = ev
            tone.shadowProtection = ev < 0 ? 0.4 : nil
            for scene in [wall, subject] {
                let difference = try compare(renderer, plan([.adaptiveTone(tone)], proxyEdge: 96), developed: scene, width: 160, height: 120)
                #expect(difference.meetsSpatial, "\(difference)")
            }
        }
    }

    @Test func shadowMeterUsesTheLastHistogramPassWithOrWithoutHighlightRanks() throws {
        let scene = ReferenceImage(width: 160, height: 120) { x, _ in
            let light = x < 8 ? 0.0009765625 : 0.125
            return [light, light, light]
        }
        for (h, s) in [(-0.68, 0.0), (0.0, 0.35), (-0.68, 0.35), (-0.35, 0.35)] {
            var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: h, shadows: s, dehaze: 0.12))
            tone.shadowExposureEV = 1.25
            let stages: [RenderPlan.Stage] = [.exposure(.init(gain: exp2(1.25))), .adaptiveTone(tone)]
            let result = try compare(renderer, plan(stages, proxyEdge: 160), developed: scene, width: 160, height: 120)
            #expect(result.meetsSpatial, "\(result)")
        }
    }

    @Test func combinedToneGainKeepsItsOrderOnTheGPU() throws {
        // A small group of lights in a very dark frame puts the steep part
        // of both knees on the same interval. Read the actual table before
        // filtering or a display transform can hide a reversal.
        let picture = ReferenceImage(width: 128, height: 48) { x, _ in
            let light = x < 124 ? exp2(-11.0) : 0.125
            return [light, light, light]
        }
        let texture = try gpu.texture(width: picture.width, height: picture.height, format: .rgba32Float, label: "meter")
        var rgba = [Float]()
        for i in stride(from: 0, to: picture.pixels.count, by: 3) {
            rgba += [picture.pixels[i], picture.pixels[i + 1], picture.pixels[i + 2], 1]
        }
        try rgba.withUnsafeBytes { try gpu.write($0, rowBytes: picture.width * 16, to: texture) }
        var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -1, shadows: 1))
        tone.shadowExposureEV = 0
        tone.shadowLevels = .init(whites: 0, blacks: 0, contrast: 0)
        let pass = try RenderPass(renderer: renderer, plan: plan([.adaptiveTone(tone)]), source: ImageSource(picture),
                                  width: picture.width, height: picture.height, mattes: MaskMattes(), output: .linear,
                                  transients: Transients(gpu: gpu))
        var commands = Commands()
        let fields = try pass.adaptiveToneFields(texture, tone, needs: [.middles], commands: &commands)
        guard case .adaptiveTone(_, _, _, let table?) = fields else {
            Issue.record("Missing global shadow curve")
            return
        }
        let read = commands.read(table)
        try gpu.run(commands, label: "combined tone curve")
        let values = read.floats
        try #require(table.width == 259)
        let light = (0..<256).map { i in Float(i) / 8 + values[4 * (3 + i)] }
        let slopes = (1..<256).map { (light[$0] - light[$0 - 1]) * 8 }
        #expect(slopes.allSatisfy { $0 >= 0.0299 })
        #expect(slopes.contains { $0 < 0.031 })
    }

    @Test func measuredShadowCurveSharesItsMeterWithMasksAndAirlight() throws {
        var split = Mask(area: MaskArea(type: "linear"))
        split.area.from = [0.1, 0.5]
        split.area.to = [0.9, 0.5]
        for h in [-1.0, 0, 0.4] {
            var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: h, shadows: 1, clarity: 0.45, dehaze: 0.12),
                                               local: [.init(mask: 0, value: .init(highlights: 0.2, shadows: -1.25))])
            tone.shadowExposureEV = -1.25
            tone.shadowLevels = .init(whites: 8, blacks: -10, contrast: 17)
            try spatial([.adaptiveTone(tone)], masks: [split], proxyEdges: [160, 101, 63])
        }
    }

    @Test func uniformLiftCancelsWhenEitherPositiveControlIsMasked() throws {
        var split = Mask(area: MaskArea(type: "linear"))
        split.area.from = [0.2, 0.5]
        split.area.to = [0.8, 0.5]
        for (h, s) in [(-0.6, 0.0), (0, -0.75), (0.25, 0.25)] {
            var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: 0.6, shadows: 0.75),
                                               local: [.init(mask: 0, value: .init(highlights: h, shadows: s))])
            tone.shadowLevels = .init(whites: 15, blacks: -5, contrast: 0)
            tone.shadowAmplification = 0.6
            tone.shadowExposureEV = -2
            try spatial([.adaptiveTone(tone)], masks: [split], proxyEdges: [160, 63])
        }
    }

    @Test func measuredShadowCurveHandlesSparseLightsAndCollapsedRanks() throws {
        for (w, h) in [(1, 1), (2, 1), (1, 15), (3, 5), (127, 95)] {
            let scene = ReferenceImage(width: w, height: h) { x, y in
                if x < w / 20 { return [1.25, 0.4, 0.7] }
                let light = exp2(-12.0 + 7 * Double(x) / Double(w))
                return y.isMultiple(of: 3) ? [light, light, light] : [1.3 * light, light, 0.3 * light]
            }
            var tone = RenderPlan.AdaptiveTone(amounts: .init(shadows: 0.75))
            tone.shadowExposureEV = 1
            tone.shadowLevels = .init(whites: 0, blacks: 0, contrast: 0)
            let result = try compare(renderer, plan([.adaptiveTone(tone)], proxyEdge: 128), developed: scene, width: w, height: h)
            #expect(result.meetsSpatial, "\(result)")
        }
    }

    @Test func loweringShadowsInDimAndBacklitScenes() throws {
        for span in [0.1, 3.0, 8.0] {
            let scene = ReferenceImage(width: 128, height: 96) { x, _ in
                let value = exp2(-6.0 + span * Double(x) / 128)
                return [value * 1.75, value, value * 0.25]
            }
            for amount in [-0.25, -1.0] {
                var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: 0.2, shadows: amount))
                tone.shadowExposureEV = 0
                tone.shadowDarkening = 1.5
                tone.shadowBaselineEV = 1.25
                let result = try compare(renderer, plan([.adaptiveTone(tone)], proxyEdge: 128),
                                         developed: scene, width: 128, height: 96)
                #expect(result.meetsSpatial, "\(result)")
            }
        }
    }

    @Test func upperShadowsAreConstrainedTogetherWithTheRestOfTheCurve() throws {
        let scene = ReferenceImage(width: 128, height: 96) { x, _ in
            let v = exp2(-5.0 + 2.0 * Double(x) / 128)
            return [1.5 * v, v, 0.5 * v]
        }
        var tone = RenderPlan.AdaptiveTone(amounts: .init(shadows: 1))
        tone.shadowExposureEV = 0
        tone.shadowLevels = .init(whites: 0, blacks: 0, contrast: 0)
        tone.shadowTaper = 0.3
        let result = try compare(renderer, plan([.adaptiveTone(tone)], proxyEdge: 128),
                                 developed: scene, width: scene.width, height: scene.height)
        #expect(result.meetsSpatial, "\(result)")
    }

    @Test func positiveShadowsMeterDarkNoiseAcrossTheFrame() throws {
        for flat in [false, true] {
            let scene = ReferenceImage(width: 128, height: 96) { x, y in
                let dark = (x - y) % 16 == 0
                let v = flat ? (x < 64 ? 0.009 : 0.021) : (dark ? 0.0004 : x < 64 ? 0.031 : 0.14)
                return [v, v, v]
            }
            var tone = RenderPlan.AdaptiveTone(amounts: .init(shadows: 0.85))
            tone.shadowExposureEV = 0
            tone.shadowLevels = .init(whites: 0, blacks: 0, contrast: 0)
            let result = try compare(renderer, plan([.adaptiveTone(tone)], proxyEdge: 128),
                                     developed: scene, width: scene.width, height: scene.height)
            #expect(result.meetsSpatial, "\(result)")
        }
    }

    @Test func highlightRanksCanShareOrSplitHistogramBins() throws {
        var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.68, shadows: -0.5, dehaze: 0.2))
        tone.recoveryEV = -0.5
        tone.shadowProtection = 0.4
        for light in [0.125, 0.56, 0.94, 3.2] {
            let scene = ReferenceImage(width: 160, height: 120) { x, y in
                if y < 6 { return [light, light, light] }
                if light < 0.5 { return [0.001, 0.001, 0.001] }
                if x < 30 { return [0.56, 0.56, 0.56] }
                let wall = 0.01 + 0.02 * Double(y) / 120
                return [wall, wall * 0.6, wall * 0.15]
            }
            let difference = try compare(renderer, plan([.adaptiveTone(tone)], proxyEdge: 96), developed: scene, width: 160, height: 120)
            #expect(difference.meetsSpatial, "\(difference)")
        }
    }

    @Test func deepShadowsInADimFrameWithBrightLights() throws {
        let scene = ReferenceImage(width: 160, height: 120) { x, y in
            let stop = x < 128 ? -12 + 8 * Double(x) / 128 : -1.5
            let light = exp2(stop)
            return y < 60 ? [light, light, light] : [1.5 * light, light, 0.6 * light]
        }
        for exposure in [-1.0, 0, 1.25] {
            for (highlights, shadows) in [(0.0, 1.0), (-0.35, 0.68), (-0.68, 0.35), (-0.1, 0.9)] {
                var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: highlights, shadows: shadows))
                tone.shadowExposureEV = exposure
                if highlights == -0.1 { tone.amounts.dehaze = 0.4 }
                let stages: [RenderPlan.Stage] = [.exposure(.init(gain: exp2(exposure))), .adaptiveTone(tone)]
                let difference = try compare(renderer, plan(stages, proxyEdge: 96), developed: scene, width: 160, height: 120)
                #expect(difference.meetsSpatial, "\(difference)")
            }
        }
    }

    @Test func positiveShadowsWhenExposureDarkensANarrowRange() throws {
        let scene = ReferenceImage(width: 160, height: 120) { x, _ in
            let level = exp2(-5.0 + 2.0 * Double(x) / 160)
            return [level, level, level]
        }
        for exposure in [-2.0, -0.75, 0] {
            for highlights in [0.0, -0.8] {
                var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: highlights, shadows: 0.6))
                tone.shadowExposureEV = exposure
                let stages: [RenderPlan.Stage] = [.exposure(.init(gain: exp2(exposure))), .adaptiveTone(tone)]
                let difference = try compare(renderer, plan(stages, proxyEdge: 96), developed: scene, width: 160, height: 120)
                #expect(difference.meetsSpatial, "\(difference)")
            }
        }
    }

    @Test func positiveShadowsInABacklitFrame() throws {
        let scene = ReferenceImage(width: 160, height: 120) { x, _ in
            let level = x < 128 ? exp2(-7 + 7 * Double(x) / 128) : 1.8
            return [level, level, level]
        }
        for exposure in [-0.75, 0, 1.25] {
            for recovery in [0.0, -0.68] {
                var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: recovery, shadows: 0.35))
                tone.shadowExposureEV = exposure
                let stages: [RenderPlan.Stage] = [.exposure(.init(gain: exp2(exposure))), .adaptiveTone(tone)]
                let difference = try compare(renderer, plan(stages, proxyEdge: 96), developed: scene, width: 160, height: 120)
                #expect(difference.meetsSpatial, "\(difference)")
            }
        }
    }

    @Test func dehazeRepeatsAtTheBoundaryOfAClearRegion() throws {
        // A wide band with no blue has zero veil in the interior. Offset
        // the edge so clear and hazy pixels share a workgroup.
        let scene = ReferenceImage(width: 512, height: 224) { x, _ in
            x < 207 ? [0.8125, 0.25, 0] : [1, 0.5, 0.75]
        }
        for amount in [-0.28, 0.28] {
            let tone = RenderPlan.AdaptiveTone(amounts: .init(dehaze: amount))
            let edit = plan([.adaptiveTone(tone)])
            func draw() throws -> [Float] {
                try renderOnGPU(renderer, edit, scene, width: scene.width, height: scene.height, encoded: false)
            }
            let first = try draw()
            for _ in 0..<3 {
                let next = try draw()
                let identical = first.elementsEqual(next)
                #expect(identical, "Dehaze \(amount) changed pixels on a repeat render")
            }
        }
    }

    @Test func positiveDehazeWithColoredAirlight() throws {
        let scene = ReferenceImage(width: 160, height: 120) { x, y in
            if x < 36 && y < 36 { return [0.5, 0.625, 0.75] }
            let level = 0.1 + 0.6 * Double(y) / 120
            return [level, level * 0.75, level * 0.25]
        }
        for amount in [0.5, 1.35] {
            let tone = RenderPlan.AdaptiveTone(amounts: .init(dehaze: amount))
            let difference = try compare(renderer, plan([.adaptiveTone(tone)], proxyEdge: 96), developed: scene, width: 160, height: 120)
            #expect(difference.meetsSpatial, "\(difference)")
        }
    }

    @Test func positiveDehazeFollowsADimFramesBrightness() throws {
        // A dim frame takes less of the global amount. A mask keeps its own.
        let scene = ReferenceImage(width: 160, height: 120) { x, y in
            if x < 36 && y < 36 { return [0.05, 0.0625, 0.075] }
            let level = 0.01 + 0.06 * Double(y) / 120
            return [level, level * 0.75, level * 0.25]
        }
        for (amount, local) in [(0.5, 0.0), (1.0, 0.0), (0.6, 0.3)] {
            let mask = Mask(area: MaskArea(type: "radial"))
            let tone = RenderPlan.AdaptiveTone(amounts: .init(dehaze: amount),
                                               local: local == 0 ? [] : [.init(mask: 0, value: .init(dehaze: local))])
            let edit = plan([.adaptiveTone(tone)], masks: local == 0 ? [] : [mask], proxyEdge: 96)
            let difference = try compare(renderer, edit, developed: scene, width: 160, height: 120)
            #expect(difference.meetsSpatial, "Dehaze \(amount) local \(local): \(difference)")
        }
    }

    @Test func dehazeWithBrightWhiteCoreAndColouredSurround() throws {
        let scene = ReferenceImage(width: 313, height: 160) { x, y in
            if (80..<84).contains(x), (80..<84).contains(y) { return [2, 2, 2] }
            if (72..<92).contains(x), (72..<92).contains(y) { return [0.625, 0.375, 0.15625] }
            return [0.1875, 0.1875, 0.1875]
        }
        for amount in [-0.7, 0.7] {
            let tone = RenderPlan.AdaptiveTone(amounts: .init(dehaze: amount))
            let difference = try compare(renderer, plan([.adaptiveTone(tone)], proxyEdge: 313),
                                         developed: scene, width: scene.width, height: scene.height)
            #expect(difference.meetsSpatial, "\(difference)")
        }
    }

    @Test func warmHighlightShoulder() throws {
        let defaults = PhotoDefaults(temperature: 2366, tint: -9)
        let warm = RenderPlan(state: EditingState(defaults: defaults), defaults: defaults, aspect: 1.5, camera: "Apple")
        try perPixel(warm.stages)
    }

    /// Clarity past `Clarity.frameStart` adds its frame-scale response, globally and in a mask.
    @Test func clarityFrameResponse() throws {
        let mask = Mask(area: MaskArea(type: "radial"))
        for (global, local) in [(1.0, 0.0), (0.3, 0.0), (0.08, 0.5), (0.5, -0.4)] {
            let tone = RenderPlan.AdaptiveTone(amounts: .init(clarity: global),
                                               local: local == 0 ? [] : [.init(mask: 0, value: .init(clarity: local))])
            let edit = plan([.exposure(.init(gain: 1.2)), .adaptiveTone(tone)], masks: local == 0 ? [] : [mask], proxyEdge: 300)
            let difference = try compare(renderer, edit, developed: chart(width: 400, height: 260, seed: 9), width: 400, height: 260)
            #expect(difference.meetsSpatial, "Clarity \(global) local \(local): \(difference)")
        }
    }

    @Test func adaptiveTone() throws {
        try spatial([.adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.7, shadows: 0.6)))])
        try spatial([.adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(clarity: 0.6, texture: 0.7)))])
        try spatial([.adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(highlights: 0.4, shadows: -0.3, clarity: -0.5, texture: -0.6, dehaze: 0.5)))])
        try spatial([.adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(dehaze: -0.7)))])
    }

    /// Lightroom Classic 16.0.1, a 4096-wide linear DNG with single-column
    /// lines 32% brighter than the surround. Feed the unsharpened export
    /// directly into Detail to isolate it from the choice of camera profile.
    @Test(arguments: [false, true])
    func nativeLineContrastMatchesLightroom(masked: Bool) throws {
        let surround = [0.07094, 0.21450, 0.40529, 0.58556, 0.75939, 0.86811, 0.93730, 0.97485]
        let line = [0.10409, 0.27289, 0.48826, 0.67455, 0.83022, 0.91862, 0.96595, 0.98643]
        let target = masked
            ? [0.10409, 0.27646, 0.50158, 0.69247, 0.84206, 0.92155, 0.96602, 0.98643]
            : [0.11038, 0.30809, 0.53568, 0.72448, 0.87141, 0.93594, 0.96765, 0.98643]
        let lines = ReferenceImage(width: 4096, height: 16) { x, _ in
            let level = x % 512 == 256 ? line[x / 512] : surround[x / 512]
            return Array(repeating: ColorPipeline.decode(level), count: 3)
        }
        var detail = RenderPlan.Detail(sharpen: 50.0 / 150)
        detail.sharpenRadius = 1.4
        detail.edgeMasking = masked ? 50 : 0
        let result = try renderOnGPU(renderer, plan([.detail(detail)]), lines, width: 4096, height: 16, encoded: false)
        for i in target.indices {
            let at = (8 * 4096 + i * 512 + 256) * 3
            let value = ColorPipeline.encode(Double(result[at + 1]))
            #expect(abs(value - target[i]) < 0.008, "line \(i), encoded \(value), Lightroom \(target[i])")
        }
    }

    /// Sharpening in the paired Lightroom exports leaves the black point
    /// alone even at a strong edge. Check a 12 MP capture's native width.
    @Test func nativeDetailRetainsShadowsAtBrightEdges() throws {
        let scene = ReferenceImage(width: 4032, height: 16) { x, _ in
            let level = [0.0, 0.9, 0.001, 0.9, 0.01, 0.9, 0.02, 0.9][x % 8]
            return Array(repeating: ColorPipeline.decode(level), count: 3)
        }
        var detail = RenderPlan.Detail(sharpen: 95.0 / 150)
        detail.sharpenDetail = 55
        let pixels = try renderOnGPU(renderer, plan([.detail(detail)]), scene, width: 4032, height: 16, encoded: false)
        for x in [8, 10, 12, 14] {
            let actual = Double(pixels[(8 * 4032 + x) * 3])
            let input = Double(scene[x, 8][0])
            #expect(actual >= 0.99 * input)
            #expect(actual <= input + 1e-7)
        }
        #expect(Double(pixels[(8 * 4032 + 11) * 3]) > Double(scene[11, 8][0]))
    }

    @Test func detail() throws {
        try spatial([.detail(RenderPlan.Detail(sharpen: 0.8, radius: 0.006))], proxyEdges: [1024])
        var masked = RenderPlan.Detail(sharpen: 0.7, radius: 0.004)
        masked.sharpenRadius = 1.8
        masked.sharpenDetail = 65
        masked.edgeMasking = 80
        try spatial([.detail(masked)], proxyEdges: [1024])
        masked.radius = 0.01  // Exercise the two-pass blur of both moments as well.
        try spatial([.detail(masked)], proxyEdges: [1024])
        try spatial([.detail(RenderPlan.Detail(sharpen: -0.6, radius: 0.012))], proxyEdges: [1024])
        // Smoothing comes only through a mask.
        let everywhere = Mask(area: MaskArea(type: "frame"))
        try spatial(
            [.detail(RenderPlan.Detail(sharpen: 0.3, radius: 0.004, localSmooth: [RenderPlan.Local(mask: 0, value: 0.8)]))], masks: [everywhere],
            proxyEdges: [1024])
    }

    @Test func halation() throws {
        try spatial([.halation(RenderPlan.Halation(strength: 0.6, radius: 0.03, threshold: 0.5, color: [1, 0.45, 0.2]))])
    }

    // MARK: Whites, Blacks and Contrast

    /// Camera Raw's base curve as a RAW's plan has it, and none (a file that isn't RAW).
    var curves: [RenderPlan.Table] {
        let profile = FittedModel.Parameters.fitted.profile
        return [
            RenderPlan.table(.log2(minEV: -16, maxEV: 8)) { FittedModel.interp($0, profile.curveKnots, profile.colorLook.curve) },
            RenderPlan.table(.sRGB) { $0 },
        ]
    }

    /// A near-black blue sample from the neon stress case. In the 16-bit Lightroom
    /// export it stayed below 0.003 linear ProPhoto with Blacks at +100.
    @Test func liftingBlackDoesNotTurnBlueNoiseIntoLight() throws {
        let chart = ReferenceImage(width: 64, height: 32) { x, _ in
            if x < 8 { return [0, 0, x < 4 ? 0 : 0.000185] }
            return x < 56 ? [0.02, 0.02, 0.02] : [1, 1, 1]
        }
        let curve = RenderPlan.Table(encoding: .linear(min: 0, max: 1), values: [0, 1])
        for (whites, blacks) in [(0.0, 100.0), (-100.0, 0.0)] {
            let levels = RenderPlan.Levels(whites: whites, blacks: blacks, contrast: 0)
            let stages: [RenderPlan.Stage] = [.toneCurve(.init(curve: curve, levels: levels))]
            let rgb = try renderOnGPU(renderer, plan(stages), chart, width: 64, height: 32, encoded: false)
            let black = rgb[0], blue = rgb[4 * 3 + 2]
            if blacks == 100 { #expect(black > 0) }
            #expect(blue.isFinite && blue >= black && blue < black + 0.005)
        }
    }

    /// Whites, Blacks and Contrast after the tone curve, following the levels of the framed
    /// picture through exposure's gain and the curve: each at its fitted values, between them and
    /// together, both ways, over Camera Raw's curve and none, after spatial work, with local
    /// adjustments' own (fixed curves: one for R, G and B alike, then a hue-keeping one) blended
    /// in by their masks before them; and local adjustments' alone.
    @Test func toneLevels() throws {
        let settings: [RenderPlan.Levels] = [
            .init(whites: 100, blacks: 0, contrast: 0), .init(whites: -100, blacks: 0, contrast: 0), .init(whites: 0, blacks: 100, contrast: 0),
            .init(whites: 0, blacks: -100, contrast: 0), .init(whites: 0, blacks: 0, contrast: 100), .init(whites: 0, blacks: 0, contrast: -100),
            .init(whites: 50, blacks: -50, contrast: 50), .init(whites: 30, blacks: -65, contrast: 20), .init(whites: -75, blacks: 80, contrast: -35),
            .init(whites: 15, blacks: -10, contrast: 0), .init(whites: -8, blacks: -10, contrast: 0),
            .init(whites: 12, blacks: 8, contrast: -80), .init(whites: 0, blacks: 0, contrast: 0),
        ]
        var ring = Mask(area: MaskArea(type: "radial"))
        ring.area.width = 0.7
        ring.area.height = 0.6
        ring.area.feather = 0.5
        var corner = Mask(area: MaskArea(type: "linear"))
        corner.area.from = [0.2, 0.1]
        corner.area.to = [0.6, 0.7]
        func table(_ shape: (Double) -> Double) -> RenderPlan.Table {
            RenderPlan.Table(encoding: .sRGB, values: (0..<32).map { Float(shape(Double($0) / 31)) })
        }
        // Whites and Blacks: a lift of the darks and a pull of the lights, past 1 at the top.
        let channels = table { 0.04 + 1.02 * pow($0, 0.8) }
        // Contrast: an S around the middle, and its flat opposite.
        let more = table { $0 - 0.12 * sin(2 * .pi * $0) }
        let less = table { $0 + 0.08 * sin(2 * .pi * $0) }
        let tones = [
            RenderPlan.Local(mask: 0, value: RenderPlan.LocalTone(channels: channels, tone: more)),
            RenderPlan.Local(mask: 1, value: RenderPlan.LocalTone(tone: less)),
        ]
        // Exercise both scene gains and the local table offsets in one
        // program, with display contrast still using the picture meter.
        var scene = RenderPlan.ToneCurve(curve: curves[0], levels: .init(whites: 0, blacks: 0, contrast: 20), localTones: tones)
        scene.scene = .init(whites: -66, blacks: 95, gray: scene.middleGray(), linear: false)
        let combined = try compare(renderer, plan([.toneCurve(scene)], masks: [ring, corner]), developed: developed, width: 96, height: 64)
        #expect(combined.meetsPerPixel, "\(combined)")
        for curve in curves {
            for levels in settings {
                let stages: [RenderPlan.Stage] = [
                    .exposure(RenderPlan.Exposure(gain: 1.4)),
                    .adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.3, shadows: 0.2, clarity: 0.2))),
                    .toneCurve(RenderPlan.ToneCurve(curve: curve, levels: levels, localTones: tones)),
                ]
                let difference = try compare(renderer, plan(stages, masks: [ring, corner]), developed: developed, width: 96, height: 64)
                #expect(difference.meetsPerPixel, "\(levels): \(difference)")
            }
            // Only local adjustments': the photo's own at 0. The later one over the earlier.
            let stages: [RenderPlan.Stage] = [
                .exposure(RenderPlan.Exposure(gain: 0.8)),
                .toneCurve(RenderPlan.ToneCurve(
                    curve: curve, localTones: [
                        RenderPlan.Local(mask: 1, value: RenderPlan.LocalTone(channels: channels)),
                        RenderPlan.Local(mask: 0, value: RenderPlan.LocalTone(channels: table { pow($0, 1.3) }, tone: more)),
                    ])),
            ]
            let difference = try compare(renderer, plan(stages, masks: [ring, corner]), developed: developed, width: 96, height: 64)
            #expect(difference.meetsPerPixel, "local alone: \(difference)")
        }
    }

    /// Local adjustments' Temperature and Tint on display light right after the curve
    /// (`RenderPlan.Balance`, Camera Raw's fitted curves around each one's gains): warm, cool,
    /// magenta, green and mixed, over Camera Raw's curve and none, the later over the earlier where
    /// their masks meet; before their own Whites, Blacks and Contrast and the photo's levels, and
    /// after spatial work.
    @Test func localBalance() throws {
        var ring = Mask(area: MaskArea(type: "radial"))
        ring.area.width = 0.7
        ring.area.height = 0.6
        ring.area.feather = 0.5
        var corner = Mask(area: MaskArea(type: "linear"))
        corner.area.from = [0.2, 0.1]
        corner.area.to = [0.6, 0.7]
        func gains(temperature: Double, tint: Double) -> [Double] {
            FittedModel.localWhiteBalanceGains(temperature: temperature / 100, tint: tint / 100).map { pow(2, $0) }
        }
        let settings: [(Double, Double)] = [(100, 0), (-100, 0), (0, 100), (0, -100), (45, -30), (-20, 60)]
        let tones = [RenderPlan.Local(mask: 0, value: RenderPlan.LocalTone(channels: RenderPlan.Table(encoding: .sRGB, values: (0..<32).map {
            Float(0.04 + 1.02 * pow(Double($0) / 31, 0.8))
        })))]
        for curve in curves {
            for (temperature, tint) in settings {
                let balance = RenderPlan.Balance.fitted([
                    RenderPlan.Local(mask: 0, value: gains(temperature: temperature, tint: tint)),
                    RenderPlan.Local(mask: 1, value: gains(temperature: -tint, tint: temperature / 2)),
                ])
                let alone: [RenderPlan.Stage] = [.exposure(RenderPlan.Exposure(gain: 1.2)), .toneCurve(RenderPlan.ToneCurve(curve: curve, balance: balance))]
                let difference = try compare(renderer, plan(alone, masks: [ring, corner]), developed: developed, width: 96, height: 64)
                #expect(difference.meetsPerPixel, "\(temperature), \(tint): \(difference)")
            }
            let balance = RenderPlan.Balance.fitted([RenderPlan.Local(mask: 1, value: gains(temperature: 60, tint: -40))])
            let together: [RenderPlan.Stage] = [
                .exposure(RenderPlan.Exposure(gain: 1.4)),
                .adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.3, shadows: 0.2, clarity: 0.2))),
                .toneCurve(RenderPlan.ToneCurve(
                    curve: curve, levels: RenderPlan.Levels(whites: 30, blacks: -20, contrast: 25), localTones: tones, balance: balance)),
            ]
            let difference = try compare(renderer, plan(together, masks: [ring, corner]), developed: developed, width: 96, height: 64)
            #expect(difference.meetsPerPixel, "with Whites, Blacks and Contrast: \(difference)")
        }
    }

    /// The levels themselves, against `ReferenceRenderer.pictureLevels`: on blocks of several pixels
    /// and of one, on a long thin picture, on one where every block is the same (all ranks tie),
    /// and on one whose lights go past white (clipped before the levels are taken).
    @Test func pictureLevels() throws {
        let levels = RenderPlan.Levels(whites: 40, blacks: -30, contrast: 25)
        let pictures = [
            chart(width: 300, height: 200, seed: 3), chart(width: 60, height: 45, seed: 5), chart(width: 400, height: 9, seed: 6),
            ReferenceImage(width: 90, height: 70) { _, _ in [0.2, 0.18, 0.15] }, ReferenceImage(width: 1, height: 1) { _, _ in [0.5, 0.4, 0.3] },
            ReferenceImage(width: 120, height: 80) { x, y in [Double(x) / 30, Double(y) / 25, 0.4] },
        ]
        for curve in curves {
            for picture in pictures {
                let plan = plan([.exposure(RenderPlan.Exposure(gain: 1.3)), .toneCurve(RenderPlan.ToneCurve(curve: curve, levels: levels))])
                let transients = Transients(gpu: gpu)
                let pass = try RenderPass(
                    renderer: renderer, plan: plan, source: ImageSource(picture), width: picture.width, height: picture.height, mattes: MaskMattes(),
                    output: .linear, transients: transients)
                let measure = try #require(pass.levelsMeasure, "a tone curve with levels has them measured")
                let texture = try gpu.texture(width: picture.width, height: picture.height, format: .rgba32Float, label: "picture")
                var rgba: [Float] = []
                for index in stride(from: 0, to: picture.pixels.count, by: 3) { rgba += [picture.pixels[index], picture.pixels[index + 1], picture.pixels[index + 2], 1] }
                try rgba.withUnsafeBytes { try gpu.write($0, rowBytes: picture.width * 16, to: texture) }
                var commands = Commands()
                let found = try pass.levels(texture, gain: measure.gain, curve: measure.curve, model: measure.model, white: true, commands: &commands)
                let readback = commands.read(found)
                try gpu.run(commands, label: "levels")
                let measured = readback.floats
                let expected = ReferenceRenderer.pictureLevels(plan, picture)
                let got = (Double(measured[0]), Double(measured[1]), Double(measured[2]), Double(measured[3]))
                for (name, value, wanted) in [("p1", got.0, expected.p1), ("p50", got.1, expected.p50), ("p99.9", got.2, expected.p999), ("mean", got.3, expected.mean)] {
                    #expect(abs(value - wanted) <= 2e-6, "\(picture.width) × \(picture.height): \(name) \(value), expected \(wanted)")
                }
                // The frame's white (texel 13), in stops.
                let white = Double(measured[13 * 4])
                let wanted = try #require(expected.white)
                #expect(abs(white - wanted) <= 1e-4, "\(picture.width) × \(picture.height): white \(white), expected \(wanted)")
            }
        }
    }

    /// Spatial stages one after another: each segment's picture feeds the next's fields.
    @Test func spatialStagesInARow() throws {
        try spatial([
            .exposure(RenderPlan.Exposure(gain: 1.3)),
            .adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.5, shadows: 0.4, clarity: 0.3, texture: 0.3, dehaze: 0.2))),
            .vignette(RenderPlan.Vignette(amount: -0.3)),
            .detail(RenderPlan.Detail(sharpen: 0.5, radius: 0.005)),
            .halation(RenderPlan.Halation(strength: 0.4, radius: 0.02, threshold: 0.6, color: [1, 0.5, 0.3])),
            .grain(RenderPlan.Grain(strength: 0.2, size: 0.01, roughness: 0.3)),
        ])
    }

    // MARK: Frame areas

    /// Parts of the picture developed from other merges of the shot's frames, laid over it right
    /// after geometry by their masks (later over earlier), the masks measured on the photo alone:
    /// with the coarse tier from the frame and from a first pass.
    @Test func frameAreas() throws {
        var lower = Mask(area: MaskArea(type: "linear"))
        lower.area.from = [0.5, 0.9]
        lower.area.to = [0.5, 0.4]
        var bright = Mask(area: MaskArea(type: "radial"))
        bright.luminance = ValueRange(from: 0.4, to: 1, feather: 0.2)
        var local = Mask(area: MaskArea(type: "frame"))
        local.color = HueRange(hue: 120, range: 90)
        let stages: [RenderPlan.Stage] = [
            .geometry(RenderPlan.Geometry(outputAspect: 1.5, homography: homography(turn: 6, scale: 0.85, output: (96, 64), source: (120, 80)))),
            .exposure(RenderPlan.Exposure(gain: 1.2, local: [RenderPlan.Local(mask: 0, value: [1.5, 1.4, 1.2])])),
            .adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.4, shadows: 0.3, clarity: 0.2, texture: 0.3, dehaze: 0.1))),
        ]
        var plan = OscuruGPUTests.plan(stages, masks: [local, lower, bright])
        plan.raw.frames = FrameMerge(way: .single(1))
        plan.areas = [RenderPlan.FrameArea(mask: 1, way: .single(2)), RenderPlan.FrameArea(mask: 2, way: .single(3))]
        let developed = chart(width: 120, height: 80, seed: 5)
        let areas = [
            quantized(ReferenceImage(width: 120, height: 80, pixels: chart(width: 120, height: 80, seed: 6).pixels.map { $0 * 2.5 })),
            quantized(ReferenceImage(width: 120, height: 80, pixels: chart(width: 120, height: 80, seed: 7).pixels.enumerated().map { $0.offset % 3 == 2 ? $0.element * 3 : $0.element * 0.5 })),
        ]
        for edge in [1024, 40] {
            plan.proxyEdge = edge
            let difference = try compare(renderer, plan, developed: developed, areas: areas, width: 96, height: 64)
            #expect(difference.meetsSpatial, "proxy edge \(edge): \(difference)")
        }

        // The areas show: without them the picture is another.
        plan.proxyEdge = 1024
        let laid = try renderOnGPU(renderer, plan, developed, areas: areas, width: 96, height: 64, encoded: false)
        var bare = plan
        bare.areas = []
        let alone = try renderOnGPU(renderer, bare, developed, width: 96, height: 64, encoded: false)
        let moved = Difference(alone, laid, width: 96) { Lab(proPhoto: $0) }
        #expect(moved.mean > 2, "the areas moved the picture by only \(moved)")
    }

    // MARK: End to end

    /// A photo's own plan (the fitted base profile and curve, every global setting, a crop with a
    /// turn and a quarter turn, perspective, local adjustments through snapped, coloured and
    /// toned masks, with their own temperature, tint and whites), at sizes that take their coarse
    /// tier from the frame, an area average and a first pass.
    @Test func aPhotoEditedEveryWay() throws {
        var state = EditingState()
        try state.set([
            "Exposure2012": 0.4, "Contrast2012": 25, "Highlights2012": -40, "Shadows2012": 35, "Whites2012": 10, "Blacks2012": -15, "Texture": 20,
            "Clarity2012": 15, "Dehaze": 10, "Vibrance": 20, "Saturation": -5, "SplitToningShadowHue": 210, "SplitToningShadowSaturation": 20,
            "SplitToningHighlightHue": 40, "SplitToningHighlightSaturation": 15, "RedHue": 10, "BlueSaturation": -20, "ShadowTint": 10, "Sharpness": 60,
            "LensManualDistortionAmount": 15, "VignetteAmount": -30, "PerspectiveVertical": 12, "PostCropVignetteAmount": -25, "GrainAmount": 25,
            "GrainSize": 30, "HalationAmount": 30,
        ])
        try state.setLocal(
            name: "sky",
            settings: [
                "mask": ["area": ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.45]], "color": ["hue": 220, "range": 90]],
                "settings": ["LocalExposure2012": -0.6, "LocalDehaze": 30, "LocalSaturation": 20, "LocalTemperature": -20, "LocalTint": 8],
            ])
        try state.setLocal(
            name: "subject",
            settings: [
                "mask": ["area": ["type": "subject"], "refine": 0.7], "settings": [
                    "LocalShadows2012": 30, "LocalClarity2012": 20, "LocalTexture": -20, "LocalHue": 10, "LocalTemperature": 15, "LocalWhites2012": 10,
                ],
            ])
        try state.setLocal(
            name: "edges",
            settings: [
                "mask": ["area": ["type": "radial", "x": 0.5, "y": 0.5, "width": 0.8, "height": 0.8, "feather": 0.7], "invert": true, "luminance": ["from": 0, "to": 0.6]],
                "settings": ["LocalExposure2012": -0.3, "LocalSharpness": -40, "LocalLuminanceNoise": 30],
            ])
        state.crop.x = 0.05
        state.crop.y = 0.08
        state.crop.width = 0.85
        state.crop.height = 0.8
        state.crop.angle = 3
        state.crop.rotation = 90
        var plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 1.5)
        #expect(
            plan.stages.contains { if case .toneCurve(let tone) = $0 { tone.balance?.local.count == 2 && tone.localTones.count == 1 } else { false } },
            "the local adjustments' temperature, tint and whites are in the plan")
        let geometry = try #require(plan.stages.lazy.compactMap { stage -> RenderPlan.Geometry? in
            if case .geometry(let geometry) = stage { return geometry }
            return nil
        }.first)
        let subject = ReferenceMatte(width: 30, height: 40, values: (0..<1200).map { (index: Int) -> Float in
            let x = Double(index % 30) / 30
            let y = Double(index / 30) / 40
            let value: Double = 1.5 - hypot(x - 0.5, y - 0.6) * 5
            return Float(Swift.max(0, Swift.min(1, value)))
        })
        let source = chart(width: 240, height: 160, seed: 21)
        let height = 150
        let width = Int((Double(height) * geometry.outputAspect).rounded())
        for edge in [1024, 120, 64] {
            plan.proxyEdge = edge
            let difference = try compare(renderer, plan, developed: source, width: width, height: height, mattes: Mattes(areas: ["subject": subject]), encoded: true)
            #expect(difference.meetsSpatial, "proxy edge \(edge): \(difference)")
        }
    }
}

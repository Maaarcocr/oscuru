import Foundation
import Testing

@testable import OscuruCore
@testable import OscuruGPU

/// Masks on the graphics processor against `ReferenceRenderer`'s weights, and local adjustments
/// through them.
@Suite(.serialized)
struct MaskTests {
    let gpu: GPU
    let renderer: Renderer

    init() throws {
        gpu = try GPU.shared()
        renderer = try Renderer(gpu: gpu)
    }

    let scene = chart(width: 160, height: 120, seed: 9)

    /// A subject blob and a depth estimate falling away up the frame, at their own sizes.
    let mattes: Mattes = {
        let subject = ReferenceMatte(width: 40, height: 30, values: (0..<1200).map { (index: Int) -> Float in
            let x = Double(index % 40) / 40
            let y = Double(index / 40) / 30
            let value: Double = 1.6 - hypot(x - 0.45, y - 0.55) * 6
            return Float(Swift.max(0, Swift.min(1, value)))
        })
        let depth = ReferenceMatte(width: 32, height: 24, values: (0..<768).map { (index: Int) -> Float in
            let down: Double = Double(index / 32) / 23 * 0.9
            let across: Double = 0.05 * Double(index % 32) / 31
            return Float(1 - down - across)
        })
        return Mattes(areas: ["subject": subject, "people": subject], depth: depth)
    }()

    func area(_ type: String, _ configure: (inout MaskArea) -> Void = { _ in }) -> MaskArea {
        var area = MaskArea(type: type)
        configure(&area)
        return area
    }

    /// The masks as `ReferenceRenderer.pass` works them out for the frame, its first pass
    /// included: through the plan's geometry, areas on the sensor placed by its orientation.
    func referenceMasks(_ plan: RenderPlan, width: Int, height: Int, inputs: ReferenceRenderer.MaskInputs) -> [[Float]] {
        let geometry = plan.geometryStage ?? RenderPlan.Geometry(outputAspect: Double(width) / Double(height), homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])
        var inputs = inputs
        inputs.sensor = ReferenceRenderer.SensorFrame(geometry: geometry, developedWidth: scene.width, developedHeight: scene.height, orientation: plan.orientation)
        var coarse: ReferenceRenderer.Coarse?
        if Swift.max(width, height) > 2 * plan.proxyEdge {
            let (pw, ph) = ReferenceRenderer.proxySize(width: width, height: height, edge: plan.proxyEdge)
            coarse = ReferenceRenderer.pass(plan, framed: ReferenceRenderer.resample(scene, geometry: geometry, width: 2 * pw, height: 2 * ph), inputs: inputs, coarse: nil).1
        }
        let framed = ReferenceRenderer.resample(scene, geometry: geometry, width: width, height: height)
        // The levels Whites, Blacks and Contrast follow, measured as ReferenceRenderer.pass does.
        let leveled = plan.stages.contains { if case .toneCurve(let tone) = $0 { tone.levels != nil } else { false } }
        let levels = leveled ? ReferenceRenderer.pictureLevels(plan, coarse?.framed ?? ReferenceRenderer.proxy(framed, edge: plan.proxyEdge)) : nil
        var used: [Int: ReferenceImage] = [:]
        func measured(original: Bool) -> ReferenceImage {
            ReferenceRenderer.toDisplayP3(
                ReferenceRenderer.run(
                    ReferenceRenderer.measurementStages(plan, original: original), on: framed, weights: [], proxyEdge: plan.proxyEdge,
                    coarse: original ? coarse?.original : coarse?.current, used: &used, levels: levels))
        }
        let current = measured(original: false)
        let original = measured(original: true)
        return plan.masks.map { entry in
            let isOriginal = entry.mask.measure == "original"
            let picture = isOriginal ? original : current
            let proxy = (isOriginal ? coarse?.originalMeasured : coarse?.currentMeasured) ?? ReferenceRenderer.proxy(picture, edge: plan.proxyEdge)
            return ReferenceRenderer.mask(entry.mask, width: width, height: height, measured: picture, inputs: inputs, proxyEdge: plan.proxyEdge, measuredProxy: proxy)
        }
    }

    /// Every mask's weights from both renderers: the largest and the mean difference, per mask.
    func compareMasks(
        _ masks: [Mask], stages: [RenderPlan.Stage] = [], width: Int = 160, height: Int = 120, proxyEdge: Int = 1024, orientation: Int = 1,
        mattes given: Mattes? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        var plan = plan(stages, masks: masks, proxyEdge: proxyEdge)
        plan.orientation = orientation
        let mattes = given ?? self.mattes
        let expected = referenceMasks(plan, width: width, height: height, inputs: mattes.reference)
        let texture = try renderer.masks(plan, source: ImageSource(scene), width: width, height: height, mattes: mattes.gpu)
        var layers: [[Float]] = []
        for layer in 0..<texture.layers {
            var readback: Readback?
            try gpu.run("read masks") { readback = $0.read(texture, layer: layer) }
            layers.append(try #require(readback).floats)
        }
        for (index, weights) in expected.enumerated() {
            var worst = 0.0
            var at = 0
            var total = 0.0
            for pixel in 0..<(width * height) {
                let value = Double(layers[index / 4][pixel * 4 + index % 4])
                let difference = abs(value - Double(weights[pixel]))
                total += difference
                if difference > worst || difference.isNaN {
                    worst = difference.isNaN ? .infinity : difference
                    at = pixel
                }
            }
            let mean = total / Double(width * height)
            let coverage = weights.reduce(0) { $0 + Double($1) } / Double(width * height)
            if ProcessInfo.processInfo.environment["RENDERER_REPORT"] != nil {
                print("REPORT mask \(index) proxy \(proxyEdge) orientation \(orientation): mean \(mean), max \(worst) at (\(at % width), \(at / width)), covering \(coverage)")
            }
            // Half floats hold 11 bits: a weight is kept to within about 5e-4.
            #expect(
                worst <= 0.004 && mean <= 0.0005,
                "mask \(index): max difference \(worst) at (\(at % width), \(at / width)) (expected \(weights[at])), mean \(mean)", sourceLocation: sourceLocation)
        }
    }

    @Test func areas() throws {
        try compareMasks([
            Mask(area: area("radial") { $0.x = 0.4; $0.y = 0.6; $0.width = 0.5; $0.height = 0.3; $0.angle = 25; $0.feather = 0.6 }),
            Mask(area: area("linear") { $0.from = [0.2, 0.1]; $0.to = [0.6, 0.7] }),
            Mask(area: area("frame")),
            Mask(area: area("outline") { $0.points = [[0.1, 0.1], [0.8, 0.2], [0.5, 0.45], [0.9, 0.9], [0.2, 0.7]]; $0.feather = 0.02 }),
            Mask(area: area("brush") { $0.strokes = [[[0.1, 0.5], [0.3, 0.4], [0.6, 0.6]], [[0.8, 0.2]]]; $0.size = 0.06; $0.feather = 0.01 }),
            Mask(area: area("subject")),
            Mask(area: area("sky")),
            Mask(area: area("people") { $0.invert = true }),
            Mask(area: area("everything-else")),
        ])
    }

    /// A subject, people, object or sky area whose model found nothing (no matte, or none of it
    /// reaching `ReferenceRenderer.foundMatte`) is empty, inverted or not: with no subject there is
    /// no background either. A found one inverts, and a whole mask still inverts.
    @Test func areasThatFoundNothing() throws {
        var mattes = self.mattes
        mattes.areas["people"] = ReferenceMatte(width: 8, height: 6, values: (0..<48).map { Float($0 % 7) / 14 })
        mattes.areas["sky"] = ReferenceMatte(width: 1, height: 1, values: [0.5])
        var everythingBut = Mask(area: area("frame"))
        everythingBut.subtract = [area("object") { $0.invert = true }]
        var none = Mask(area: area("people") { $0.invert = true })
        none.invert = true
        try compareMasks(
            [
                Mask(area: area("subject") { $0.invert = true }), Mask(area: area("people") { $0.invert = true }),
                Mask(area: area("object") { $0.invert = true }), Mask(area: area("sky") { $0.invert = true }), everythingBut, none,
            ], mattes: mattes)
        let empty = Mattes(depth: mattes.depth)
        try compareMasks([Mask(area: area("subject") { $0.invert = true }), Mask(area: area("sky") { $0.invert = true })], mattes: empty)
    }

    @Test func joinedCutAndInverted() throws {
        var joined = Mask(area: area("radial") { $0.x = 0.3; $0.feather = 0.3 })
        joined.add = [area("linear") { $0.from = [0.9, 0.9]; $0.to = [0.6, 0.5] }]
        joined.intersect = [area("outline") { $0.points = [[0, 0], [1, 0], [1, 0.8], [0, 0.6]] }]
        joined.subtract = [area("brush") { $0.strokes = [[[0.2, 0.2], [0.5, 0.5]]]; $0.size = 0.05 }, area("subject")]
        var inverted = joined
        inverted.invert = true
        try compareMasks([joined, inverted])
    }

    @Test func rangesAndDepth() throws {
        var tones = Mask(area: area("frame"))
        tones.luminance = ValueRange(from: 0.3, to: 0.7, feather: 0.1)
        var colours = Mask(area: area("radial") { $0.width = 0.9; $0.height = 0.9 })
        colours.color = HueRange(hue: 200, range: 60)
        var both = Mask(area: area("frame"))
        both.luminance = ValueRange(from: 0, to: 0.5, feather: 0.05)
        both.color = HueRange(hue: 20, range: 90)
        var original = both
        original.measure = "original"
        var near = Mask(area: area("frame"))
        near.depth = ValueRange(from: 0, to: 0.4, feather: 0.1)
        let stages: [RenderPlan.Stage] = [
            .exposure(RenderPlan.Exposure(gain: 2)),
            .profile(RenderPlan.Profile(maps: [], shadowTint: 0.5)),
            .adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(shadows: 0.5))),
            .toneCurve(RenderPlan.ToneCurve(curve: RenderPlan.Table(encoding: .sRGB, values: (0..<64).map { Float(pow(Double($0) / 63, 1.2)) }))),
            .vignette(RenderPlan.Vignette(amount: -0.5)),
        ]
        try compareMasks([tones, colours, both, original, near], stages: stages)
        try compareMasks([tones, original], stages: stages, proxyEdge: 64)
    }

    @Test func growShrinkAndSnap() throws {
        var grown = Mask(area: area("radial") { $0.feather = 0.1 })
        grown.grow = 0.05
        var shrunk = Mask(area: area("outline") { $0.points = [[0.2, 0.2], [0.8, 0.3], [0.6, 0.8]] })
        shrunk.grow = -0.03
        var snapped = Mask(area: area("radial") { $0.x = 0.71; $0.y = 0.3; $0.width = 0.3; $0.height = 0.4; $0.feather = 0 })
        snapped.refine = 1
        var gently = Mask(area: area("linear"))
        gently.refine = 0.3
        gently.grow = 0.02
        gently.luminance = ValueRange(from: 0.2, to: 1, feather: 0.1)
        var original = snapped
        original.measure = "original"
        let stages: [RenderPlan.Stage] = [.exposure(RenderPlan.Exposure(gain: 1.5)), .adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.5)))]
        for edge in [1024, 100, 64] {
            try compareMasks([grown, shrunk, snapped, gently, original], stages: stages, proxyEdge: edge)
        }
    }

    /// Radial and linear areas placed on the sensor, as Camera Raw stores them, under a turned and
    /// shrunk geometry with distortion, for each orientation stage 1 may have turned the photo by:
    /// over the frame, and on the coarse tier (grown) from the frame, an area average and a first pass.
    @Test func areasOnTheSensor() throws {
        func onSensor(_ type: String, _ configure: (inout MaskArea) -> Void) -> MaskArea {
            area(type) {
                $0.space = "sensor"
                configure(&$0)
            }
        }
        let soft = Mask(area: onSensor("radial") { $0.x = 0.35; $0.y = 0.6; $0.width = 0.5; $0.height = 0.3; $0.angle = 30; $0.feather = 0.5 })
        let sharp = Mask(area: onSensor("radial") { $0.x = 0.6; $0.y = 0.4; $0.width = 0.3; $0.height = 0.55; $0.angle = -65; $0.feather = 0 })
        let gradient = Mask(area: onSensor("linear") { $0.from = [0.2, 0.1]; $0.to = [0.6, 0.7] })
        let inverted = Mask(area: onSensor("linear") { $0.from = [0.9, 0.5]; $0.to = [0.6, 0.45]; $0.invert = true })
        var grown = Mask(area: onSensor("radial") { $0.x = 0.5; $0.y = 0.45; $0.width = 0.4; $0.height = 0.6; $0.angle = 15; $0.feather = 0.3 })
        grown.grow = 0.04
        // On the frame and on the sensor together.
        var joined = Mask(area: area("radial") { $0.x = 0.3; $0.feather = 0.3 })
        joined.add = [onSensor("linear") { $0.from = [0.5, 0]; $0.to = [0.5, 0.4] }]
        let turn = 4 * Double.pi / 180
        let (c, s) = (cos(turn) * 0.9, sin(turn) * 0.9)
        let geometry = RenderPlan.Geometry(
            outputAspect: 4.0 / 3, homography: [c, -s * 0.75, 0.5 - 0.5 * c + 0.5 * s * 0.75, s * 4 / 3, c, 0.5 - 0.5 * s * 4 / 3 - 0.5 * c, 0, 0, 1],
            distortion: [1, -0.04, 0, 0])
        for orientation in 1...8 {
            for edge in [1024, 100, 64] {
                try compareMasks([soft, sharp, gradient, inverted, grown, joined], stages: [.geometry(geometry)], proxyEdge: edge, orientation: orientation)
            }
        }
    }

    /// Tone bands of the luma's rank, as Camera Raw's luminance ranges are, with the ranks from the
    /// coarse tier's measured picture (the frame itself, an area average, a first pass), for both
    /// measurements (one through Whites, Blacks and Contrast), alone, with a colour range, grown
    /// and snapped.
    @Test func rankedTones() throws {
        var brightest = Mask(area: area("frame"))
        brightest.luminance = ValueRange(from: 0.8, to: 1, feather: 0.05, rank: true)
        var middle = Mask(area: area("radial") { $0.width = 0.9; $0.height = 0.8; $0.feather = 0.4 })
        middle.luminance = ValueRange(from: 0.3, to: 0.6, feather: 0.1, rank: true)
        middle.color = HueRange(hue: 30, range: 120)
        var darkest = Mask(area: area("frame"))
        darkest.luminance = ValueRange(from: 0, to: 0.25, feather: 0.1, rank: true)
        darkest.measure = "original"
        var grown = brightest
        grown.grow = 0.03
        var snapped = middle
        snapped.refine = 0.7
        let stages: [RenderPlan.Stage] = [
            .exposure(RenderPlan.Exposure(gain: 1.6)),
            .adaptiveTone(RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.4, shadows: 0.3))),
            .toneCurve(RenderPlan.ToneCurve(curve: RenderPlan.table(.sRGB) { $0 }, levels: RenderPlan.Levels(whites: 30, blacks: -20, contrast: 40))),
        ]
        for edge in [1024, 100, 64] {
            try compareMasks([brightest, middle, darkest, grown, snapped], stages: stages, proxyEdge: edge)
        }
    }

    /// Local adjustments through masks, end to end.
    @Test func localAdjustments() throws {
        var sky = Mask(area: area("linear") { $0.from = [0.5, 0]; $0.to = [0.5, 0.6] })
        sky.color = HueRange(hue: 220, range: 120)
        var subject = Mask(area: area("subject"))
        subject.refine = 0.8
        let ring = Mask(area: area("radial") { $0.width = 0.7; $0.height = 0.7; $0.feather = 0.8 })
        var cubeValues: [Float] = []
        for b in 0..<5 {
            for g in 0..<5 {
                for r in 0..<5 { cubeValues += [Float(r) / 4 * 0.9 + 0.05, Float(g) / 4, Float(b) / 4 * 0.8] }
            }
        }
        let cube = RenderPlan.Cube(size: 5, input: .sRGB, output: .sRGB, values: cubeValues)
        let curve = RenderPlan.Table(encoding: .sRGB, values: (0..<32).map { Float(pow(Double($0) / 31, 0.8)) })
        let stages: [RenderPlan.Stage] = [
            .exposure(RenderPlan.Exposure(gain: 1.2, local: [RenderPlan.Local(mask: 0, value: [0.6, 0.65, 0.8]), RenderPlan.Local(mask: 1, value: [1.5, 1.5, 1.5])])),
            // Dehaze 0.45, not 0.5: at 0.5 one pixel of this chart lands exactly where dehaze clips
            // it to black, and the half floats masks are kept in (a weight to about 5e-4) tip it
            // over, which the tone curve's steep toe then shows.
            .adaptiveTone(RenderPlan.AdaptiveTone(
                amounts: .init(shadows: 0.2),
                local: [RenderPlan.Local(mask: 1, value: .init(clarity: 0.6, texture: 0.4)), RenderPlan.Local(mask: 0, value: .init(dehaze: 0.45))])),
            .toneCurve(RenderPlan.ToneCurve(curve: RenderPlan.Table(encoding: .log2(minEV: -10, maxEV: 3), values: (0..<128).map { Float(Double($0) / 127) }), localTones: [RenderPlan.Local(mask: 2, value: RenderPlan.LocalTone(channels: curve))])),
            .pointColor(RenderPlan.PointColor(cube: nil, local: [RenderPlan.Local(mask: 1, value: cube)])),
            .detail(RenderPlan.Detail(sharpen: 0.2, localSharpen: [RenderPlan.Local(mask: 1, value: 0.5)], localSmooth: [RenderPlan.Local(mask: 0, value: 0.7)])),
        ]
        for edge in [1024, 64] {
            let difference = try compare(renderer, plan(stages, masks: [sky, subject, ring], proxyEdge: edge), developed: scene, width: 160, height: 120, mattes: mattes, encoded: true)
            #expect(difference.meetsSpatial, "proxy edge \(edge): \(difference)")
        }
    }
}

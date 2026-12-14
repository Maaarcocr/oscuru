import Foundation
import Testing

@testable import OscuruCore
@testable import OscuruGPU

/// Regions of a frame (an export's tiles, a zoomed-in preview) rendered on their own are the same
/// pixels as the whole frame's.
@Suite(.serialized)
struct TileTests {
    let gpu: GPU
    let renderer: Renderer

    init() throws {
        gpu = try GPU.shared()
        renderer = try Renderer(gpu: gpu)
    }

    /// Every spatial stage reaching across tile edges, local adjustments through masks that
    /// measure, rank, grow and snap or sit on the sensor of a turned photo, frame areas laid over by
    /// theirs, Whites, Blacks and Contrast following the picture's levels, and a turned, shrunk
    /// geometry.
    func plan(proxyEdge: Int) -> RenderPlan {
        var sky = Mask(area: MaskArea(type: "linear"))
        sky.color = HueRange(hue: 210, range: 120)
        var subject = Mask(area: MaskArea(type: "subject"))
        subject.refine = 0.6
        subject.grow = 0.02
        var dark = Mask(area: MaskArea(type: "frame"))
        dark.luminance = ValueRange(from: 0, to: 0.4, feather: 0.1)
        dark.measure = "original"
        var bright = Mask(area: MaskArea(type: "frame"))
        bright.luminance = ValueRange(from: 0.6, to: 1, feather: 0.1, rank: true)
        var spot = MaskArea(type: "radial")
        spot.space = "sensor"
        (spot.x, spot.y, spot.width, spot.height, spot.angle, spot.feather) = (0.6, 0.35, 0.45, 0.3, 20, 0.5)
        let turn = 4 * Double.pi / 180
        let (c, s) = (cos(turn) * 0.9, sin(turn) * 0.9)
        let stages: [RenderPlan.Stage] = [
            .geometry(RenderPlan.Geometry(outputAspect: 4.0 / 3, homography: [c, -s * 0.75, 0.5 - 0.5 * c + 0.5 * s * 0.75, s * 4 / 3, c, 0.5 - 0.5 * s * 4 / 3 - 0.5 * c, 0, 0, 1], distortion: [1, -0.05, 0, 0])),
            .exposure(RenderPlan.Exposure(gain: 1.4, local: [
                RenderPlan.Local(mask: 0, value: [0.7, 0.75, 0.9]), RenderPlan.Local(mask: 2, value: [1.6, 1.6, 1.6]),
                RenderPlan.Local(mask: 5, value: [0.8, 0.8, 0.85]), RenderPlan.Local(mask: 6, value: [1.3, 1.2, 1.0]),
            ])),
            .adaptiveTone(RenderPlan.AdaptiveTone(
                amounts: .init(highlights: -0.5, shadows: 0.4, clarity: 0.3, texture: 0.6, dehaze: 0.2),
                local: [RenderPlan.Local(mask: 1, value: .init(clarity: 0.5, texture: 0.5))])),
            .toneCurve(RenderPlan.ToneCurve(
                curve: RenderPlan.Table(encoding: .log2(minEV: -10, maxEV: 3), values: (0..<96).map { Float(pow(Double($0) / 95, 1.1)) }),
                levels: RenderPlan.Levels(whites: 25, blacks: -15, contrast: 30),
                localTones: [RenderPlan.Local(mask: 6, value: RenderPlan.LocalTone(
                    channels: RenderPlan.Table(encoding: .sRGB, values: (0..<24).map { Float(pow(Double($0) / 23, 0.85)) }),
                    tone: RenderPlan.Table(encoding: .sRGB, values: (0..<24).map { Float(pow(Double($0) / 23, 1.15)) })))])),
            .detail(RenderPlan.Detail(sharpen: 0.6, radius: 0.008, localSmooth: [RenderPlan.Local(mask: 2, value: 0.8)])),
            .vignette(RenderPlan.Vignette(amount: -0.3)),
            .halation(RenderPlan.Halation(strength: 0.4, radius: 0.03, threshold: 0.6, color: [1, 0.5, 0.3])),
            .grain(RenderPlan.Grain(strength: 0.2, size: 0.01, roughness: 0.4)),
        ]
        var still = Mask(area: MaskArea(type: "radial"))
        still.grow = 0.03
        var plan = OscuruGPUTests.plan(stages, masks: [sky, subject, dark, still, Mask(area: MaskArea(type: "linear")), bright, Mask(area: spot)], proxyEdge: proxyEdge)
        plan.orientation = 6
        plan.raw.frames = FrameMerge(way: .single(1))
        plan.areas = [RenderPlan.FrameArea(mask: 3, way: .single(2)), RenderPlan.FrameArea(mask: 4, way: .single(3))]
        return plan
    }

    /// The shot: the photo's own merge, and one for each frame area.
    func shot(_ plan: RenderPlan) -> (developed: ReferenceImage, areas: [ReferenceImage], source: SceneSource) {
        let developed = chart(width: 260, height: 190, seed: 4)
        let areas = [
            quantized(ReferenceImage(width: 260, height: 190, pixels: chart(width: 260, height: 190, seed: 8).pixels.map { $0 * 1.8 })),
            quantized(ReferenceImage(width: 260, height: 190, pixels: chart(width: 260, height: 190, seed: 9).pixels.map { $0 * 0.4 })),
        ]
        return (developed, areas, WaysSource(developed, plan: plan, areas: areas))
    }

    let mattes: Mattes = {
        let subject = ReferenceMatte(width: 24, height: 18, values: (0..<432).map { (index: Int) -> Float in
            let x = Double(index % 24) / 24 - 0.6
            let y = Double(index / 24) / 18 - 0.5
            return hypot(x, y) < 0.25 ? 1 : 0
        })
        return Mattes(areas: ["subject": subject])
    }()

    @Test func tilesAreTheWholeFramesPixels() throws {
        let plan = plan(proxyEdge: 64)
        let shot = shot(plan)
        let (width, height) = (200, 150)
        let frame = try FrameRender(renderer: renderer, plan: plan, source: shot.source, width: width, height: height, mattes: mattes.gpu, output: .linear)
        #expect(frame.rendersRegions)
        let whole = try rgb(of: try frame.render(frame.bounds), gpu: gpu)
        var tiled = [Float](repeating: .nan, count: width * height * 3)
        for top in stride(from: 0, to: height, by: 41) {
            for left in stride(from: 0, to: width, by: 53) {
                let tile = PixelRect(x: left, y: top, width: Swift.min(53, width - left), height: Swift.min(41, height - top))
                let pixels = try rgb(of: try frame.render(tile), gpu: gpu)
                for y in 0..<tile.height {
                    for x in 0..<tile.width {
                        for c in 0..<3 { tiled[((tile.y + y) * width + tile.x + x) * 3 + c] = pixels[(y * tile.width + x) * 3 + c] }
                    }
                }
            }
        }
        var worst: Float = 0
        var at = 0
        for index in whole.indices where !(abs(whole[index] - tiled[index]) <= worst) {
            worst = abs(whole[index] - tiled[index])
            at = index / 3
            if worst.isNaN { break }
        }
        #expect(worst == 0, "tiles differ from the whole frame by up to \(worst) at (\(at % width), \(at / width))")

        // And the tiles match the reference.
        let expected = ReferenceRenderer.renderLinear(plan, developed: shot.developed, areas: shot.areas, width: width, height: height, inputs: mattes.reference)
        let difference = Difference(expected.pixels, tiled, width: width) { Lab(proPhoto: $0) }
        #expect(difference.meetsSpatial, "\(difference)")
    }

    @Test func shrinkingStripesAtAnIntegerPhaseStillSamplesTheNeighbours() throws {
        // With a two-pixel step and this offset, every centre lands on a black stripe.
        // At that phase the cubic B-spline reads one sixth from each white neighbour.
        let source = ReferenceImage(width: 64, height: 64) { x, _ in
            let value = x.isMultiple(of: 2) ? 0.0 : 1.0
            return [value, value, value]
        }
        let g = RenderPlan.Geometry(outputAspect: 1, homography: [1, 0, -0.5 / 64, 0, 1, 0, 0, 0, 1])
        let plan = OscuruGPUTests.plan([.geometry(g)], proxyEdge: 8)
        let frame = try FrameRender(renderer: renderer, plan: plan, source: ImageSource(source), width: 32, height: 32, output: .linear)
        let tile = PixelRect(x: 7, y: 9, width: 19, height: 11)
        let pixels = try rgb(of: try frame.render(tile), gpu: gpu)
        #expect(pixels.allSatisfy { abs($0 - 1.0 / 3) < 1e-5 })
    }

    @Test func canvasUsesFrameCoordinatesAfterSpatialEffects() throws {
        var state = EditingState()
        try state.set(["PerspectiveScale": .number(50)])
        let geometry = RenderPlan.geometry(state.crop, aspect: 4.0 / 3, develop: state.develop)
        let plan = OscuruGPUTests.plan([
            .geometry(geometry), .exposure(.init(gain: 0.25)), .detail(.init(sharpen: 0.5, radius: 0.01)),
        ], proxyEdge: 16)
        let source = ReferenceImage(width: 64, height: 48) { _, _ in [0.5, 0.5, 0.5] }
        let frame = try FrameRender(renderer: renderer, plan: plan, source: ImageSource(source), width: 64, height: 48, output: .linear)
        let tile = PixelRect(x: 41, y: 30, width: 17, height: 13)
        let pixels = try rgb(of: try frame.render(tile), gpu: gpu)
        for y in 0..<tile.height {
            for x in 0..<tile.width {
                let covered = x + tile.x < 48 && y + tile.y < 36
                let value = pixels[(y * tile.width + x) * 3]
                #expect(abs(value - (covered ? 0.125 : 1)) < 1e-5)
            }
        }
    }

    @Test func manualDistortionCannotReflectThePhotoIntoTheCanvas() throws {
        var state = EditingState()
        try state.set(["PerspectiveScale": 50, "LensManualDistortionAmount": 100])
        let g = RenderPlan.geometry(state.crop, aspect: 4.0 / 3, develop: state.develop)
        let plan = OscuruGPUTests.plan([.geometry(g)], proxyEdge: 16)
        let source = ReferenceImage(width: 128, height: 96) { _, _ in [0.25, 0.25, 0.25] }
        let frame = try FrameRender(renderer: renderer, plan: plan, source: ImageSource(source), width: 128, height: 96, output: .linear)
        for y in [0, 84] {
            for x in [0, 112] {
                let (u, v) = ReferenceRenderer.place(g, Double(x) / 128, Double(y) / 96, sourceWidth: 128, sourceHeight: 96)
                #expect(!(0...1).contains(u) && !(0...1).contains(v))
                let tile = PixelRect(x: x, y: y, width: 16, height: 12)
                let pixels = try rgb(of: try frame.render(tile), gpu: gpu)
                #expect(pixels.allSatisfy { $0 == 1 })
            }
        }
        let middle = try rgb(of: try frame.render(PixelRect(x: 63, y: 47, width: 2, height: 2)), gpu: gpu)
        #expect(middle.allSatisfy { abs($0 - 0.25) < 1e-5 })
    }

    @Test func canvasEdgeBlendsOverOneOutputPixel() throws {
        var state = EditingState()
        try state.set(["PerspectiveX": 40])
        let geometry = RenderPlan.geometry(state.crop, aspect: 4.0 / 3, develop: state.develop)
        let plan = OscuruGPUTests.plan([.geometry(geometry)], proxyEdge: 16)
        let source = ReferenceImage(width: 128, height: 96) { _, _ in [0.25, 0.25, 0.25] }
        let frame = try FrameRender(renderer: renderer, plan: plan, source: ImageSource(source), width: 64, height: 48, output: .linear)
        let tile = PixelRect(x: 17, y: 24, width: 3, height: 1)
        let pixels = try rgb(of: try frame.render(tile), gpu: gpu)
        #expect(pixels[0] == 1)
        #expect(abs(pixels[3] - 0.7225) < 1e-5)
        #expect(abs(pixels[6] - 0.25) < 1e-5)
    }

    @Test func aTileOutsideOneEdgeStillSamplesAlongTheOtherAxis() throws {
        // Inspect the clamped pixels that spatial filters see before the canvas fill.
        let geometry = RenderPlan.Geometry(outputAspect: 4.0 / 3, homography: [1, 0, -0.125, 0, 1, 0, 0, 0, 1])
        let plan = OscuruGPUTests.plan([.geometry(geometry)], proxyEdge: 16)
        // Binary fractions survive the half-float source texture exactly.
        let source = ReferenceImage(width: 64, height: 48) { _, y in [Double(y) / 64, 0, 0] }
        let frame = try FrameRender(renderer: renderer, plan: plan, source: ImageSource(source), width: 64, height: 48, output: .linear)
        let strip = try rgb(of: try frame.render(PixelRect(x: 0, y: 0, width: 1, height: 48)), gpu: gpu)
        for y in 0..<48 { #expect(abs(strip[3 * y] - Float(y) / 64) < 1e-5) }
    }

    @Test func anUltrawideTiltCanPutTheHorizonInsideTheFrame() throws {
        var state = EditingState()
        try state.set(["PerspectiveHorizontal": 100, "PerspectiveVertical": 100, "LensManualDistortionAmount": -50])
        let g = RenderPlan.geometry(state.crop, aspect: 4.0 / 3, develop: state.develop, focalLength35mm: 10)
        #expect(g.homography[8] < 0)
        let corner = ReferenceRenderer.place(g, 0, 0, sourceWidth: 64, sourceHeight: 48)
        #expect(corner == (-1, -1))
        let pole = -g.homography[8] / g.homography[6]
        #expect(ReferenceRenderer.place(g, pole, 0, sourceWidth: 64, sourceHeight: 48) == (-1, -1))
        let plan = OscuruGPUTests.plan([.geometry(g)], proxyEdge: 16)
        let source = ReferenceImage(width: 64, height: 48) { _, _ in [0.25, 0.25, 0.25] }
        let frame = try FrameRender(renderer: renderer, plan: plan, source: ImageSource(source), width: 64, height: 48, output: .linear)
        let pixels = try rgb(of: try frame.render(PixelRect(x: 0, y: 0, width: 64, height: 48)), gpu: gpu)
        #expect(pixels.allSatisfy { $0.isFinite })
        #expect(pixels[0] == 1)
        #expect(abs(pixels[(24 * 64 + 32) * 3] - 0.25) < 1e-5)
    }

    @Test func aRegionsMasksAreTheWholeFramesMasks() throws {
        let plan = plan(proxyEdge: 64)
        let frame = try FrameRender(renderer: renderer, plan: plan, source: shot(plan).source, width: 200, height: 150, mattes: mattes.gpu, output: .linear)
        let whole = try frame.masks(frame.bounds)
        let region = PixelRect(x: 37, y: 61, width: 90, height: 50)
        let part = try frame.masks(region)
        var readback: (Readback?, Readback?)
        try gpu.run("read") { commands in
            readback = (commands.read(whole, region), commands.read(part))
        }
        #expect(try #require(readback.0).floats == (try #require(readback.1).floats))
    }

    /// The footprint places points as `ReferenceRenderer.place` does, through a turn, a shrink, a
    /// distortion and a lens's warp off centre.
    @Test func theFootprintPlacesAsTheReference() throws {
        let turn = 7 * Double.pi / 180
        let (c, s) = (cos(turn) * 0.85, sin(turn) * 0.85)
        let geometry = RenderPlan.Geometry(
            outputAspect: 4.0 / 3, homography: [c, -s * 0.75, 0.5 - 0.5 * c + 0.5 * s * 0.75, s * 4 / 3, c, 0.5 - 0.5 * s * 4 / 3 - 0.5 * c, 0.02, -0.01, 1],
            distortion: [1, -0.06, 0.01, 0.002], lens: RenderPlan.WarpRectilinear(radial: [1, 0.03, -0.01, 0.001], tangential: [0.001, -0.002], centre: [0.52, 0.47]))
        let plan = OscuruGPUTests.plan([.geometry(geometry)])
        for lens in [true, false] {
            var plan = plan
            if !lens, case .geometry(var g) = plan.stages[0] {
                g.lens = nil
                plan.stages[0] = .geometry(g)
            }
            let pass = try RenderPass(
                renderer: renderer, plan: plan, source: ImageSource(chart(width: 260, height: 190)), width: 200, height: 150, mattes: MaskMattes(),
                output: .linear, transients: Transients(gpu: gpu))
            let place = pass.placement()
            var worst = 0.0
            for v in stride(from: -0.1, through: 1.1, by: 0.05) {
                for u in stride(from: -0.1, through: 1.1, by: 0.05) {
                    let (x, y) = place(u, v)
                    let (ex, ey) = ReferenceRenderer.place(pass.geometryStage, u, v, sourceWidth: 260, sourceHeight: 190)
                    worst = Swift.max(worst, abs(x - ex), abs(y - ey))
                }
            }
            #expect(worst < 1e-12, "lens \(lens): off by \(worst)")
        }
    }

    /// A frame small enough to take its coarse tier from itself renders whole only.
    @Test func smallFramesRenderWhole() throws {
        let frame = try FrameRender(renderer: renderer, plan: plan(proxyEdge: 1024), source: ImageSource(chart(width: 64, height: 48)), width: 64, height: 48)
        #expect(!frame.rendersRegions)
        #expect(throws: GPUError.self) { _ = try frame.render(PixelRect(x: 0, y: 0, width: 32, height: 32)) }
    }
}

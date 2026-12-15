import Foundation
import Testing
import OscuruCore
import OscuruGPU
import RawTestFiles
@testable import OscuruRaw

/// Times style previews the way the app draws them: a style's tile (360 px) and the photo on
/// screen (2048 px), first with a development to make and then with it kept. Runs only with
/// BENCH=1 (a real file with BENCH_DNG, else a synthetic iPhone 18 Pro Bayer DNG).
@Suite(.serialized) struct PreviewBench {
    static let styles: [(String, JSONValue)] = [
        ("as-opened", .object([:])),
        ("tone", .object(["Exposure2012": 0.3, "Contrast2012": 20, "Highlights2012": -40, "Shadows2012": 30, "Vibrance": 15])),
        ("punchy", .object(["Contrast2012": 30, "Clarity2012": 25, "Dehaze": 15, "Saturation": 10, "Whites2012": 10, "Blacks2012": -10])),
        ("warm", .object(["Temperature": 6200, "Tint": 8, "Highlights2012": -20, "Shadows2012": 20, "Texture": 10])),
        ("bw", .object(["ConvertToGrayscale": true, "Contrast2012": 25, "Clarity2012": 10])),
        ("detail", .object(["LuminanceSmoothing": 40, "ColorNoiseReduction": 40, "Sharpness": 60, "Exposure2012": -0.2])),
    ]

    static func synthetic(width: Int, height: Int) -> Data {
        let env = ProcessInfo.processInfo.environment
        var writer = DNGWriter(width: width, height: height, colorMatrix: [
            0.881, -0.340, -0.122, -0.410, 1.289, 0.097, -0.093, 0.188, 0.479,
        ], asShotNeutral: [0.405, 1, 0.579])
        writer.make = "Apple"
        writer.model = "iPhone 18 Pro"
        writer.uniqueCameraModel = "iPhone19,2 back camera"
        writer.black = 64
        writer.white = 65535
        writer.cfa = [2, 1, 1, 0]
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func noise() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 40) / Double(1 << 24) - 0.5
        }
        let samples = TestRaw.mosaic(width: width, height: height, neutral: writer.asShotNeutral, cfa: writer.cfa,
                                     black: writer.black, white: writer.white) { x, y in
            let u = Double(x) / Double(width), v = Double(y) / Double(height)
            let base = (Double(env["BENCH_BASE"] ?? "0.02") ?? 0.02) + 0.5 * u * v + 0.08 * sin(Double(x) * 0.05) * cos(Double(y) * 0.03)
            let sky = v < 0.3 ? 0.6 : 0
            let light = max(0.001, base + sky + 0.01 * noise())
            return SIMD3(light * (0.8 + 0.4 * u), light, light * (1.2 - 0.4 * v))
        }
        return writer.data(samples: samples)
    }

    @Test func blackAndWhiteOnScreen() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["BENCH"] == "1" else { return }
        let gpu = try GPU.shared()
        let renderer = try Renderer(gpu: gpu)
        let data = Self.synthetic(width: 4032, height: 3024)
        let probe = try RawSource(data: data)
        let defaults = probe.facts.photoDefaults
        func plan(_ changes: JSONValue) throws -> RenderPlan {
            var state = EditingState(defaults: defaults)
            try state.set(changes)
            return RenderPlan(state: state, defaults: defaults, aspect: Double(probe.width) / Double(probe.height), camera: probe.facts.make, orientation: probe.facts.orientation, rawFacts: probe.facts)
        }
        func ms(_ work: () throws -> Void) rethrows -> Int { let t = Date(); try work(); return Int(-t.timeIntervalSinceNow * 1000) }
        let opened = try plan(.object([:]))
        for (_, changes) in Self.styles { _ = try renderer.picture(try plan(changes), source: KeptDevelopments(try RawSource(data: data)), maxEdge: 2048) }
        for (name, changes) in Self.styles where ["tone", "bw", "warm"].contains(name) {
            let p = try plan(changes)
            for _ in 0..<3 {
                let source = KeptDevelopments(try RawSource(data: data))
                _ = try renderer.picture(opened, source: source, maxEdge: 2048)
                print("BENCHNOTE \(name) switch starts")
                let first = try ms { _ = try renderer.picture(p, source: source, maxEdge: 2048) }
                let again = try ms { _ = try renderer.picture(p, source: source, maxEdge: 2048) }
                print("BENCHSCREEN | \(name) | first \(first) | again \(again) |")
            }
        }
        // The development step alone, as the screen asks for it.
        func raw(_ changes: JSONValue) throws -> RenderPlan.RawDevelopment {
            var r = try plan(changes).raw
            r.shownAtHalfSize = true
            return r
        }
        let base = try raw(.object([:])), bw = try raw(.object(["ConvertToGrayscale": true, "Contrast2012": 25, "Clarity2012": 10]))
        for _ in 0..<3 {
            let source = KeptDevelopments(try RawSource(data: data))
            try source.prepare(gpu: gpu)
            var c = Commands()
            _ = try source.whole(scale: 1, settings: base, gpu: gpu, commands: &c)
            try gpu.run(c)
            var matrix: [Float]?
            let cpu = try ms { matrix = try source.source.recolouring(from: base, to: bw) }
            let alloc = try ms {
                var c = Commands()
                let t = try gpu.texture(width: 4032, height: 3024, format: .rgba16Float, label: "x")
                c.copy(t, PixelRect(x: 0, y: 0, width: 8, height: 8), to: try gpu.texture(width: 8, height: 8, format: .rgba16Float, label: "y"))
                try gpu.run(c)
            }
            let recolour = try ms {
                var c = Commands()
                _ = try source.whole(scale: 1, settings: bw, gpu: gpu, commands: &c)
                try gpu.run(c)
            }
            print("BENCHPARTS | matrix \(matrix != nil) | cpu \(cpu) | alloc+run \(alloc) | whole(bw)+run \(recolour) |")
        }
    }
}

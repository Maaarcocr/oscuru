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

    @Test func previews() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["BENCH"] == "1" else { return }
        let reps = Int(env["BENCH_REPS"] ?? "5") ?? 5
        let gpu = try GPU.shared()
        let renderer = try Renderer(gpu: gpu)
        var t0 = Date()
        let data = try env["BENCH_DNG"].map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
            ?? Self.synthetic(width: Int(env["BENCH_WIDTH"] ?? "4032")!, height: Int(env["BENCH_HEIGHT"] ?? "3024")!)
        print("BENCH file \(data.count / 1_000_000) MB in \(Int(-t0.timeIntervalSinceNow * 1000)) ms")
        func open() throws -> (RawSource, KeptDevelopments) {
            let raw = try RawSource(data: data)
            return (raw, KeptDevelopments(raw))
        }
        let (raw, _) = try open()
        let defaults = raw.facts.photoDefaults
        print("BENCH \(raw.width)x\(raw.height) defaults \(defaults)")
        let dev = try RawDeveloper(data: data)
        print("BENCH lowLight \(dev.isLowLight) noiseScale2 \(dev.noiseScale(2))")
        if env["BENCH_CHECK"] != nil { return }
        func plan(_ changes: JSONValue) throws -> RenderPlan {
            var state = EditingState(defaults: defaults)
            if let zero = env["BENCH_ZERO"] {
                var z: [String: JSONValue] = [:]
                if zero.contains("s") { z["Sharpness"] = 0 }
                if zero.contains("l") { z["LuminanceSmoothing"] = 0 }
                if zero.contains("c") { z["ColorNoiseReduction"] = 0 }
                try state.set(.object(z))
            }
            try state.set(changes)
            return RenderPlan(state: state, defaults: defaults, aspect: Double(raw.width) / Double(raw.height), camera: raw.facts.make, orientation: raw.facts.orientation, rawFacts: raw.facts)
        }
        func ms(_ work: () throws -> Void) rethrows -> Double {
            let t = Date()
            try work()
            return -t.timeIntervalSinceNow * 1000
        }
        func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        // Every kernel compiled once.
        do {
            let (_, source) = try open()
            for (_, changes) in Self.styles {
                for edge in [360.0, 2048] { _ = try renderer.picture(try plan(changes), source: source, maxEdge: edge) }
            }
        }
        var rows: [String] = []
        var totals = [0.0, 0.0, 0.0, 0.0]
        let only = env["BENCH_ONLY_DEV"] != nil
        for (name, changes) in only ? [] : Self.styles {
            let p = try plan(changes)
            var cells: [Double] = []
            for edge in [360.0, 2048] {
                // First: a photo just opened (nothing developed yet). Then: the development kept.
                var first: [Double] = [], kept: [Double] = []
                for _ in 0..<reps {
                    let (_, source) = try open()
                    first.append(try ms { _ = try renderer.picture(p, source: source, maxEdge: edge) })
                    for _ in 0..<2 { kept.append(try ms { _ = try renderer.picture(p, source: source, maxEdge: edge) }) }
                }
                cells += [median(first), median(kept)]
            }
            for i in 0..<4 { totals[i] += cells[i] }
            rows.append(String(format: "BENCHROW | %@ | %.0f | %.0f | %.0f | %.0f |", name, cells[0], cells[1], cells[2], cells[3]))
        }
        // Trying a style on a photo already open: the photo as opened developed and kept at both
        // sizes, then the style's first render (a new development only if it needs one).
        var switches: [String] = []
        for (name, changes) in only ? [] : Self.styles {
            let p = try plan(changes), opened = try plan(.object([:]))
            var cells: [Double] = []
            for edge in [360.0, 1400, 2048] {
                var times: [Double] = []
                for _ in 0..<reps {
                    let (_, source) = try open()
                    _ = try renderer.picture(opened, source: source, maxEdge: edge)
                    times.append(try ms { _ = try renderer.picture(p, source: source, maxEdge: edge) })
                }
                cells.append(median(times))
            }
            switches.append(String(format: "BENCHSWITCH | %@ | %.0f | %.0f | %.0f |", name, cells[0], cells[1], cells[2]))
        }
        // Development alone at both scales: no noise reduction, then the defaults.
        for (label, z) in [("no NR", ["LuminanceSmoothing": JSONValue.number(0), "ColorNoiseReduction": 0]), ("default NR", [:])] {
            var state = EditingState(defaults: defaults)
            try state.set(.object(z))
            let p = RenderPlan(state: state, defaults: defaults, aspect: Double(raw.width) / Double(raw.height), camera: raw.facts.make, orientation: raw.facts.orientation, rawFacts: raw.facts)
            var cells: [Double] = []
            for k in [1, 2, 8] {
                var times: [Double] = []
                for _ in 0..<reps {
                    let (_, source) = try open()
                    try source.prepare(gpu: gpu)
                    // Upload first (as a photo already open has it), then the development alone.
                    var warm = Commands()
                    _ = try source.whole(scale: 1 / Double(k), settings: plan(.object(["Temperature": .number(defaults.temperature + 300)])).raw, gpu: gpu, commands: &warm)
                    try gpu.run(warm)
                    times.append(try ms {
                        var commands = Commands()
                        _ = try source.whole(scale: 1 / Double(k), settings: p.raw, gpu: gpu, commands: &commands)
                        try gpu.run(commands)
                    })
                }
                cells.append(median(times))
            }
            switches.append(String(format: "BENCHDEV | %@ | %.0f | %.0f | %.0f |", label, cells[0], cells[1], cells[2]))
        }
        print("BENCHSWITCH | style | tile (ms) | card (ms) | screen (ms), each after the photo as opened |")
        print("BENCHDEV | development | k = 1 (screen) | k = 2 (card) | k = 8 (tile) |")
        for row in switches { print(row) }
        print("BENCHROW | style | tile, developed (ms) | tile, kept (ms) | screen, developed (ms) | screen, kept (ms) |")
        for row in rows { print(row) }
        print(String(format: "BENCHROW | total | %.0f | %.0f | %.0f | %.0f |", totals[0], totals[1], totals[2], totals[3]))
        t0 = Date()
    }
}

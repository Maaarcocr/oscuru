import Foundation
import OscuruCore
import OscuruGPU
import OscuruRaw
import RawTestFiles
import Testing

/// A fixed set of readouts in two surroundings. The centre patches and the
/// feature edges are identical in both negatives. Only the background changes.
@Suite(.serialized) struct RawResponseTests {
    static let width = 512, height = 384
    static let levels: [Double] = [0, 0.001, 0.003, 0.006, 0.012, 0.024, 0.04, 0.07,
                                   0.12, 0.18, 0.25, 0.36, 0.5, 0.68, 0.86, 1.0]
    static let colors: [SIMD3<Double>] = [
        [1, 1, 1], [1, 0.74, 0.55], [0.48, 0.68, 1], [0.62, 1, 0.38],
        [1, 0.34, 0.16], [1, 0.44, 0.78], [0.27, 0.91, 1], [1, 0.94, 0.96]
    ]

    static func negative(bright: Bool) -> Data {
        // Fixed daylight calibration, no photo or EXIF payload.
        var writer = DNGWriter(width: width, height: height, colorMatrix: [
            0.881, -0.340, -0.122, -0.410, 1.289, 0.097, -0.093, 0.188, 0.479
        ], asShotNeutral: [0.405, 1, 0.579])
        writer.make = "Apple"
        writer.model = "iPhone 18 Pro"
        writer.uniqueCameraModel = "iPhone19,2 back camera"
        writer.black = 64
        writer.white = 65535
        writer.cfa = [2, 1, 1, 0]
        let samples = TestRaw.mosaic(width: width, height: height, neutral: writer.asShotNeutral,
                                     cfa: writer.cfa, black: writer.black, white: writer.white) { x, y in
            if (64..<320).contains(y) {
                return colors[(y - 64) / 32] * levels[x / 32]
            }
            if (320..<352).contains(y) {
                // Dark-to-light edges and fine stripes across all four Bayer phases.
                let period = 1 << (x / 128)
                return SIMD3(repeating: (x / period).isMultiple(of: 2) ? 0.02 : 0.72)
            }
            return SIMD3(repeating: bright ? 0.94 : 0.015)
        }
        return writer.data(samples: samples)
    }

    static let edits: [(String, JSONValue)] = [
        ("base", [:]), ("shadows", ["Shadows2012": 35]), ("highlights", ["Highlights2012": -68]),
        ("both", ["Shadows2012": 35, "Highlights2012": -68]),
        ("exposure", ["Exposure2012": 1.25])
    ]

    /// Same sample positions as the Lightroom TIFF readout. Average over whole
    /// Bayer periods. Keep each stripe sample separate so blur remains visible.
    static func measurements(_ rgba: Data) -> [Double] {
        var samples = [Double]()
        func sample(x: Int, y: Int, columns: Int) {
            for c in 0..<3 {
                var sum = 0
                for v in y..<(y + 4) {
                    for u in x..<(x + columns) { sum += Int(rgba[(v * width + u) * 4 + c]) }
                }
                samples.append(Double(sum) / Double(4 * columns))
            }
        }
        for y in colors.indices {
            for x in levels.indices { sample(x: 32 * x + 14, y: 64 + 32 * y + 14, columns: 4) }
        }
        for i in 0..<4 {
            for x in 48..<64 { sample(x: 128 * i + x, y: 334, columns: 1) }
        }
        return samples
    }

    /// Maximum mean absolute errors in sRGB steps. Each entry covers patches,
    /// stripes and the change from the starting render. Keep these independent.
    /// These are regression limits for the current gaps, not parity targets.
    static let limits: [String: (Double, Double, Double)] = [
        "dark-base": (5.6, 14.7, 0), "bright-base": (5.6, 14.7, 0),
        "dark-shadows": (7.6, 14.7, 2.8), "bright-shadows": (6.7, 15.2, 4.3),
        "dark-highlights": (16.9, 26.3, 20.5), "bright-highlights": (23.4, 30.9, 27.4),
        "dark-both": (15.0, 24.8, 17.9), "bright-both": (22.5, 28.1, 26.2),
        "dark-exposure": (5.5, 16.2, 4.4), "bright-exposure": (5.5, 16.2, 4.4)
    ]

    /// Lightroom Classic, process 15.4, Adobe Color, sharpening and both
    /// noise controls off. Mean green in linear ProPhoto over the 8 × 8
    /// centre of each neutral patch in the 16-bit TIFF. Only the surrounding
    /// light changes between the two DNGs.
    private func checkResponse(_ key: String, limit: Double, readings: [(Double, [Double], [Double])]) throws {
        let gpu = try GPU.shared()
        let renderer = try Renderer(gpu: gpu)
        for bright in [false, true] {
            let raw = try RawSource(data: Self.negative(bright: bright))
            let source = KeptDevelopments(raw)
            let defaults = raw.facts.photoDefaults
            for (amount, dim, lit) in readings {
                var state = EditingState(defaults: defaults)
                try state.set(.object(["Sharpness": 0, "ColorNoiseReduction": 0, "LuminanceSmoothing": 0, key: .number(amount)]))
                let plan = RenderPlan(state: state, defaults: defaults, aspect: 4.0 / 3, camera: raw.facts.make,
                                      orientation: raw.facts.orientation, output: .init(space: .sRGB), rawFacts: raw.facts)
                let texture = try renderer.render(plan, source: source, width: Self.width, height: Self.height, output: .linear)
                var commands = Commands()
                let read = commands.read(texture)
                try gpu.run(commands)
                let patches = read.data.withUnsafeBytes { bytes in
                    let pixels = bytes.bindMemory(to: SIMD4<Float>.self)
                    return [6, 8, 9, 10, 11, 12].map { column in
                        var sum = 0.0
                        for y in 76..<84 {
                            for x in 12..<20 { sum += Double(pixels[y * Self.width + 32 * column + x].y) }
                        }
                        return sum / 64
                    }
                }
                let error = zip(patches, bright ? lit : dim).reduce(0.0) { $0 + abs($1.0 - $1.1) } / Double(patches.count)
                #expect(error < limit, "\(key) \(amount), bright \(bright), mean error \(error)")
            }
        }
    }

    @Test func negativeShadowsInTwoSurroundings() throws {
        try checkResponse("Shadows2012", limit: 0.017, readings: [
            (-100, [0.007298, 0.180435, 0.324330, 0.473817, 0.650805, 0.797412], [0.011618, 0.143346, 0.275150, 0.425617, 0.615346, 0.775959]),
            (-50, [0.019145, 0.208336, 0.356322, 0.503747, 0.672061, 0.810174], [0.024313, 0.185905, 0.329930, 0.479152, 0.654622, 0.799699]),
            (-35, [0.025568, 0.217503, 0.366209, 0.512733, 0.678404, 0.813905], [0.030084, 0.200856, 0.347378, 0.495494, 0.666248, 0.806675])
        ])
    }

    @Test func dehazeInTwoSurroundings() throws {
        try checkResponse("Dehaze", limit: 0.05, readings: [
            (-100, [0.32818, 0.67238, 0.79984, 0.88516, 0.93527, 0.95706], [0.44741, 0.81325, 0.89874, 0.93652, 0.95724, 0.96522]),
            (-50, [0.13275, 0.44052, 0.60092, 0.72503, 0.83705, 0.90654], [0.16238, 0.51877, 0.66756, 0.77172, 0.86262, 0.91493]),
            (50, [0.02765, 0.17243, 0.30078, 0.43058, 0.59647, 0.73955], [0.02063, 0.11827, 0.20899, 0.31911, 0.47100, 0.63437]),
            (100, [0.01119, 0.11031, 0.20392, 0.30877, 0.46934, 0.63045], [0.00391, 0.02133, 0.04233, 0.07062, 0.12366, 0.26464])
        ])
    }

    @Test func daylight() throws {
        // Lightroom Classic 16.0.1, process 15.4, Adobe Color.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RawResponse.json")
        let reference = try JSONDecoder().decode([String: [UInt8]].self, from: Data(contentsOf: url))
        try #require(Set(reference.keys) == Set(Self.limits.keys))
        let count = Self.colors.count * Self.levels.count * 3
        func mae(_ values: ArraySlice<Double>) -> Double {
            values.reduce(0.0) { $0 + abs($1) } / Double(values.count)
        }
        let gpu = try GPU.shared()
        let renderer = try Renderer(gpu: gpu)
        for bright in [false, true] {
            let name = bright ? "bright" : "dark"
            let raw = try RawSource(data: Self.negative(bright: bright))
            let source = KeptDevelopments(raw)
            let defaults = raw.facts.photoDefaults
            var initial: [Double]?
            for (edit, changes) in Self.edits {
                var state = EditingState(defaults: defaults)
                try state.set(["Sharpness": 0, "ColorNoiseReduction": 0, "LuminanceSmoothing": 0])
                try state.set(changes)
                let plan = RenderPlan(state: state, defaults: defaults, aspect: 4.0 / 3, camera: raw.facts.make,
                                      orientation: raw.facts.orientation, output: .init(space: .sRGB), rawFacts: raw.facts)
                let texture = try renderer.render(plan, source: source, width: Self.width, height: Self.height)
                var commands = Commands()
                let result = commands.read(texture)
                try gpu.run(commands)
                let rgba = result.data
                try #require(rgba.count == Self.width * Self.height * 4)
                let key = name + "-" + edit
                let actual = Self.measurements(rgba)
                let expected = try #require(reference[key])
                let limit = try #require(Self.limits[key])
                try #require(actual.count == expected.count)
                let errors = zip(actual, expected).map { $0 - Double($1) }
                if edit == "base" { initial = errors }
                let baseline = try #require(initial)
                let response = zip(errors.prefix(count), baseline).map(-)
                #expect(mae(errors[..<count]) <= limit.0, "\(key) patches")
                #expect(mae(errors[count...]) <= limit.1, "\(key) stripes")
                #expect(mae(response[...]) <= limit.2, "\(key) response")
            }
        }
    }
}

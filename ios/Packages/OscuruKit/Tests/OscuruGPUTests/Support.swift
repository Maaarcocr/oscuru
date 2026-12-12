import Foundation
import Testing

@testable import OscuruCore
@testable import OscuruGPU

// MARK: Colour difference

/// CIE Lab (L*, a*, b*).
struct Lab {
    var l: Double
    var a: Double
    var b: Double

    /// From XYZ relative to a white point.
    init(x: Double, y: Double, z: Double, white: (Double, Double, Double)) {
        func f(_ t: Double) -> Double {
            let delta = 6.0 / 29
            return t > delta * delta * delta ? cbrt(t) : t / (3 * delta * delta) + 4.0 / 29
        }
        let (fx, fy, fz) = (f(x / white.0), f(y / white.1), f(z / white.2))
        l = 116 * fy - 16
        a = 500 * (fx - fy)
        b = 200 * (fy - fz)
    }

    /// From linear ProPhoto RGB (D50): the working space, scene or display light.
    init(proPhoto p: [Double]) {
        self.init(
            x: 0.7976749 * p[0] + 0.1351917 * p[1] + 0.0313534 * p[2], y: 0.2880402 * p[0] + 0.7118741 * p[1] + 0.0000857 * p[2], z: 0.8252100 * p[2],
            white: (0.96422, 1, 0.82521))
    }

    /// From an output picture's encoded values (sRGB's transfer function, D65).
    init(encoded e: [Double], space: RenderPlan.Output.Space) {
        let c = e.map { ColorPipeline.decode($0) }
        let m: [Double] =
            space == .displayP3
            ? [0.4865709, 0.2656677, 0.1982173, 0.2289746, 0.6917385, 0.0792869, 0, 0.0451134, 1.0439444]
            : [0.4124564, 0.3575761, 0.1804375, 0.2126729, 0.7151522, 0.0721750, 0.0193339, 0.1191920, 0.9503041]
        self.init(
            x: m[0] * c[0] + m[1] * c[1] + m[2] * c[2], y: m[3] * c[0] + m[4] * c[1] + m[5] * c[2], z: m[6] * c[0] + m[7] * c[1] + m[8] * c[2],
            white: (0.95047, 1, 1.08883))
    }
}

/// CIEDE2000 (Sharma, Wu and Dalal's formulation).
func deltaE2000(_ one: Lab, _ two: Lab) -> Double {
    let radians = Double.pi / 180
    let c1 = hypot(one.a, one.b)
    let c2 = hypot(two.a, two.b)
    let cMean7 = pow((c1 + c2) / 2, 7)
    let g = 0.5 * (1 - (cMean7 / (cMean7 + pow(25, 7))).squareRoot())
    let a1 = (1 + g) * one.a
    let a2 = (1 + g) * two.a
    let cp1 = hypot(a1, one.b)
    let cp2 = hypot(a2, two.b)
    func hue(_ b: Double, _ a: Double) -> Double {
        if a == 0 && b == 0 { return 0 }
        let h = atan2(b, a) / radians
        return h >= 0 ? h : h + 360
    }
    let h1 = hue(one.b, a1)
    let h2 = hue(two.b, a2)
    let dL = two.l - one.l
    let dC = cp2 - cp1
    var dh = 0.0
    if cp1 * cp2 != 0 {
        dh = h2 - h1
        if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
    }
    let dH = 2 * (cp1 * cp2).squareRoot() * sin(dh / 2 * radians)
    let lMean = (one.l + two.l) / 2
    let cMean = (cp1 + cp2) / 2
    var hMean = h1 + h2
    if cp1 * cp2 != 0 {
        if abs(h1 - h2) <= 180 {
            hMean = (h1 + h2) / 2
        } else {
            hMean = h1 + h2 < 360 ? (h1 + h2 + 360) / 2 : (h1 + h2 - 360) / 2
        }
    }
    let t = 1 - 0.17 * cos((hMean - 30) * radians) + 0.24 * cos(2 * hMean * radians) + 0.32 * cos((3 * hMean + 6) * radians)
        - 0.20 * cos((4 * hMean - 63) * radians)
    let dTheta = 30 * exp(-pow((hMean - 275) / 25, 2))
    let cMeanP7 = pow(cMean, 7)
    let rC = 2 * (cMeanP7 / (cMeanP7 + pow(25, 7))).squareRoot()
    let sL = 1 + 0.015 * pow(lMean - 50, 2) / (20 + pow(lMean - 50, 2)).squareRoot()
    let sC = 1 + 0.045 * cMean
    let sH = 1 + 0.015 * cMean * t
    let rT = -sin(2 * dTheta * radians) * rC
    return (pow(dL / sL, 2) + pow(dC / sC, 2) + pow(dH / sH, 2) + rT * (dC / sC) * (dH / sH)).squareRoot()
}

/// How far one picture is from another, pixel by pixel.
struct Difference: CustomStringConvertible {
    var mean = 0.0
    var p99 = 0.0
    var max = 0.0
    var worst = (x: 0, y: 0)
    var expected: [Double] = []
    var actual: [Double] = []

    /// ΔE2000 between two RGB pictures of `width` columns, each pixel made Lab by `lab`.
    init(_ expected: [Float], _ actual: [Float], width: Int, lab: ([Double]) -> Lab) {
        precondition(expected.count == actual.count, "pictures of different sizes")
        var values: [Double] = []
        values.reserveCapacity(expected.count / 3)
        for index in stride(from: 0, to: expected.count, by: 3) {
            let e = (0..<3).map { Double(expected[index + $0]) }
            let a = (0..<3).map { Double(actual[index + $0]) }
            let measured = deltaE2000(lab(e), lab(a))
            let d = measured.isNaN ? .infinity : measured
            if d > max || values.isEmpty {
                max = d
                worst = ((index / 3) % width, (index / 3) / width)
                self.expected = e
                self.actual = a
            }
            values.append(d)
        }
        mean = values.reduce(0, +) / Double(values.count)
        let sorted = values.sorted()
        p99 = sorted[Swift.min(sorted.count - 1, Int((Double(sorted.count) * 0.99).rounded(.up)) - 1)]
    }

    var description: String {
        String(format: "ΔE2000 mean %.4f, p99 %.4f, max %.4f", mean, p99, max)
            + " at (\(worst.x), \(worst.y)): expected \(expected.map { String(format: "%.5f", $0) }), got \(actual.map { String(format: "%.5f", $0) })"
    }

    /// Per-pixel stages: mean ≤ 0.1, max ≤ 0.5 (docs/pipeline.md).
    var meetsPerPixel: Bool { mean <= 0.1 && max <= 0.5 }
    /// Spatial stages and end to end: mean ≤ 0.2, 99th percentile ≤ 0.6, max ≤ 1.0.
    var meetsSpatial: Bool { mean <= 0.2 && p99 <= 0.6 && max <= 1.0 }
}

// MARK: Charts

/// A synthetic chart in scene-linear ProPhoto: a hue sweep across and twelve stops of exposure
/// down, saturation waving, a bright block (highlights past white), a dark disc, a hard diagonal
/// edge and fine deterministic texture, so every stage, per pixel or spatial, has work to do.
func chart(width: Int, height: Int, seed: UInt32 = 1) -> ReferenceImage {
    let image = ReferenceImage(width: width, height: height) { x, y in
        let u = (Double(x) + 0.5) / Double(width)
        let v = (Double(y) + 0.5) / Double(height)
        let level = 0.18 * pow(2, -9 + 12 * v)
        let hue = u * 2 * Double.pi
        let saturation = 0.45 + 0.4 * sin(5 * v * Double.pi + 2 * u)
        var rgb = [
            level * (1 + saturation * cos(hue)), level * (1 + saturation * cos(hue - 2.0944)), level * (1 + saturation * cos(hue + 2.0944)),
        ]
        if u > 0.62, u < 0.8, v > 0.18, v < 0.42 { rgb = [3.2, 2.4, 1.6] }
        if hypot(u - 0.3, v - 0.68) < 0.12 { rgb = [0.004, 0.012, 0.035] }
        if u + v > 1.55 { rgb = rgb.map { $0 * 0.25 } }
        let noise = Double(ReferenceRenderer.hash(seed, UInt32(x), UInt32(y)) % 1000) / 1000 - 0.5
        return rgb.map { Swift.max(0, $0 * (1 + 0.08 * noise)) }
    }
    return quantized(image)
}

/// The picture as the developed image's half floats hold it, so both renderers start from the
/// same values.
func quantized(_ image: ReferenceImage) -> ReferenceImage {
    ReferenceImage(width: image.width, height: image.height, pixels: image.pixels.map { Half.float(Half.bits($0)) })
}

/// A plan with the given stages, masks and output space.
func plan(_ stages: [RenderPlan.Stage], masks: [Mask] = [], space: RenderPlan.Output.Space = .displayP3, proxyEdge: Int = 1024) -> RenderPlan {
    var plan = RenderPlan(
        raw: RenderPlan.RawDevelopment(whiteBalance: .asShot), masks: masks.map(RenderPlan.MaskPlan.init), stages: stages, output: RenderPlan.Output(space: space))
    plan.proxyEdge = proxyEdge
    return plan
}

/// Deterministic values in −1…1, for tables and maps.
func wobble(_ index: Int, _ seed: UInt32 = 7) -> Double {
    Double(ReferenceRenderer.hash(seed, UInt32(index), 99) % 20001) / 10000 - 1
}

// MARK: Running both

/// What the platform gives the masks, for both renderers.
struct Mattes {
    var areas: [String: ReferenceMatte] = [:]
    var depth: ReferenceMatte?

    var reference: ReferenceRenderer.MaskInputs {
        let areas = self.areas
        return ReferenceRenderer.MaskInputs(matte: { areas[$0.type] }, depth: depth)
    }

    var gpu: MaskMattes {
        var mattes: [String: Matte] = [:]
        for (type, matte) in areas { mattes[type] = Matte(width: matte.width, height: matte.height, values: matte.values) }
        let depth = self.depth.map { Matte(width: $0.width, height: $0.height, values: $0.values) }
        return MaskMattes(matte: { mattes[$0.type] }, depth: depth)
    }
}

/// A shot whose merges of its frames develop into different pictures: the photo's own way, and
/// each of a plan's frame areas'.
final class WaysSource: SceneSource, @unchecked Sendable {
    let base: ImageSource
    let ways: [(way: FrameMerge.Way, source: ImageSource)]

    init(_ developed: ReferenceImage, ways: [(FrameMerge.Way, ReferenceImage)]) {
        base = ImageSource(developed)
        self.ways = ways.map { ($0.0, ImageSource($0.1)) }
    }

    /// The photo, and one picture for each of `plan`'s frame areas.
    convenience init(_ developed: ReferenceImage, plan: RenderPlan, areas: [ReferenceImage]) {
        self.init(developed, ways: Array(zip(plan.areas.map(\.way), areas)))
    }

    var width: Int { base.width }
    var height: Int { base.height }
    var lens: RenderPlan.WarpRectilinear? { nil }

    func prepare(gpu: GPU) throws {
        try base.prepare(gpu: gpu)
        for way in ways { try way.source.prepare(gpu: gpu) }
    }

    func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands
    ) throws {
        #expect(settings.frames?.areas.isEmpty ?? true, "a source develops one way at a time")
        let source = settings.frames.flatMap { frames in ways.first { $0.way == frames.way }?.source } ?? base
        try source.develop(region, scale: scale, settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
    }
}

/// Renders on the graphics processor and reads the picture back as RGB.
func renderOnGPU(
    _ renderer: Renderer, _ plan: RenderPlan, _ developed: ReferenceImage, areas: [ReferenceImage] = [], width: Int, height: Int, mattes: Mattes = Mattes(),
    encoded: Bool
) throws -> [Float] {
    let source: SceneSource = areas.isEmpty ? ImageSource(developed) : WaysSource(developed, plan: plan, areas: areas)
    let texture = try renderer.render(plan, source: source, width: width, height: height, mattes: mattes.gpu, output: encoded ? .encoded(.rgba32Float) : .linear)
    return try rgb(of: texture, gpu: renderer.gpu)
}

/// A texture's pixels as RGB floats.
func rgb(of texture: Texture, gpu: GPU, layer: Int = 0) throws -> [Float] {
    var readback: Readback?
    try gpu.run("read") { readback = $0.read(texture, layer: layer) }
    let rgba = try #require(readback).floats
    var out: [Float] = []
    out.reserveCapacity(rgba.count / 4 * 3)
    for index in stride(from: 0, to: rgba.count, by: 4) { out += [rgba[index], rgba[index + 1], rgba[index + 2]] }
    return out
}

/// The plan on both renderers over a `width` × `height` frame, compared: linear ProPhoto
/// (`ReferenceRenderer.renderLinear`), or encoded in the plan's output space (`render`).
func compare(
    _ renderer: Renderer, _ plan: RenderPlan, developed: ReferenceImage, areas: [ReferenceImage] = [], width: Int, height: Int, mattes: Mattes = Mattes(),
    encoded: Bool = false
) throws -> Difference {
    let expected =
        encoded
        ? ReferenceRenderer.render(plan, developed: developed, areas: areas, width: width, height: height, inputs: mattes.reference)
        : ReferenceRenderer.renderLinear(plan, developed: developed, areas: areas, width: width, height: height, inputs: mattes.reference)
    let actual = try renderOnGPU(renderer, plan, developed, areas: areas, width: width, height: height, mattes: mattes, encoded: encoded)
    let space = plan.output.space
    let difference = Difference(expected.pixels, actual, width: width, lab: encoded ? { Lab(encoded: $0, space: space) } : { Lab(proPhoto: $0) })
    if ProcessInfo.processInfo.environment["RENDERER_REPORT"] != nil {
        // How far the plan moved the picture at all, so a match is not two pictures left alone.
        let untouched = ReferenceRenderer.render(
            RenderPlan(raw: plan.raw, stages: plan.stages.filter { if case .geometry = $0 { return true } else { return false } }, output: plan.output),
            developed: developed, width: width, height: height)
        let reference = encoded ? expected : ReferenceRenderer.output(expected, space: space)
        let moved = Difference(untouched.pixels, reference.pixels, width: width) { Lab(encoded: $0, space: space) }
        print("REPORT \(plan.stages.map { "\($0)".prefix(24) }) \(width)×\(height) proxy \(plan.proxyEdge): \(difference) | the plan moves it by mean \(String(format: "%.2f", moved.mean)), max \(String(format: "%.2f", moved.max))")
    }
    return difference
}

/// Count only resources made or written by this test, even when other tests share its device.
final class ResourceCounts: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var textures = 0
    private(set) var buffers = 0
    private(set) var uploaded = 0

    func record(_ event: GPU.ResourceEvent) {
        lock.withLock {
            switch event {
            case .texture: textures += 1
            case .buffer: buffers += 1
            case .upload(let bytes): uploaded += bytes
            }
        }
    }
}

func countingResources<T>(_ work: () throws -> T) rethrows -> (T, ResourceCounts) {
    let counts = ResourceCounts()
    let result = try GPU.$observeResources.withValue(counts.record) { try work() }
    return (result, counts)
}

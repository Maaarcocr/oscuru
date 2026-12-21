import Foundation
import RawTestFiles
import Testing

@testable import OscuruCore
@testable import OscuruGPU
@testable import OscuruRaw

/// The graphics processor's development against the CPU reference's (RawDeveloper), on small DNG
/// files: the same steps, so the same pixels, within what the output's half floats round away (0.1 %),
/// and with noise reduction, what its half-float local levels do (0.2 % in dark channels of saturated
/// colours).
@Suite(.serialized) struct RawSourceTests {
    let gpu: GPU

    init() throws {
        gpu = try GPU.shared()
    }

    // MARK: Scenes

    /// A deterministic number in 0…1 for a place.
    static func hash(_ x: Int, _ y: Int, _ salt: Int = 0) -> Double {
        var h = UInt64(truncatingIfNeeded: x &* 73_856_093 ^ y &* 19_349_663 ^ salt &* 83_492_791)
        h ^= h >> 33
        h = h &* 0xff51_afd7_ed55_8ccd
        h ^= h >> 33
        h = h &* 0xc4ce_b9fe_1a85_ec53
        h ^= h >> 33
        return Double(h % 1_000_000) / 1_000_000
    }

    /// Gradients, edges, a saturated patch and a bright patch that clips, with noise (`noise` its
    /// deviation at level 1).
    static func scene(width: Int, height: Int, noise: Double = 0) -> (Int, Int) -> SIMD3<Double> {
        { x, y in
            let u = Double(x) / Double(width), v = Double(y) / Double(height)
            var c = SIMD3(0.15 + 0.5 * u, 0.2 + 0.4 * v, 0.1 + 0.3 * (1 - u))
            if (x / 12 + y / 12) % 2 == 0 { c *= 0.6 }
            let dx = u - 0.7, dy = v - 0.3
            let r2 = dx * dx + dy * dy
            if r2 < 0.02 { c += SIMD3(1.6, 1.2, 0.8) * (1 - r2 / 0.02) }
            if x > width / 5, x < width / 3, y > height / 2 { c = SIMD3(0.7, 0.12, 0.05) }
            if noise > 0 {
                let n = SIMD3(hash(x, y, 1) - 0.5, hash(x, y, 2) - 0.5, hash(x, y, 3) - 0.5) * (noise * 3.46)
                c += n * SIMD3(c.x.squareRoot(), c.y.squareRoot(), c.z.squareRoot())
            }
            return c
        }
    }

    static func bayer(width: Int, height: Int, noise: Double = 0) -> TestRaw {
        TestRaw(width: width, height: height, samples: TestRaw.mosaic(width: width, height: height, black: 64, light: scene(width: width, height: height, noise: noise)), black: 64)
    }

    // MARK: Developing

    /// `region` of the development at 1 / k by the graphics processor: RGB, three floats a pixel.
    func developOnGPU(_ source: RawSource, _ region: PixelRect, k: Int, _ settings: RenderPlan.RawDevelopment) throws -> [Float] {
        try source.prepare(gpu: gpu)
        let texture = try gpu.texture(width: region.width, height: region.height, format: .rgba16Float)
        var readback: Readback?
        try gpu.run { commands in
            try source.develop(region, scale: 1 / Double(k), settings: settings, gpu: gpu, into: texture, at: (0, 0), commands: &commands)
            readback = commands.read(texture)
        }
        let rgba = readback!.floats
        return (0..<(region.width * region.height * 3)).map { rgba[($0 / 3) * 4 + $0 % 3] }
    }

    /// The same by the CPU reference.
    func developOnCPU(_ data: Data, _ region: PixelRect, k: Int, _ settings: RenderPlan.RawDevelopment) throws -> [Float] {
        let image = try RawDeveloper(data: data).develop(settings, k: k)
        var out = [Float](repeating: 0, count: region.width * region.height * 3)
        for y in 0..<region.height {
            for x in 0..<region.width {
                for c in 0..<3 { out[(y * region.width + x) * 3 + c] = image.pixels[((y + region.y) * image.width + x + region.x) * 3 + c] }
            }
        }
        return out
    }

    /// The largest difference, relative to the value (or to `floor` for darker ones), and where.
    func worst(_ a: [Float], _ b: [Float], floor: Float = 0.01, width: Int) -> (difference: Float, x: Int, y: Int) {
        var most: (Float, Int, Int) = (0, 0, 0)
        for i in a.indices {
            let d = abs(a[i] - b[i]) / max(abs(b[i]), floor)
            if d > most.0 { most = (d, (i / 3) % width, (i / 3) / width) }
        }
        return most
    }

    func compare(
        _ raw: TestRaw, region: PixelRect? = nil, k: Int = 1, settings: RenderPlan.RawDevelopment = RenderPlan.RawDevelopment(whiteBalance: .asShot),
        mostWorkPixels: Int? = nil, tolerance: Float, _ comment: Comment
    ) throws {
        let data = raw.data()
        let source = try RawSource(data: data)
        if let mostWorkPixels { source.mostWorkPixels = mostWorkPixels }
        let size = try source.developedSize(at: 1 / Double(k)).size
        let region = region ?? size
        let gpuPixels = try developOnGPU(source, region, k: k, settings)
        let cpuPixels = try developOnCPU(data, region, k: k, settings)
        let w = worst(gpuPixels, cpuPixels, width: region.width)
        if ProcessInfo.processInfo.environment["OSCURU_RAW_REPORT"] != nil { print("\(comment): worst \(w.difference) at (\(w.x), \(w.y))") }
        #expect(w.difference < tolerance, "\(comment): \(w.difference) at (\(w.x), \(w.y))")
    }

    // MARK: Tests

    @Test func demosaicMatchesAnExplicitContinuationOfTheSensor() throws {
        // The same samples at a true edge and in the middle of a larger
        // sensor. Repeating intermediate colours would change the result.
        let w = 35, h = 19, margin = 12
        func continued(_ i: Int, _ count: Int) -> Int {
            if i < 0 { return i & 1 }
            if i >= count { return count - 2 + (i - count) % 2 }
            return i
        }
        func picture(_ pad: Int) -> Data {
            let width = w + pad * 2, height = h + pad * 2
            let samples = TestRaw.mosaic(width: width, height: height) { x, y in
                let i = continued(x - pad, w), j = continued(y - pad, h)
                return SIMD3(0.1 + 0.6 * Self.hash(i, j), 0.4, 0.1 + 0.6 * Self.hash(i, j, 2))
            }
            return TestRaw(width: width, height: height, samples: samples).data()
        }
        let original = picture(0), extended = picture(margin)
        let full = PixelRect(x: 0, y: 0, width: w, height: h)
        let centre = PixelRect(x: margin, y: margin, width: w, height: h)
        let settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let cpu = try developOnCPU(original, full, k: 1, settings)
        let reference = try developOnCPU(extended, centre, k: 1, settings)
        #expect(cpu == reference)
        let actual = try developOnGPU(RawSource(data: original), full, k: 1, settings)
        let expected = try developOnGPU(RawSource(data: extended), centre, k: 1, settings)
        #expect(actual == expected)
    }

    @Test func clippedStageLightStaysColouredAcrossBlackLevel() throws {
        let width = 64, height = 48, black = 64
        let region = PixelRect(x: 0, y: 0, width: width, height: height)
        let patterns: [[UInt8]] = [[0, 1, 1, 2], [1, 0, 2, 1], [1, 2, 0, 1], [2, 1, 1, 0]]
        for cfa in patterns {
            for primary in [0, 2] {
                let samples = TestRaw.mosaic(width: width, height: height, cfa: cfa, black: black) { x, _ in
                    // Across the centre the opposite channel rises from black to one sensor count.
                    let dark = x < width / 2 ? 0.0 : 0.0005
                    return primary == 0 ? SIMD3(3, 0.194, dark) : SIMD3(dark, 0.194, 3)
                }
                let raw = TestRaw(width: width, height: height, samples: samples, cfa: cfa, black: black)
                let pixels = try developOnGPU(RawSource(data: raw.data()), region, k: 1, .init(whiteBalance: .asShot))
                #expect(pixels.allSatisfy { abs($0) < 3 })
                let peak = stride(from: primary, to: pixels.count, by: 3).map { pixels[$0] }
                #expect(peak.min()! > 0.8)
                #expect(peak.max()! - peak.min()! < 0.01)
            }
        }
    }

    @Test func highlightBoundsRespectPackedRowsAndAllPlanes() {
        for planes in [1, 3] {
            for width in [7, 31, 32, 33, 75] {
                let height = 5
                let whole = RawRect(x: 0, y: 0, width: width, height: height)
                for bit in 0..<(width * height * planes) {
                    var bits = [UInt32](repeating: 0, count: (width * height * planes + 31) / 32)
                    bits[bit / 32] = 1 << (bit % 32)
                    let rows = ClippedRows(bits: bits, width: width, height: height, planes: planes)
                    let x = bit / planes % width, y = bit / planes / width
                    #expect(rows.covering(whole) == RawRect(x: x, y: y, width: 1, height: 1))
                    let other = RawRect(x: (x + 1) % width, y: y, width: 1, height: 1)
                    #expect(rows.covering(other) == nil)
                }
            }
        }
    }

    @Test func previewNoiseBuffersGrowForExportOnTheSameSource() throws {
        let w = 258, h = 194
        let pixels = TestRaw.planes(width: w, height: h, light: Self.scene(width: w, height: h, noise: 0.03))
        let file = TestRaw(width: w, height: h, samples: pixels, planes: 3, white: 65535)
        let data = file.data()
        let source = try RawSource(data: data)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.luminanceSmoothing = 25
        settings.colorNoiseReduction = 25
        let preview = try source.developedSize(at: 0.25).size
        let before = try developOnGPU(source, preview, k: 4, settings)
        // The textures are shared by every photo on the graphics processor (other suites' too), so
        // their growth is checked on a set of this test's own.
        var need = RawTextures.Need(width: w / 4, height: h / 4, bayer: false, reduces: true, clipped: true)
        need.cells = (w / 8, h / 8)
        need.votes = (w / 16, h / 16)
        need.noise = (w / 8, h / 8)
        let buffers = try RawTextures(gpu: gpu, need, reusing: nil)
        // At a working scale each block's change goes to the finish, not a picture of every pixel.
        #expect(buffers.chromaLevel?.width == buffers.need.noise.width)
        #expect(buffers.chromaA?.width == buffers.need.noise.width)

        // Moving to a tile with a wider highlight must grow only the field.
        var wider = buffers.need
        wider.cells.width += 1
        wider.votes.width += 1
        let grown = try RawTextures(gpu: gpu, wider, reusing: buffers)
        #expect(grown.fine !== buffers.fine)
        #expect(grown.picture === buffers.picture)
        #expect(grown.chromaA === buffers.chromaA)

        let full = try source.developedSize(at: 1).size
        let export = try developOnGPU(source, full, k: 1, settings)
        #expect(try export == developOnGPU(RawSource(data: data), full, k: 1, settings))
        #expect(try before == developOnGPU(source, preview, k: 4, settings))
    }

    @Test func aBayerFileDevelopsAsTheReferenceDoes() throws {
        try compare(Self.bayer(width: 96, height: 64), tolerance: 2e-3, "whole, scale 1")
        // The last workgroup has only two valid rows and columns. Its outer taps
        // must keep each site's Bayer phase when extending the border.
        try compare(Self.bayer(width: 34, height: 18), tolerance: 2e-3, "narrow partial demosaic tiles")
        try compare(Self.bayer(width: 35, height: 19), tolerance: 2e-3, "odd partial demosaic tiles")
    }

    @Test func aSourceThatLetGoDevelopsTheSameAgain() throws {
        let source = try RawSource(data: Self.bayer(width: 64, height: 48).data())
        let size = try source.developedSize(at: 1).size
        let settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let before = try developOnGPU(source, size, k: 1, settings)
        source.letGo()
        #expect(try developOnGPU(source, size, k: 1, settings) == before)
    }

    @Test func aRegionAtAScaleIsTheReferencesBlocksAveraged() throws {
        let raw = Self.bayer(width: 120, height: 84)
        try compare(raw, k: 2, tolerance: 2e-3, "whole, scale 1/2")
        try compare(raw, region: PixelRect(x: 7, y: 5, width: 21, height: 17), k: 3, tolerance: 2e-3, "a part, scale 1/3")
    }

    @Test func turnedAndCroppedFilesDevelopAsTheReferenceDoes() throws {
        for orientation in [3, 6, 8, 5] {
            var raw = Self.bayer(width: 100, height: 70)
            raw.orientation = orientation
            raw.defaultCrop = (6, 4, 81, 59)
            try compare(raw, tolerance: 2e-3, "orientation \(orientation), cropped")
            try compare(raw, region: PixelRect(x: 3, y: 4, width: 17, height: 23), k: 2, tolerance: 2e-3, "orientation \(orientation), a part at 1/2")
        }
    }

    @Test func workAreasJoinWithoutSeams() throws {
        // Cores of 256 pixels at least: a picture several times that, cut small.
        let raw = Self.bayer(width: 600, height: 420)
        try compare(raw, mostWorkPixels: 1, tolerance: 2e-3, "in work areas")
    }

    @Test func aThreePlaneFileDevelopsAsTheReferenceDoes() throws {
        let w = 90, h = 60
        let raw = TestRaw(width: w, height: h, samples: TestRaw.planes(width: w, height: h, light: Self.scene(width: w, height: h)), planes: 3, white: 65535)
        try compare(raw, tolerance: 2e-3, "three planes")
    }

    @Test func noiseReductionDevelopsAsTheReferenceDoes() throws {
        let raw = Self.bayer(width: 128, height: 96, noise: 0.03)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.luminanceSmoothing = 50
        try compare(raw, settings: settings, tolerance: 4e-3, "luminance")
        settings.luminanceSmoothing = 0
        settings.colorNoiseReduction = 50
        try compare(raw, settings: settings, tolerance: 4e-3, "colour")
        settings.luminanceSmoothing = 70
        settings.luminanceNoiseReductionDetail = 20
        settings.luminanceNoiseReductionContrast = 40
        settings.colorNoiseReduction = 80
        settings.colorNoiseReductionDetail = 70
        settings.colorNoiseReductionSmoothness = 10
        try compare(raw, settings: settings, tolerance: 4e-3, "both")
        let w = 80, h = 64
        let planes = TestRaw(width: w, height: h, samples: TestRaw.planes(width: w, height: h, light: Self.scene(width: w, height: h, noise: 0.03)), planes: 3, white: 65535)
        try compare(planes, settings: settings, tolerance: 4e-3, "three planes, both")
    }

    /// At 1/k with k even the reduction works on 2 × 2 or 4 × 4 blocks nested in k's
    /// (docs/pipeline.md, stage 1), as the reference's development at 1/k does: whole and in parts,
    /// turned and cropped at odd places (so the blocks start at odd places of the active area),
    /// three planes too.
    @Test func noiseReductionAtAWorkingScaleDevelopsAsTheReferenceDoes() throws {
        var raw = Self.bayer(width: 160, height: 120, noise: 0.03)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.luminanceSmoothing = 60
        settings.colorNoiseReduction = 50
        for k in [2, 4, 8] { try compare(raw, k: k, settings: settings, tolerance: 4e-3, "whole at 1/\(k)") }
        try compare(raw, region: PixelRect(x: 5, y: 3, width: 11, height: 9), k: 4, settings: settings, tolerance: 4e-3, "a part at 1/4")
        for orientation in [6, 3] {
            raw.orientation = orientation
            raw.defaultCrop = (3, 5, 151, 109)
            for k in [2, 4] { try compare(raw, k: k, settings: settings, tolerance: 4e-3, "orientation \(orientation), cropped, at 1/\(k)") }
        }
        settings.luminanceSmoothing = 0
        try compare(raw, k: 2, settings: settings, tolerance: 4e-3, "colour alone at 1/2")
        settings.luminanceSmoothing = 70
        settings.colorNoiseReduction = 0
        try compare(raw, k: 4, settings: settings, tolerance: 4e-3, "luminance alone at 1/4")
        let w = 80, h = 64
        let planes = TestRaw(width: w, height: h, samples: TestRaw.planes(width: w, height: h, light: Self.scene(width: w, height: h, noise: 0.03)), planes: 3, white: 65535)
        settings.colorNoiseReduction = 60
        try compare(planes, k: 2, settings: settings, tolerance: 4e-3, "three planes at 1/2")

        // A 17 × 17 working grid leaves one centre in each edge tile and a single
        // partial block at the bottom right. The remaining taps extend the edge.
        let side = 65
        let samples = TestRaw.planes(width: side, height: side, light: Self.scene(width: side, height: side, noise: 0.03))
        let odd = TestRaw(width: side, height: side, samples: samples, planes: 3, white: 65535)
        try compare(odd, k: 4, settings: settings, tolerance: 4e-3, "partial blocks and clamped tile edges")
    }

    /// A preview at another white balance makes the coarse levels at the as-shot balance and
    /// carries their correction there (RawDeveloper.smallSettings), as the reference does: whole
    /// and in work areas, at a working scale and on every pixel (k odd).
    @Test func previewsCarryTheCoarseCorrectionFromTheAsShotBalance() throws {
        let raw = Self.bayer(width: 160, height: 120, noise: 0.03)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: 3600, tint: -15))
        settings.luminanceSmoothing = 60
        settings.colorNoiseReduction = 50
        let developer = try RawDeveloper(data: raw.data())
        #expect(developer.smallSettings(settings, k: 2) != nil)
        #expect(developer.smallSettings(settings, k: 1) == nil)
        for k in [2, 3, 8] { try compare(raw, k: k, settings: settings, tolerance: 4e-3, "carried at 1/\(k)") }
        try compare(raw, k: 4, settings: settings, mostWorkPixels: 1, tolerance: 4e-3, "carried, in work areas at 1/4")
        // Carried, the preview differs from one made at its own balance (it is not the same thing).
        let own = try RawDeveloper(data: raw.data())
        var asShot = settings
        asShot.whiteBalance = .asShot
        #expect(try own.develop(settings, k: 2).pixels != own.develop(asShot, k: 2).pixels)
    }

    /// A tile (1/8) at another white balance carries the as-shot development's whole noise
    /// reduction (RawDeveloper.carriesReduction), as the reference does: whole, a part, in work
    /// areas, and after the as-shot tile kept it (as a new source does).
    @Test func tilesCarryTheAsShotNoiseReduction() throws {
        var raw = Self.bayer(width: 320, height: 240, noise: 0.03)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: 3600, tint: -15))
        settings.luminanceSmoothing = 60
        settings.colorNoiseReduction = 50
        #expect(try RawDeveloper(data: raw.data()).carriesReduction(8))
        try compare(raw, k: 8, settings: settings, tolerance: 4e-3, "carried at 1/8")
        try compare(raw, region: PixelRect(x: 3, y: 2, width: 17, height: 11), k: 8, settings: settings, tolerance: 4e-3, "a part, carried at 1/8")
        try compare(raw, k: 8, settings: settings, mostWorkPixels: 1, tolerance: 4e-3, "carried, in work areas at 1/8")
        raw.orientation = 6
        raw.defaultCrop = (3, 5, 311, 229)
        try compare(raw, k: 8, settings: settings, mostWorkPixels: 1, tolerance: 4e-3, "turned, cropped, carried in work areas at 1/8")
        let data = raw.data()
        let source = try RawSource(data: data)
        source.mostWorkPixels = 1
        let size = try source.developedSize(at: 1 / 8).size
        var asShot = settings
        asShot.whiteBalance = .asShot
        _ = try developOnGPU(source, size, k: 8, asShot)
        let fresh = try RawSource(data: data)
        fresh.mostWorkPixels = 1
        #expect(try developOnGPU(source, size, k: 8, settings) == developOnGPU(fresh, size, k: 8, settings), "after the as-shot tile kept it")
    }

    /// A development at scale 1 shown at about half size (RenderPlan.RawDevelopment.shownAtHalfSize)
    /// reduces noise on 2 × 2 blocks, each pixel keeping its own detail, with the as-shot coarse
    /// correction carried to its balance, as the reference does: whole, a part, in work areas,
    /// turned and cropped, three planes too.
    @Test func halfSizeViewsReduceNoiseOnBlocksAsTheReferenceDoes() throws {
        var raw = Self.bayer(width: 160, height: 120, noise: 0.03)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: 3600, tint: -15))
        settings.luminanceSmoothing = 60
        settings.colorNoiseReduction = 50
        settings.shownAtHalfSize = true
        let developer = try RawDeveloper(data: raw.data())
        #expect(developer.noiseScale(1, shownAtHalfSize: true) == 2)
        #expect(developer.noiseScale(1) == 1)
        #expect(developer.smallSettings(settings, k: 1) != nil)
        var exact = settings
        exact.shownAtHalfSize = false
        let blocks = try developer.develop(settings).pixels, own = try developer.develop(exact).pixels
        #expect(blocks != own)
        // Each pixel keeps its own detail: the difference from the exact development is far
        // smaller than the noise.
        let mean = zip(blocks, own).map { abs($0 - $1) }.reduce(0, +) / Float(blocks.count)
        #expect(mean < 0.01)
        try compare(raw, settings: settings, tolerance: 4e-3, "whole")
        try compare(raw, region: PixelRect(x: 5, y: 3, width: 41, height: 29), settings: settings, tolerance: 4e-3, "a part")
        try compare(raw, settings: settings, mostWorkPixels: 1, tolerance: 4e-3, "in work areas")
        raw.orientation = 6
        raw.defaultCrop = (3, 5, 151, 109)
        try compare(raw, settings: settings, mostWorkPixels: 1, tolerance: 4e-3, "turned, cropped, in work areas")
        let w = 80, h = 64
        let planes = TestRaw(width: w, height: h, samples: TestRaw.planes(width: w, height: h, light: Self.scene(width: w, height: h, noise: 0.03)), planes: 3, white: 65535)
        try compare(planes, settings: settings, tolerance: 4e-3, "three planes")
    }

    /// Kept developments serve black and white (no measured response) from the colour one by the
    /// source's matrix, as a fresh development of it would be.
    @Test func keptDevelopmentsAreIndependentOfCalibrationOrder() throws {
        let width = 160, height = 120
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
        let data = writer.data(samples: samples)
        let raw = try RawSource(data: data)
        let facts = raw.facts
        let defaults = facts.photoDefaults
        func settings(_ changes: JSONValue) throws -> RenderPlan.RawDevelopment {
            var state = EditingState(defaults: defaults)
            try state.set(changes)
            return RenderPlan(
                state: state, defaults: defaults, aspect: Double(width) / Double(height), camera: facts.make, orientation: facts.orientation, rawFacts: facts
            ).raw
        }
        let colour = try settings(.object([:])), mono = try settings(.object(["ConvertToGrayscale": true]))
        #expect(try raw.recolouring(for: mono)?.base == colour)
        let cool = try settings(.object(["BlueSaturation": -100, "RedHue": 25]))
        let warm = try settings(.object(["GreenHue": -80, "RedSaturation": 90]))
        let kept = KeptDevelopments(raw)
        try kept.prepare(gpu: gpu)
        for k in [1, 2] {
            let size = try raw.developedSize(at: 1 / Double(k)).size
            var made: Readback?
            try gpu.run { commands in
                _ = try kept.whole(scale: 1 / Double(k), settings: colour, gpu: gpu, commands: &commands)
                let texture = try #require(try kept.whole(scale: 1 / Double(k), settings: mono, gpu: gpu, commands: &commands))
                made = commands.read(texture)
            }
            let rgba = made!.floats
            let recoloured = (0..<(size.width * size.height * 3)).map { rgba[($0 / 3) * 4 + $0 % 3] }
            let own = try developOnGPU(try RawSource(data: data), size, k: k, mono)
            let worst = zip(recoloured, own).map { abs($0 - $1) / max(1, abs($1)) }.max() ?? 0
            #expect(worst < 4e-3, "at 1/\(k): \(worst)")

            // Changing the order of the edits, including after an eviction, must
            // never change the half-float samples for a given development.
            func read(_ settings: RenderPlan.RawDevelopment, in cache: KeptDevelopments) throws -> [Float] {
                var out: Readback?
                try gpu.run { commands in
                    let image = try #require(try cache.whole(scale: 1 / Double(k), settings: settings, gpu: gpu, commands: &commands))
                    out = commands.read(image)
                }
                return try #require(out).floats
            }
            let choices = [colour, mono, cool, warm]
            let fresh = try choices.map { try read($0, in: KeptDevelopments(raw)) }
            let bytes = size.width * size.height * 8
            let small = KeptDevelopments(raw, room: 2 * bytes)
            for i in [2, 3, 0, 1, 3, 2, 1, 0] {
                let pixels = try read(choices[i], in: small)
                let identical = pixels.elementsEqual(fresh[i])
                #expect(identical, "edit \(i) after other calibrations at 1/\(k)")
                #expect(small.keptBytes <= 2 * bytes)
            }
        }
    }

    @Test func noiseReductionAtAWorkingScaleInWorkAreasJoinsWithoutSeams() throws {
        var raw = Self.bayer(width: 900, height: 640, noise: 0.03)
        raw.orientation = 8
        raw.defaultCrop = (5, 3, 887, 631)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.luminanceSmoothing = 60
        settings.colorNoiseReduction = 60
        for k in [2, 4] { try compare(raw, k: k, settings: settings, mostWorkPixels: 1, tolerance: 4e-3, "in work areas at 1/\(k)") }
    }

    @Test func noiseReductionInWorkAreasJoinsWithoutSeams() throws {
        let raw = Self.bayer(width: 900, height: 640, noise: 0.03)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.luminanceSmoothing = 60
        settings.colorNoiseReduction = 60
        try compare(raw, settings: settings, mostWorkPixels: 1, tolerance: 4e-3, "in work areas")
    }

    /// A part of a picture whose colour is reduced inside its demosaic, in small work areas, at an
    /// odd size: the colour's coarse levels come from the whole cells picture made apart from the
    /// work areas (RawWork.cellAreas), with and without the luminance's reduction.
    @Test func aPartWithItsColourReducedInsideTheDemosaicDevelopsAsTheReferenceDoes() throws {
        let raw = Self.bayer(width: 701, height: 503, noise: 0.04)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.luminanceSmoothing = 40
        settings.colorNoiseReduction = 70
        let region = PixelRect(x: 237, y: 181, width: 150, height: 120)
        try compare(raw, region: region, settings: settings, mostWorkPixels: 1, tolerance: 4e-3, "a part, both")
        settings.luminanceSmoothing = 0
        try compare(raw, region: region, settings: settings, mostWorkPixels: 1, tolerance: 4e-3, "a part, colour alone")
    }

    @Test func noiseReductionsWorkAreasReachFarEnough() throws {
        // The graphics processor's own development in small work areas against it in one, each
        // by a source of its own (so that the coarse levels' small picture is made in parts too).
        // The strongest settings, on strong noise.
        let data = Self.bayer(width: 900, height: 640, noise: 0.06).data()
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.luminanceSmoothing = 100
        settings.luminanceNoiseReductionDetail = 0
        settings.colorNoiseReduction = 100
        settings.colorNoiseReductionDetail = 0
        settings.colorNoiseReductionSmoothness = 100
        let source = try RawSource(data: data)
        let region = try source.developedSize(at: 1).size
        let whole = try developOnGPU(source, region, k: 1, settings)
        let inParts = try RawSource(data: data)
        inParts.mostWorkPixels = 1
        let parts = try developOnGPU(inParts, region, k: 1, settings)
        let w = worst(parts, whole, width: region.width)
        if ProcessInfo.processInfo.environment["OSCURU_RAW_REPORT"] != nil { print("work areas against one: worst \(w.difference) at (\(w.x), \(w.y))") }
        #expect(w.difference < 1e-3, "\(w.difference) at (\(w.x), \(w.y))")
    }

    @Test func changingColourNoiseReductionRebuildsTheSmallDemosaic() throws {
        let data = Self.bayer(width: 300, height: 200, noise: 0.06).data()
        let developer = try RawDeveloper(data: data)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: 4200, tint: 12))
        settings.luminanceSmoothing = 30
        settings.colorNoiseReduction = 0
        let unfiltered = try developer.values(settings).greenBlend
        try #require(unfiltered != .zero)
        let shared = try RawSource(data: data)
        let region = try shared.developedSize(at: 1).size
        // Keep luminance reduction active so the small picture is used on both sides.
        for amount in [0.0, 25, 0, 0.5, 1] {
            settings.colorNoiseReduction = amount
            let previous = try developOnGPU(shared, region, k: 1, settings)
            let fresh = try developOnGPU(RawSource(data: data), region, k: 1, settings)
            let error = worst(previous, fresh, width: region.width)
            #expect(error.difference == 0, "colour reduction \(amount) after editing")
        }
    }

    @Test func whatASourceKeepsFollowsTheSettings() throws {
        // A source keeps the coarse levels' small picture for a white balance and their correction
        // for the noise settings too: changing either develops as a new source does.
        let data = Self.bayer(width: 300, height: 200, noise: 0.03).data()
        let source = try RawSource(data: data)
        let region = try source.developedSize(at: 1).size
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.colorNoiseReduction = 40
        _ = try developOnGPU(source, region, k: 1, settings)
        settings.luminanceSmoothing = 30
        #expect(try developOnGPU(source, region, k: 1, settings) == developOnGPU(RawSource(data: data), region, k: 1, settings), "other noise settings")
        settings.whiteBalance = .temperature(kelvin: 4200, tint: 12)
        #expect(try developOnGPU(source, region, k: 1, settings) == developOnGPU(RawSource(data: data), region, k: 1, settings), "another white balance")
        settings.luminanceSmoothing = 0
        settings.colorNoiseReduction = 0
        #expect(try developOnGPU(source, region, k: 1, settings) == developOnGPU(RawSource(data: data), region, k: 1, settings), "none")
        // Colour noise reduction turned on changes the demosaic's green on a noisy picture
        // (RawDeveloper.Values.greenBlend), and so the small picture made from it.
        let noisy = Self.bayer(width: 300, height: 200, noise: 0.06).data()
        let kept = try RawSource(data: noisy)
        var blend = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        blend.luminanceSmoothing = 30
        _ = try developOnGPU(kept, region, k: 1, blend)
        blend.colorNoiseReduction = 40
        #expect(try developOnGPU(kept, region, k: 1, blend) == developOnGPU(RawSource(data: noisy), region, k: 1, blend), "colour noise reduction on")
        // Each working scale keeps its own: previews at 1/2 and 1/4 and the photo's own size taking
        // turns develop as new sources do.
        settings.colorNoiseReduction = 40
        for k in [2, 4, 1, 2, 8, 1] {
            let size = try source.developedSize(at: 1 / Double(k)).size
            #expect(try developOnGPU(source, size, k: k, settings) == developOnGPU(RawSource(data: data), size, k: k, settings), "at 1/\(k)")
        }
    }

    @Test func measuredRadialGainAppliesOnceAndLeavesTheNegativeIntact() throws {
        let w = 96, h = 64
        let samples = TestRaw.mosaic(width: w, height: h, black: 0) { _, _ in SIMD3(repeating: 0.12) }
        func file(_ coefficient: Double) -> Data {
            var writer = DNGWriter(width: w, height: h)
            writer.make = "Apple"
            writer.uniqueCameraModel = "iPhone10,1 back camera"
            writer.opcodeList3 = TestOpcodes.list([TestOpcodes.fixVignetteRadial([coefficient], centre: (0.5, 0.5))])
            return writer.data(samples: samples)
        }
        let data = file(2.5)
        let developer = try RawDeveloper(data: data)
        #expect(developer.negative.opcodes3 == (try RawNegative(dng: data)).opcodes3)
        let region = PixelRect(x: 0, y: 0, width: w, height: h)
        let source = try RawSource(data: data)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let expected = try developOnGPU(RawSource(data: file(1.5)), region, k: 1, settings)
        for enabled in [false, true] {
            settings.lensProfileEnable = enabled
            #expect(try developOnGPU(source, region, k: 1, settings) == expected)
        }
    }

    @Test func listThreesGainsAndTheLensDevelopAsTheReferenceDoes() throws {
        let w = 120, h = 90
        var raw = Self.bayer(width: w, height: h)
        raw.opcodeList3 = TestOpcodes.list([
            TestOpcodes.fixVignetteRadial([0.3, -0.1], centre: (0.45, 0.55)),
            TestOpcodes.warpRectilinear(
                [([1, 0.02, -0.01, 0], [0.001, -0.002]), ([1, 0.015, -0.008, 0], [0.001, -0.002]), ([1.002, 0.01, -0.006, 0], [0.001, -0.002])], centre: (0.5, 0.48)),
            TestOpcodes.fixVignetteRadial([0.1], centre: (0.5, 0.5)),
        ])
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.lensProfileEnable = false
        try compare(raw, settings: settings, tolerance: 2e-3, "lens corrections off")
        settings.lensProfileEnable = true
        try compare(raw, settings: settings, tolerance: 3e-3, "lens corrections on")
        raw.orientation = 6
        raw.defaultCrop = (4, 2, 110, 84)
        try compare(raw, settings: settings, tolerance: 3e-3, "turned and cropped")
        try compare(raw, settings: settings, mostWorkPixels: 1, tolerance: 3e-3, "in work areas")
    }

    /// A file whose opcode list 2 works on the whole sensor before it is uploaded (the others are
    /// uploaded a strip at a time): a vignette strong enough to push the corners' clipped
    /// photosites far from white.
    @Test func listTwoDevelopsAsTheReferenceDoes() throws {
        var raw = Self.bayer(width: 120, height: 90)
        raw.tags[TIFFTag.opcodeList2] = TestOpcodes.list([TestOpcodes.fixVignetteRadial([0.6, 0.2], centre: (0.4, 0.6))])
        try compare(raw, tolerance: 2e-3, "a mosaic")
        let w = 90, h = 60
        var planes = TestRaw(width: w, height: h, samples: TestRaw.planes(width: w, height: h, light: Self.scene(width: w, height: h)), planes: 3, white: 65535)
        planes.tags[TIFFTag.opcodeList2] = raw.tags[TIFFTag.opcodeList2]
        try compare(planes, tolerance: 2e-3, "three planes")
    }

    /// The profile's gain table map, laid on the picture the file's warp corrects, with lens
    /// corrections on and off, turned and cropped, at 1 / 2 and in work areas.
    @Test func theProfilesGainTableMapDevelopsAsTheReferenceDoes() throws {
        let w = 120, h = 90
        var raw = Self.bayer(width: w, height: h)
        var gains: [Double] = []
        for row in 0..<3 {
            for column in 0..<4 {
                for i in 0..<16 { gains.append(0.7 + (0.5 + 0.2 * Double(row) + 0.1 * Double(column)) * pow(Double(i) / 15, 1.5)) }
            }
        }
        raw.tags[TestGainTables.tag1] = TestGainTables.version1(
            points: (3, 4), spacing: (0.45, 0.3), origin: (0.05, 0.02), entries: 16, weights: [0.2, 0.5, 0.1, 0.1, 0.1], gains: gains)
        try compare(raw, tolerance: 2e-3, "the map alone")
        raw.opcodeList3 = TestOpcodes.list([
            TestOpcodes.warpRectilinear([([1, 0.03, -0.01, 0], [0.001, -0.002])], centre: (0.5, 0.48))
        ])
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        for on in [true, false] {
            settings.lensProfileEnable = on
            try compare(raw, settings: settings, tolerance: 2e-3, "with the warp, lens corrections \(on ? "on" : "off")")
        }
        raw.orientation = 6
        raw.defaultCrop = (4, 2, 110, 84)
        try compare(raw, settings: settings, tolerance: 2e-3, "turned and cropped")
        try compare(raw, k: 2, settings: settings, tolerance: 2e-3, "at 1 / 2")
        try compare(raw, settings: settings, mostWorkPixels: 1, tolerance: 2e-3, "in work areas")
    }

    @Test func listThreesOtherOpcodesAreDevelopedByTheReference() throws {
        var raw = Self.bayer(width: 64, height: 48)
        // MapPolynomial (8) on every pixel of plane 0: x ↦ 0.01 + 0.95 x.
        let area = TestOpcodes.u32(0) + TestOpcodes.u32(0) + TestOpcodes.u32(48) + TestOpcodes.u32(64) + TestOpcodes.u32(0) + TestOpcodes.u32(1)
            + TestOpcodes.u32(1) + TestOpcodes.u32(1)
        let polynomial = TestOpcodes.Opcode(id: 8, parameters: area + TestOpcodes.u32(1) + TestOpcodes.f64(0.01) + TestOpcodes.f64(0.95))
        raw.opcodeList3 = TestOpcodes.list([polynomial])
        try compare(raw, tolerance: 2e-3, "on the processor")
    }
}

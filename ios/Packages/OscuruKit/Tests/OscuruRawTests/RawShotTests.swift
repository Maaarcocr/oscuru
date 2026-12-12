import Foundation
import RawTestFiles
import Testing

@testable import OscuruCore
@testable import OscuruGPU
@testable import OscuruRaw

/// A shot's merges of other sizes than the photo's (frames merged onto a finer grid: three colours a
/// pixel, twice the file's size) developed at the photo's size.
@Suite(.serialized) struct RawShotTests {
    let gpu: GPU
    /// The scene as the camera's file has it (a Bayer mosaic) and merged onto a finer grid.
    let small: RawSource
    let large: RawSource
    let smallData: Data

    init() throws {
        gpu = try GPU.shared()
        let (w, h) = (64, 48)
        smallData = RawSourceTests.bayer(width: w, height: h).data()
        small = try RawSource(data: smallData)
        let light = RawSourceTests.scene(width: 2 * w, height: 2 * h)
        large = try RawSource(
            data: TestRaw(width: 2 * w, height: 2 * h, samples: TestRaw.planes(width: 2 * w, height: 2 * h, light: light), planes: 3, white: 65535).data())
    }

    /// Settings that ask for the frames merged another way than the file's.
    static var merged: RenderPlan.RawDevelopment {
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.frames = FrameMerge(way: .single(2))
        return settings
    }

    /// A shot of `width` × `height` whose file is `file` and whose other merge is `merge`.
    func shot(_ file: RawSource, merge: RawSource) -> RawShot {
        RawShot(width: file.width, height: file.height, lens: file.lens) { way in way == nil ? file : merge }
    }

    /// `region` of `source` at 1 / k, developed into a texture at `origin`: RGB, three floats a pixel.
    func develop(_ source: SceneSource, _ region: PixelRect, k: Int, _ settings: RenderPlan.RawDevelopment, origin: (x: Int, y: Int) = (0, 0)) throws -> [Float] {
        try source.prepare(gpu: gpu)
        let texture = try gpu.texture(width: region.width + origin.x, height: region.height + origin.y, format: .rgba16Float)
        var readback: Readback?
        try gpu.run { commands in
            try source.develop(region, scale: 1 / Double(k), settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
            readback = commands.read(texture, PixelRect(x: origin.x, y: origin.y, width: region.width, height: region.height))
        }
        let rgba = readback!.floats
        return (0..<(region.width * region.height * 3)).map { rgba[($0 / 3) * 4 + $0 % 3] }
    }

    @Test func aMergeOfThePhotosSizeIsDevelopedAsItIs() throws {
        let photo = shot(small, merge: small)
        let size = try photo.developedSize(at: 1).size
        #expect(try develop(photo, size, k: 1, Self.merged) == develop(small, size, k: 1, Self.merged))
    }

    @Test func aMergeAWholeFactorLargerIsDevelopedThatMuchSmaller() throws {
        let photo = shot(small, merge: large)
        for k in [1, 3] {
            let size = try photo.developedSize(at: 1 / Double(k)).size
            #expect(try develop(photo, size, k: k, Self.merged) == develop(large, size, k: 2 * k, Self.merged), "at 1 / \(k)")
        }
        // The file's own picture is the photo's.
        let size = try photo.developedSize(at: 1).size
        #expect(try develop(photo, size, k: 1, RenderPlan.RawDevelopment(whiteBalance: .asShot)) == develop(small, size, k: 1, RenderPlan.RawDevelopment(whiteBalance: .asShot)))
    }

    @Test func aSmallerMergeIsResampledToThePhotosPixels() throws {
        let photo = shot(large, merge: small)
        // At an even scale it is the smaller picture pixel for pixel.
        let half = try photo.developedSize(at: 0.5).size
        #expect(try develop(photo, half, k: 2, Self.merged) == develop(small, half, k: 1, Self.merged))
        // Otherwise sampled between its pixels: as the CPU reference's development, at the largest
        // whole scale still as fine as the photo, sampled with Catmull-Rom.
        let reference = try RawDeveloper(data: smallData).develop(Self.merged)
        for (k, region, origin) in [(1, nil, (0, 0)), (3, nil, (0, 0)), (1, PixelRect(x: 37, y: 21, width: 50, height: 33), (3, 2))] as [(Int, PixelRect?, (Int, Int))] {
            let region = try region ?? photo.developedSize(at: 1 / Double(k)).size
            let m = max(1, k / 2)
            let whole = ReferenceImage(width: reference.width, height: reference.height, pixels: reference.pixels)
            let image = m == 1 ? whole : ReferenceRenderer.blockAverage(whole, m)
            let step = Double(k) * 0.5 / Double(m)
            var expected = [Float](repeating: 0, count: region.width * region.height * 3)
            for y in 0..<region.height {
                for x in 0..<region.width {
                    let at = Self.catmullRom(image, (Double(region.x + x) + 0.5) * step - 0.5, (Double(region.y + y) + 0.5) * step - 0.5)
                    for c in 0..<3 { expected[(y * region.width + x) * 3 + c] = Float(at[c]) }
                }
            }
            let got = try develop(photo, region, k: k, Self.merged, origin: origin)
            var worst: Float = 0
            for i in got.indices { worst = max(worst, abs(got[i] - expected[i]) / max(abs(expected[i]), 0.01)) }
            if ProcessInfo.processInfo.environment["OSCURU_RAW_REPORT"] != nil { print("resampled at 1 / \(k), \(region): worst \(worst)") }
            #expect(worst < 3e-3, "at 1 / \(k), \(region): \(worst)")
        }
    }

    /// `image` sampled at (x, y) in its pixels (centres at whole numbers) with Catmull-Rom, its
    /// edges extended.
    static func catmullRom(_ image: ReferenceImage, _ x: Double, _ y: Double) -> SIMD3<Double> {
        func weights(_ t: Double) -> [Double] {
            let t2 = t * t, t3 = t2 * t
            return [0.5 * (-t3 + 2 * t2 - t), 0.5 * (3 * t3 - 5 * t2 + 2), 0.5 * (-3 * t3 + 4 * t2 + t), 0.5 * (t3 - t2)]
        }
        let x0 = Int(x.rounded(.down)), y0 = Int(y.rounded(.down))
        let wx = weights(x - Double(x0)), wy = weights(y - Double(y0))
        var sum = SIMD3<Double>.zero
        for j in 0..<4 {
            let yy = min(max(y0 - 1 + j, 0), image.height - 1)
            for i in 0..<4 {
                let xx = min(max(x0 - 1 + i, 0), image.width - 1)
                let p = (yy * image.width + xx) * 3
                sum += wx[i] * wy[j] * SIMD3(Double(image.pixels[p]), Double(image.pixels[p + 1]), Double(image.pixels[p + 2]))
            }
        }
        return sum
    }
}

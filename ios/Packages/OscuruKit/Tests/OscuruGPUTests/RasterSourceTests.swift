import Foundation
@testable import OscuruCore
@testable import OscuruGPU
import Testing

struct RasterSourceTests {
    let gpu: GPU

    init() throws {
        gpu = try GPU.shared()
    }

    private typealias Paint = @Sendable (Int, Int) -> SIMD4<Float>

    private func image(_ w: Int, _ h: Int, orientation: Int = 1, preview: (Int, Int)? = nil, paint: @escaping Paint) -> RasterSource {
        RasterSource(width: w, height: h, orientation: orientation) { targetW, targetH in
            let (width, height) = preview.flatMap { targetW <= $0.0 && targetH <= $0.1 ? $0 : nil } ?? (w, h)
            return RasterSource.Raster(width: width, height: height) { rect, bytes in
                #expect(rect.x >= 0 && rect.y >= 0 && rect.maxX <= width && rect.maxY <= height)
                #expect(bytes.count == rect.width * rect.height * 8)
                let out = bytes.bindMemory(to: UInt16.self)
                var i = 0
                for y in rect.y..<rect.maxY {
                    for x in rect.x..<rect.maxX {
                        let pixel = paint(x, y)
                        for c in 0..<4 {
                            out[i] = Half.bits(pixel[c])
                            i += 1
                        }
                    }
                }
            }
        }
    }

    private func develop(
        _ source: RasterSource, k: Int = 1, rect: PixelRect? = nil, _ settings: RenderPlan.RawDevelopment = .init(whiteBalance: .asShot)
    ) throws -> [SIMD3<Float>] {
        let scale = 1 / Double(k)
        let region = try rect ?? source.developedSize(at: scale).size
        let texture = try gpu.texture(width: region.width + 3, height: region.height + 4, format: .rgba16Float)
        var commands = Commands()
        try source.develop(region, scale: scale, settings: settings, gpu: gpu, into: texture, at: (2, 1), commands: &commands)
        let read = commands.read(texture)
        try gpu.run(commands)
        let values = read.floats
        var pixels: [SIMD3<Float>] = []
        for y in 1...region.height {
            for x in 2..<(region.width + 2) {
                let i = (y * texture.width + x) * 4
                #expect(values[i + 3] == 1)
                pixels.append(SIMD3(values[i], values[i + 1], values[i + 2]))
            }
        }
        return pixels
    }

    @Test func exifAndPartialBlocks() throws {
        for orientation in 1...8 {
            let source = image(5, 3, orientation: orientation) { x, y in
                let l = Float(1 + x + y * 5) / 8
                return SIMD4(l, l, l, 1)
            }
            #expect(source.width == (orientation < 5 ? 5 : 3))
            for k in [1, 2, 3] {
                let drawn = try develop(source, k: k)
                var i = 0
                for top in stride(from: 0, to: source.height, by: k) {
                    for left in stride(from: 0, to: source.width, by: k) {
                        var sum = 0, count = 0
                        for y in top..<min(top + k, source.height) {
                            for x in left..<min(left + k, source.width) {
                                let (sx, sy) = RawDeveloper.stored(x, y, orientation: orientation, width: 5, height: 3)
                                sum += 1 + sx + sy * 5
                                count += 1
                            }
                        }
                        #expect(abs(drawn[i].x - Float(sum) / Float(8 * count)) < 0.001)
                        i += 1
                    }
                }
            }
        }
    }

    @Test func previewUsesItsExactExtent() throws {
        let source = image(11, 3, preview: (7, 2)) { x, _ in SIMD4(Float(x), Float(x), Float(x), 1) }
        let drawn = try develop(source, k: 3)
        // The first output covers [0, 7/4), so it sees all of pixel 0 and 3/4 of 1.
        #expect(abs(drawn[0].x - 3.0 / 7) < 0.001)
        #expect(abs(drawn[3].x - (6 - 3.0 / 7)) < 0.003)
        let part = try develop(source, k: 3, rect: PixelRect(x: 1, y: 0, width: 2, height: 1))
        #expect(part == Array(drawn[1...2]))
        let full = try develop(source)
        #expect(full[10].x == 10)
    }

    @Test func primariesExtendedColourAndTransparentEdges() throws {
        let source = image(3, 1) { x, _ in
            x == 0 ? SIMD4(0.75, -0.125, 0.25, 0.5) : SIMD4(repeating: 0)
        }
        let pixels = try develop(source)
        let expected = ProfileTables.times(ProfileTables.toProPhoto(0), [1.5, -0.25, 0.5])
        for c in 0..<3 { #expect(abs(pixels[0][c] - Float(expected[c])) < 0.001) }
        #expect(pixels[1] == .zero)
        #expect(try develop(source, k: 2)[0] == pixels[0])
    }

    @Test func correctsWhiteAndKeepsNeutralCalibration() throws {
        let grey = image(1, 1) { _, _ in SIMD4(0.2, 0.2, 0.2, 1) }
        let warm = try develop(grey, .init(whiteBalance: .temperature(kelvin: 9000, tint: 0)))[0]
        let cool = try develop(grey, .init(whiteBalance: .temperature(kelvin: 4500, tint: 0)))[0]
        let magenta = try develop(grey, .init(whiteBalance: .temperature(kelvin: 6500, tint: 60)))[0]
        #expect(warm.x > warm.z && cool.x < cool.z)
        #expect(magenta.y < (magenta.x + magenta.z) / 2)
        var calibration = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        calibration.blueHue = 25
        calibration.blueSaturation = 80
        // A neutral must stay put in the matrix. On Metal, fused multiply-add can
        // put the two sums on opposite sides of a half-float rounding boundary.
        let neutral = [0.2, 0.2, 0.2]
        let original = ProfileTables.times(ProfileTables.toProPhoto(0), neutral)
        let adjusted = ProfileTables.times(calibration.rasterMatrix(), neutral)
        let before = try develop(grey)[0], after = try develop(grey, calibration)[0]
        for c in 0..<3 {
            #expect(abs(original[c] - adjusted[c]) < 1e-12)
            #expect(abs(Int(Half.bits(before[c])) - Int(Half.bits(after[c]))) <= 1)
        }
        let blue = image(1, 1) { _, _ in SIMD4(0.2, 0.3, 0.7, 1) }
        #expect(try develop(blue, calibration) != develop(blue))
    }

    @Test func denoisingProtectsEdgesAndAgreesAcrossTiles() throws {
        let photo = image(13, 19, orientation: 6) { x, y in
            let base: Float = y < 9 ? 0.8 : 0.2
            let noise: Float = (x + y).isMultiple(of: 2) ? 0.01 : -0.01
            return SIMD4(base + 2 * noise, base + noise, base, 1)
        }
        let plain = try develop(photo)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.luminanceSmoothing = 100
        settings.colorNoiseReduction = 100
        let smooth = try develop(photo, settings)
        #expect(abs(smooth[0].x - smooth[1].x) < abs(plain[0].x - plain[1].x))
        #expect(abs(smooth[0].x - smooth[0].z) < abs(plain[0].x - plain[0].z))
        #expect(smooth[10].x - smooth[9].x > 0.55)
        for k in [1, 2] {
            let whole = try develop(photo, k: k, settings)
            let width = (photo.width + k - 1) / k
            let rect = PixelRect(x: 3, y: 1, width: 5, height: 4)
            let part = try develop(photo, k: k, rect: rect, settings)
            for y in 0..<rect.height {
                let start = (y + rect.y) * width + rect.x
                #expect(Array(part[y * rect.width..<(y + 1) * rect.width]) == Array(whole[start..<start + rect.width]))
            }
        }
    }
}

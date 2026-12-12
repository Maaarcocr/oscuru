import Foundation
@testable import OscuruCore
import Testing

@testable import OscuruGPU

/// A made-up photo of any size, worked out on the graphics processor wherever it is developed
/// (`pattern.wgsl`): a sky with a sun far above white, clouds, a skyline with hard edges,
/// textured ground, a face-like patch and saturated colours. It exercises tiled and cached developments without a photo fixture.
final class PatternSource: SceneSource, @unchecked Sendable {
    let width: Int
    let height: Int
    var lens: RenderPlan.WarpRectilinear? { nil }

    init(width: Int, height: Int) {
        precondition(width > 0 && height > 0, "a picture needs a size")
        self.width = width
        self.height = height
    }

    func prepare(gpu: GPU) throws {}

    func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands
    ) throws {
        let k = try developedSize(of: region, at: scale).k
        guard let url = Bundle.module.url(forResource: "pattern", withExtension: "wgsl") else { throw GPUError.invalid("missing test pattern") }
        let source = try String(contentsOf: url, encoding: .utf8)
        let shader = try KernelLibrary.substitute(source, ["FORMAT": texture.format.wgsl])
        var params = Params()
        params.rect(PixelRect(x: origin.x, y: origin.y, width: region.width, height: region.height))
        params.ivec2(region.x - origin.x, region.y - origin.y)
        params.ivec2(width, height)
        params.int(k)
        commands.dispatch(
            try gpu.kernel(shader, entry: "pattern"), over: region,
            [.params(params), .storage(texture)])
    }
}

struct PatternSourceTests {
    @Test func testPatternAveragesPartialBlocks() throws {
        let gpu = try GPU.shared()
        // At scale 1 and at 1 / 3, a block average of it, with the sun far above white and darks below 0.1.
        let source = PatternSource(width: 300, height: 200)
        var whole = Readback(region: PixelRect(x: 0, y: 0, width: 1, height: 1), format: .rgba16Float)
        var third = whole
        try gpu.run { commands in
            let full = try gpu.texture(width: 300, height: 200, format: .rgba16Float)
            try source.develop(PixelRect(x: 0, y: 0, width: 300, height: 200), scale: 1, settings: RenderPlan.RawDevelopment(whiteBalance: .asShot), gpu: gpu, into: full, at: (0, 0), commands: &commands)
            whole = commands.read(full)
            let small = try gpu.texture(width: 100, height: 67, format: .rgba16Float)
            try source.develop(PixelRect(x: 0, y: 0, width: 100, height: 67), scale: 1.0 / 3, settings: RenderPlan.RawDevelopment(whiteBalance: .asShot), gpu: gpu, into: small, at: (0, 0), commands: &commands)
            third = commands.read(small)
        }
        let pixels = whole.floats
        let greens = stride(from: 1, to: pixels.count, by: 4).map { pixels[$0] }
        #expect(greens.max()! > 3, "the sun")
        #expect(greens.min()! < 0.1, "the darks")
        var rgb = [Float](repeating: 0, count: 300 * 200 * 3)
        for index in 0..<(300 * 200) {
            for channel in 0..<3 { rgb[index * 3 + channel] = pixels[index * 4 + channel] }
        }
        let block = ReferenceRenderer.blockAverage(ReferenceImage(width: 300, height: 200, pixels: rgb), 3)
        let small = third.floats
        var worst: Float = 0
        for index in 0..<(100 * 67) {
            for channel in 0..<3 {
                let expected: Float = block.pixels[index * 3 + channel]
                let difference: Float = abs(small[index * 4 + channel] - expected)
                worst = Swift.max(worst, difference / Swift.max(0.05, expected))
            }
        }
        // Halves both ways: a few thousandths.
        #expect(worst < 0.01)
    }
}

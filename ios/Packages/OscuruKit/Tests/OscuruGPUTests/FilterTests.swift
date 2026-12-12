import Foundation
import Testing

@testable import OscuruCore
@testable import OscuruGPU

/// The renderer's separable filters against the reference's own sums, on noise, at every kind of
/// size: narrower than a workgroup's span, a line wide, not a whole number of spans, and windows
/// reaching past the picture.
@Suite(.serialized)
struct FilterTests {
    let gpu: GPU
    let renderer: Renderer
    let pass: RenderPass

    init() throws {
        gpu = try GPU.shared()
        renderer = try Renderer(gpu: gpu)
        pass = try RenderPass(
            renderer: renderer, plan: plan([]), source: ImageSource(chart(width: 8, height: 8)), width: 8, height: 8, mattes: MaskMattes(), output: .linear,
            transients: Transients(gpu: gpu))
    }

    let sizes = [(37, 23), (300, 7), (1, 300), (300, 1), (257, 129)]

    /// Noise of four channels, roughly the spread of log luminance and its square.
    func noise(_ width: Int, _ height: Int, seed: UInt32) -> [Float] {
        (0..<width * height * 4).map { Float(12 * wobble($0, seed)) + ($0 % 4 == 3 ? 40 : 0) }
    }

    func channels(_ format: PixelFormat) -> Int { format.bytesPerPixel / 4 }

    func upload(_ values: [Float], _ width: Int, _ height: Int, format: PixelFormat) throws -> Texture {
        let texture = try gpu.texture(width: width, height: height, format: format)
        let channels = channels(format)
        var packed: [Float] = []
        for index in stride(from: 0, to: values.count, by: 4) { packed += values[index..<(index + channels)] }
        try packed.withUnsafeBytes { try gpu.write($0, rowBytes: width * channels * 4, to: texture) }
        return texture
    }

    func read(_ texture: Texture) throws -> [Float] {
        var readback: Readback?
        try gpu.run("read") { readback = $0.read(texture) }
        return try #require(readback).floats
    }

    func channel(_ values: [Float], _ c: Int, of channels: Int = 4) -> [Float] {
        stride(from: c, to: values.count, by: channels).map { values[$0] }
    }

    @Test func compactGuidedTermsMatchASeparateIdenticalGuide() throws {
        let (w, h) = (133, 35)
        let values = noise(w, h, seed: 145)
        let input = try upload(values, w, h, format: .rgba32Float)
        let copy = try upload(values, w, h, format: .rgba32Float)
        for sliding in [true, false] {
            var commands = Commands()
            let compact = try pass.guided(input, guide: input, radius: 11, epsilon: 0.25, sliding: sliding, commands: &commands)
            let distinct = try pass.guided(input, guide: copy, radius: 11, epsilon: 0.25, sliding: sliding, commands: &commands)
            try gpu.run(commands)
            #expect(compact.format == .rg32Float && distinct.format == .rg32Float)
            let a = try read(compact), b = try read(distinct)
            #expect(a.count == w * h * 2)
            #expect(zip(a, b).allSatisfy { abs($0 - $1) < 1e-5 })
        }
    }

    @Test func aPreviewUsesItsOwnPixelsAndHalfSizeAveragesEachBlock() throws {
        let w = 70, h = 38
        let values = noise(w, h, seed: 39)
        let texture = try upload(values, w, h, format: .rgba32Float)
        var commands = Commands()
        let same = try pass.proxy(texture, commands: &commands)
        #expect(same === texture)
        #expect(commands.operations.isEmpty)
        let first = try RenderPass(
            renderer: renderer, plan: plan([]), source: ImageSource(chart(width: w, height: h)), width: w, height: h, mattes: MaskMattes(), output: .linear,
            transients: Transients(gpu: gpu), keepsFields: true)
        let kept = try first.proxy(texture, commands: &commands)
        #expect(kept !== texture)
        let half = try pass.areaResample(texture, width: w / 2, height: h / 2, commands: &commands)
        try gpu.run(commands)
        #expect(try read(kept) == values)
        func reference(_ pixels: [Float]) -> [Float] {
            ReferenceRenderer.areaResample(pixels, channels: 4, width: w, height: h, to: w / 2, h / 2)
        }
        // Metal can regroup the four Float taps. The reference accumulates in Double
        // and rounds after each axis. Bound roundoff by the input scale even when
        // opposite signs cancel to an average near zero.
        let actual = try read(half), expected = reference(values)
        try #require(actual.count == expected.count)
        let tolerance = 4 * values.map { $0.ulp }.max()!
        let errors = zip(actual, expected).map { abs($0 - $1) }
        #expect(errors.allSatisfy { $0 <= tolerance }, "Worst error \(errors.max()!), allowed \(tolerance)")

        // Small integers and their quarter sums are exact in any tap order.
        let integers = values.map { $0.rounded() }
        let input = try upload(integers, w, h, format: .rgba32Float)
        var exact = Commands()
        let result = try pass.areaResample(input, width: w / 2, height: h / 2, commands: &exact)
        try gpu.run(exact)
        #expect(try read(result) == reference(integers))
    }

    @Test func aShortBlurFinishesInOnePass() throws {
        let texture = try upload(noise(33, 17, seed: 83), 33, 17, format: .rgba32Float)
        var separate = Commands()
        let field = try pass.extract(texture, .luminance, format: .r32Float, commands: &separate)
        try gpu.run(separate)
        let values = try read(field)
        for reach in 1...5 {
            var commands = Commands()
            let sigma = Double(reach) / 3
            let out = try pass.blur(texture, sigma: sigma, format: .r32Float, field: .luminance, commands: &commands)
            #expect(commands.operations.count == (reach <= 4 ? 1 : 2))
            try gpu.run(commands)
            let result = try read(out)
            let expected = ReferenceRenderer.blur(values, width: 33, height: 17, sigma: sigma)
            #expect(zip(result, expected).allSatisfy { abs($0 - $1) < 1e-4 })
        }
    }

    @Test func boxMeansAreTheReferencesWhateverTheirRadius() throws {
        // Two full workgroups of sliding rows and part of a third.
        for (width, height) in sizes + [(2 * 32 * RenderPass.boxRun + 7, 3)] {
            let values = noise(width, height, seed: UInt32(width * 31 + height))
            let texture = try upload(values, width, height, format: .rgba32Float)
            // Up to the most a tile holds (128), one past it, and far past it.
            for radius in [1, 4, 16, 31, 128, 129, 250] {
                for sliding in [true, false] {
                var commands = Commands()
                let mean = try pass.boxMean(texture, radius: radius, sliding: sliding, commands: &commands)
                try gpu.run(commands)
                let got = try read(mean)
                var worst: Float = 0
                for c in 0..<4 {
                    let expected = EdgeSnap.boxMean(channel(values, c), width: width, height: height, radius: radius)
                    for (index, value) in channel(got, c).enumerated() { worst = max(worst, abs(value - expected[index])) }
                }
                #expect(worst < 1e-4, "\(width) × \(height), radius \(radius), sliding \(sliding): off by \(worst)")
                }
            }
        }
    }

    @Test(arguments: [PixelFormat.r32Float, .rg32Float, .rgba32Float])
    func blursAreTheReferencesBothTiledAndNot(format: PixelFormat) throws {
        let channels = channels(format)
        // And rows and columns longer than two of the tiled kernels' spans, ending part way through a third.
        for (width, height) in sizes + [(2 * RenderPass.blurSpan + 77, 5), (5, 2 * RenderPass.blurSpan + 77)] {
            let values = noise(width, height, seed: UInt32(width + 7 * height))
            let texture = try upload(values, width, height, format: format)
            // Both sides of the short kernel's cutoff, odd and even reaches,
            // the most a tile holds (128), and one past it.
            for sigma in [0.3, 1.3, 1.5, 2, 7.5, 20.5, 42.6, 43] {
                var commands = Commands()
                let blurred = try pass.blur(texture, sigma: sigma, format: format, commands: &commands)
                try gpu.run(commands)
                let got = try read(blurred)
                var worst: Float = 0
                for c in 0..<channels {
                    let expected = ReferenceRenderer.blur(channel(values, c), width: width, height: height, sigma: sigma)
                    for (index, value) in channel(got, c, of: channels).enumerated() { worst = max(worst, abs(value - expected[index])) }
                }
                #expect(worst < 1e-4, "\(format) \(width) × \(height), σ \(sigma) (reach \(RenderPass.blurReach(sigma))): off by \(worst)")
            }
        }
    }
}

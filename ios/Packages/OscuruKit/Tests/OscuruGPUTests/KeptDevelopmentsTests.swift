import Foundation
import OscuruCore
import Testing

@testable import OscuruGPU

/// A photo's developments kept on the graphics processor: made whole once, copied from after.
@Suite struct KeptDevelopmentsTests {
    let gpu: GPU

    init() throws {
        gpu = try GPU.shared()
    }

    /// A made-up photo that counts what it is asked to develop.
    final class Counting: SceneSource, @unchecked Sendable {
        let inner = PatternSource(width: 300, height: 200)
        var asked: [PixelRect] = []
        var width: Int { inner.width }
        var height: Int { inner.height }
        var lens: RenderPlan.WarpRectilinear? { nil }

        func prepare(gpu: GPU) throws {}

        func develop(
            _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
            commands: inout Commands
        ) throws {
            asked.append(region)
            try inner.develop(region, scale: scale, settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
        }
    }

    private func developed(_ source: SceneSource, _ region: PixelRect, k: Int, _ settings: RenderPlan.RawDevelopment) throws -> [Float] {
        let texture = try gpu.texture(width: region.width, height: region.height, format: .rgba16Float)
        var commands = Commands()
        try source.develop(region, scale: 1 / Double(k), settings: settings, gpu: gpu, into: texture, at: (0, 0), commands: &commands)
        let readback = commands.read(texture)
        try gpu.run(commands)
        return readback.floats
    }

    @Test func aDevelopmentIsMadeWholeOnceAndCopiedFromAfter() throws {
        let counting = Counting()
        let kept = KeptDevelopments(counting)
        let asShot = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let part = PixelRect(x: 10, y: 20, width: 50, height: 40)
        let first = try developed(kept, part, k: 1, asShot)
        #expect(counting.asked == [PixelRect(x: 0, y: 0, width: 300, height: 200)], "the whole development")
        #expect(try developed(kept, part, k: 1, asShot) == first)
        #expect(try developed(kept, PixelRect(x: 0, y: 0, width: 300, height: 1), k: 1, asShot).count == 300 * 4)
        #expect(counting.asked.count == 1, "copied from, not developed again")
        // What the source itself develops of the part.
        #expect(try developed(counting.inner, part, k: 1, asShot) == first)
        #expect(kept.keptBytes == 300 * 200 * 8)

        // Another scale, or another raw development, is another development.
        _ = try developed(kept, PixelRect(x: 0, y: 0, width: 150, height: 100), k: 2, asShot)
        _ = try developed(kept, part, k: 1, RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: 6000, tint: 5)))
        #expect(counting.asked.count == 3)
        kept.letGo()
        #expect(kept.keptBytes == 0)
    }

    @Test func oneTooLargeToKeepIsDevelopedRegionByRegion() throws {
        let counting = Counting()
        let kept = KeptDevelopments(counting, roomForOne: 300 * 200 * 8 - 1)
        let asShot = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let part = PixelRect(x: 10, y: 20, width: 50, height: 40)
        let first = try developed(kept, part, k: 1, asShot)
        _ = try developed(kept, part, k: 1, asShot)
        #expect(counting.asked == [part, part])
        #expect(try developed(counting.inner, part, k: 1, asShot) == first)
        #expect(kept.keptBytes == 0)
        // A smaller scale fits.
        _ = try developed(kept, PixelRect(x: 0, y: 0, width: 10, height: 10), k: 2, asShot)
        #expect(counting.asked.last == PixelRect(x: 0, y: 0, width: 150, height: 100))
    }

    @Test func theRoomTheyTakeTogetherIsKept() throws {
        let counting = Counting()
        // Room for one development at scale 1 and a half one, not two at scale 1.
        let kept = KeptDevelopments(counting, room: 300 * 200 * 8 + 150 * 100 * 8)
        let part = PixelRect(x: 0, y: 0, width: 8, height: 8)
        for kelvin in [5000.0, 6000] {
            _ = try developed(kept, part, k: 1, RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: kelvin, tint: 0)))
        }
        #expect(kept.keptBytes == 300 * 200 * 8, "the older one went")
        _ = try developed(kept, part, k: 2, RenderPlan.RawDevelopment(whiteBalance: .asShot))
        #expect(kept.keptBytes == 300 * 200 * 8 + 150 * 100 * 8)
    }
}

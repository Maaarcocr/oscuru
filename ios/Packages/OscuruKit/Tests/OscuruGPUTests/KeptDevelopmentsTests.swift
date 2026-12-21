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

    /// Another source with nothing to read in place, so every render develops into its own textures.
    final class Copying: SceneSource, @unchecked Sendable {
        let inner: SceneSource
        init(_ inner: SceneSource) { self.inner = inner }
        var width: Int { inner.width }
        var height: Int { inner.height }
        var lens: RenderPlan.WarpRectilinear? { inner.lens }

        func prepare(gpu: GPU) throws { try inner.prepare(gpu: gpu) }

        func develop(
            _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
            commands: inout Commands
        ) throws {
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

        // A coarser scale is averaged down from it, as the source would develop it.
        let half = PixelRect(x: 0, y: 0, width: 150, height: 100)
        let averaged = try developed(kept, half, k: 2, asShot)
        #expect(counting.asked.count == 1, "averaged down, not developed again")
        let own = try developed(counting.inner, half, k: 2, asShot)
        #expect(zip(averaged, own).allSatisfy { abs($0 - $1) <= 2e-3 * max(1, abs($1)) })
        // Another raw development is another development.
        _ = try developed(kept, part, k: 1, RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: 6000, tint: 5)))
        #expect(counting.asked.count == 2)
        kept.letGo()
        #expect(kept.keptBytes == 0)
    }

    @Test func aDevelopmentKeptOnDiskIsReadBackRatherThanDevelopedAgain() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "developments-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DevelopmentStore(folder: folder, version: "build 1")
        let asShot = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        let whole = PixelRect(x: 0, y: 0, width: 300, height: 200)
        let first = Counting()
        let developedFirst = try developed(KeptDevelopments(first, identity: "photo.dng", store: store), whole, k: 1, asShot)
        #expect(first.asked.count == 1)
        store.settle()

        // Opened again: read from disk, exactly as developed.
        let again = Counting()
        #expect(try developed(KeptDevelopments(again, identity: "photo.dng", store: store), whole, k: 1, asShot) == developedFirst)
        #expect(again.asked.isEmpty, "read back, not developed")

        // Another file, other settings or another build: developed.
        let other = Counting()
        _ = try developed(KeptDevelopments(other, identity: "other.dng", store: store), whole, k: 1, asShot)
        _ = try developed(KeptDevelopments(other, identity: "photo.dng", store: store), whole, k: 1, RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: 6000, tint: 5)))
        #expect(other.asked.count == 2)
        let newBuild = Counting()
        _ = try developed(KeptDevelopments(newBuild, identity: "photo.dng", store: DevelopmentStore(folder: folder, version: "build 2")), whole, k: 1, asShot)
        #expect(newBuild.asked.count == 1)
    }

    @Test func aDiscardedRecordingCannotSupplyAnotherRender() throws {
        let counting = Counting()
        let kept = KeptDevelopments(counting)
        let asShot = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        var abandoned = Commands()
        let first = try #require(try kept.whole(scale: 1, settings: asShot, gpu: gpu, commands: &abandoned))
        let same = try #require(try kept.whole(scale: 1, settings: asShot, gpu: gpu, commands: &abandoned))
        #expect(first === same)
        #expect(kept.keptBytes == 0)
        // Another recording can finish before the first or the first may never run.
        let part = PixelRect(x: 10, y: 20, width: 50, height: 40)
        let actual = try developed(kept, part, k: 1, asShot)
        let reference = try developed(counting.inner, part, k: 1, asShot)
        #expect(actual.elementsEqual(reference))
        #expect(counting.asked.count == 2)
        _ = try developed(kept, part, k: 1, asShot)
        #expect(counting.asked.count == 2)
    }

    @Test func anAppendedRecordingPublishesOnceAndRespectsEviction() throws {
        let counting = Counting()
        let kept = KeptDevelopments(counting)
        let asShot = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        var first = Commands()
        let image = try #require(try kept.whole(scale: 1, settings: asShot, gpu: gpu, commands: &first))
        var joined = Commands()
        joined.append(first)
        let shared = try #require(try kept.whole(scale: 1, settings: asShot, gpu: gpu, commands: &joined))
        #expect(shared === image)
        #expect(counting.asked.count == 1)
        try gpu.run(joined)
        #expect(kept.keptBytes == 300 * 200 * 8)
        try gpu.run(joined)
        #expect(kept.keptBytes == 300 * 200 * 8)
        kept.letGo()
        try gpu.run(joined)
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

    @Test func aRenderReadsAKeptDevelopmentInPlaceAndDrawsTheSame() throws {
        let renderer = try Renderer(gpu: gpu)
        var state = EditingState()
        try state.set(["Exposure2012": 0.4, "Clarity2012": 25, "Dehaze": 10, "Sharpness": 30, "HalationAmount": 30, "PostCropVignetteAmount": -15])
        state.crop.angle = 2
        state.crop.width = 0.9
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 3.0 / 2.0)
        // Large enough for a first pass and regions.
        let plain = PatternSource(width: 2600, height: 1734)
        let kept = KeptDevelopments(PatternSource(width: 2600, height: 1734))
        let zoom = FrameRegion(x: 0.2, y: 0.3, width: 0.25, height: 0.25)
        for (maxEdge, region) in [(600.0, nil), (0, zoom)] as [(Double, FrameRegion?)] {
            let expected = try renderer.picture(plan, source: plain, maxEdge: maxEdge, region: region)
            for _ in 0..<2 {
                let drawn = try renderer.picture(plan, source: kept, maxEdge: maxEdge, region: region)
                #expect(drawn.pixels == expected.pixels, "\(maxEdge) \(String(describing: region))")
            }
        }
        #expect(kept.keptBytes > 0)
        var tiles = Data()
        var keptTiles = Data()
        try renderer.renderTiles(plan, source: plain, tile: 700) { _, pixels in tiles += pixels }
        try renderer.renderTiles(plan, source: kept, tile: 700) { _, pixels in keptTiles += pixels }
        #expect(keptTiles == tiles)
    }

    /// A picture in memory is read where it was uploaded at full size, and draws the same.
    @Test func aPictureIsReadInPlaceAtFullSize() throws {
        let renderer = try Renderer(gpu: gpu)
        var state = EditingState()
        try state.set(["Exposure2012": 0.3, "Clarity2012": 30, "Sharpness": 40, "PostCropVignetteAmount": -20])
        state.crop.angle = -3
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 4.0 / 3.0)
        let image = ImageSource(chart(width: 320, height: 240, seed: 3))
        try image.prepare(gpu: gpu)
        var commands = Commands()
        #expect(try image.whole(scale: 1, settings: plan.raw, gpu: gpu, commands: &commands) != nil)
        #expect(try image.whole(scale: 0.5, settings: plan.raw, gpu: gpu, commands: &commands) == nil)
        for maxEdge in [0.0, 150] {
            let inPlace = try renderer.picture(plan, source: image, maxEdge: maxEdge)
            let copied = try renderer.picture(plan, source: Copying(image), maxEdge: maxEdge)
            #expect(inPlace.pixels == copied.pixels, "at \(maxEdge)")
        }
    }

    /// Only scales of 1 / k develop, at ⌈width / k⌉ × ⌈height / k⌉; anything else is refused, not a crash.
    @Test func onlyScalesOfOneOverKDevelop() throws {
        let source = PatternSource(width: 301, height: 200)
        #expect(try source.developedSize(at: 1).size == PixelRect(x: 0, y: 0, width: 301, height: 200))
        let quarter = try source.developedSize(at: 0.25)
        #expect(quarter.k == 4 && quarter.size == PixelRect(x: 0, y: 0, width: 76, height: 50))
        for scale in [0, -1, .nan, .infinity, 1e-300, 3, 0.3, 1.5] as [Double] {
            #expect(throws: GPUError.self, "\(scale)") { _ = try source.developedSize(at: scale) }
        }
        #expect(throws: GPUError.self) { _ = try source.developedSize(of: PixelRect(x: 70, y: 0, width: 7, height: 1), at: 0.25) }
        #expect(throws: GPUError.self) { _ = try source.developedSize(of: PixelRect(x: 0, y: 0, width: 0, height: 1), at: 1) }
        let texture = try gpu.texture(width: 8, height: 8, format: .rgba16Float)
        var commands = Commands()
        let kept = KeptDevelopments(source)
        #expect(throws: GPUError.self) {
            try kept.develop(PixelRect(x: 0, y: 0, width: 8, height: 8), scale: 0.3, settings: RenderPlan.RawDevelopment(whiteBalance: .asShot), gpu: gpu, into: texture, at: (0, 0), commands: &commands)
        }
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

import Foundation
@testable import OscuruCore
import Testing

@testable import OscuruGPU

/// The textures renders have finished with, kept for later renders (`TexturePool`).
@Suite(.serialized) struct TexturePoolTests {
    let gpu: GPU

    init() throws {
        gpu = try GPU.shared()
    }

    /// A photo uploaded into each development from the processor, as a decoder working there would:
    /// what it writes lands ahead of the work recorded with it, so it must land in a texture no
    /// recorded work still reads.
    final class Uploading: SceneSource, @unchecked Sendable {
        let image: ReferenceImage
        private let lock = NSLock()
        private var averaged: [Int: ReferenceImage] = [:]
        init(_ image: ReferenceImage) { self.image = image }
        var width: Int { image.width }
        var height: Int { image.height }
        var lens: RenderPlan.WarpRectilinear? { nil }

        func prepare(gpu: GPU) throws {}

        func develop(
            _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
            commands: inout Commands
        ) throws {
            let k = try developedSize(of: region, at: scale).k
            let blocks = lock.withLock { () -> ReferenceImage in
                if let made = averaged[k] { return made }
                let made = k == 1 ? image : ReferenceRenderer.blockAverage(image, k)
                averaged[k] = made
                return made
            }
            var halves = [UInt16](repeating: Half.bits(1), count: region.width * region.height * 4)
            for y in 0..<region.height {
                for x in 0..<region.width {
                    let from = ((region.y + y) * blocks.width + region.x + x) * 3
                    for channel in 0..<3 { halves[(y * region.width + x) * 4 + channel] = Half.bits(blocks.pixels[from + channel]) }
                }
            }
            try halves.withUnsafeBytes { bytes in
                try gpu.write(bytes, rowBytes: region.width * 8, to: texture, region: PixelRect(x: origin.x, y: origin.y, width: region.width, height: region.height))
            }
        }
    }

    /// A shot whose frame areas' merges are uploaded too (`WaysSource`, uploading).
    final class UploadingWays: SceneSource, @unchecked Sendable {
        let base: Uploading
        let ways: [(way: FrameMerge.Way, source: Uploading)]
        init(_ developed: ReferenceImage, plan: RenderPlan, areas: [ReferenceImage]) {
            base = Uploading(developed)
            ways = zip(plan.areas.map(\.way), areas).map { ($0, Uploading($1)) }
        }
        var width: Int { base.width }
        var height: Int { base.height }
        var lens: RenderPlan.WarpRectilinear? { nil }

        func prepare(gpu: GPU) throws {}

        func develop(
            _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
            commands: inout Commands
        ) throws {
            let source = settings.frames.flatMap { frames in ways.first { $0.way == frames.way }?.source } ?? base
            try source.develop(region, scale: scale, settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
        }
    }

    /// Light and colour, detail, halation, a straightened crop, a vignette, and a gradient snapped
    /// to the photo's edges: work on both tiers, and masks.
    func edit(texture: Double = 0) throws -> RenderPlan {
        var state = EditingState()
        try state.set(
            ["Exposure2012": 0.4, "Clarity2012": 25, "Dehaze": 10, "Sharpness": 30, "HalationAmount": 30, "PostCropVignetteAmount": -15, "Texture": .number(texture)])
        state.crop.angle = 2
        state.crop.width = 0.9
        let sky: JSONValue = ["area": ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.6]], "refine": 0.5]
        try state.setLocal(name: "sky", settings: ["mask": sky, "settings": ["LocalExposure2012": -0.4]])
        return RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 4.0 / 3.0)
    }

    /// The next render of a picture makes no textures: it draws in the ones the last one left, and
    /// draws the same. Another photo of the same size, uploaded into a texture an earlier render
    /// drew in, draws as it does on a renderer of its own.
    @Test func laterRendersDrawInTheTexturesEarlierOnesLeft() throws {
        let renderer = try Renderer(gpu: gpu)
        let plan = try edit()
        let one = Uploading(chart(width: 400, height: 300, seed: 1))
        let (first, made) = try gpu.profiled(kernels: false) { try renderer.picture(plan, source: one, maxEdge: 0) }
        #expect(made.phases.textures > 10)
        #expect(renderer.keptBytes > 0, "what it drew in is kept")
        let (again, reused) = try gpu.profiled(kernels: false) { try renderer.picture(plan, source: one, maxEdge: 0) }
        #expect(again.pixels == first.pixels)
        #expect(reused.phases.textures == 0, "nothing new made")

        let other = Uploading(chart(width: 400, height: 300, seed: 2))
        let expected = try Renderer(gpu: gpu).picture(plan, source: other, maxEdge: 0)
        #expect(expected.pixels != first.pixels)
        #expect(try renderer.picture(plan, source: other, maxEdge: 0).pixels == expected.pixels)
        renderer.letGo()
        #expect(renderer.keptBytes == 0)
    }

    /// The same for frames large enough for a first pass and regions (a coarse tier of 256 pixels
    /// here, so past 512), their tiles, and a mask shown: each draws what a renderer with nothing
    /// kept draws, in whatever order they come.
    @Test func everyKindOfRenderDrawsTheSameFromKeptTextures() throws {
        var plan = try edit(texture: 20)
        plan.proxyEdge = 256
        let photo = Uploading(chart(width: 1200, height: 900, seed: 3))
        let renderer = try Renderer(gpu: gpu)
        let zoom = FrameRegion(x: 0.2, y: 0.3, width: 0.25, height: 0.25)
        func tiles(_ renderer: Renderer) throws -> Data {
            var data = Data()
            try renderer.renderTiles(plan, source: photo, tile: 300) { _, pixels in data += pixels }
            return data
        }
        for _ in 0..<2 {
            for (maxEdge, region) in [(400.0, nil), (0, zoom), (800, nil)] as [(Double, FrameRegion?)] {
                let expected = try Renderer(gpu: gpu).picture(plan, source: photo, maxEdge: maxEdge, region: region)
                #expect(try renderer.picture(plan, source: photo, maxEdge: maxEdge, region: region).pixels == expected.pixels, "\(maxEdge)")
            }
            let shown = try Renderer(gpu: gpu).picture(plan, source: photo, maxEdge: 700, region: zoom, showing: 0)
            let kept = try renderer.picture(plan, source: photo, maxEdge: 700, region: zoom, showing: 0)
            #expect(kept.pixels == shown.pixels && kept.coverage == shown.coverage)
            #expect(try tiles(renderer) == tiles(try Renderer(gpu: gpu)))
        }
    }

    @Test func completedTilesRecycleUploadsBeforeTheFrameEnds() throws {
        let renderer = try Renderer(gpu: gpu)
        let photo = Uploading(chart(width: 384, height: 128, seed: 42))
        let plan = OscuruGPUTests.plan([], proxyEdge: 32)
        var delivered = 0
        let (_, profile) = try gpu.profiled(kernels: false) {
            try renderer.renderTiles(plan, source: photo, size: (384, 128), tile: 32) { _, _ in
                delivered += 1
                #expect(renderer.keptBytes > 0)
            }
        }
        #expect(delivered == 48)
        // Even fresh uploads can use a previous tile's texture after submission.
        #expect(profile.phases.textures < delivered)
    }

    /// Frame areas of one size, each uploaded while the work copying the one before is still only
    /// recorded, land in textures of their own, with textures kept or not.
    @Test func uploadedFrameAreasLandInTexturesOfTheirOwn() throws {
        var plan = OscuruGPUTests.plan(
            [.exposure(RenderPlan.Exposure(gain: 1.2))], masks: [Mask(area: MaskArea(type: "linear")), Mask(area: MaskArea(type: "radial"))])
        plan.raw.frames = FrameMerge(way: .single(1))
        plan.areas = [RenderPlan.FrameArea(mask: 0, way: .single(2)), RenderPlan.FrameArea(mask: 1, way: .single(3))]
        let developed = chart(width: 240, height: 180, seed: 5)
        let areas = [chart(width: 240, height: 180, seed: 6), chart(width: 240, height: 180, seed: 7)]
        let expected = try Renderer(gpu: gpu).picture(plan, source: WaysSource(developed, plan: plan, areas: areas), maxEdge: 0)
        let renderer = try Renderer(gpu: gpu)
        let uploading = UploadingWays(developed, plan: plan, areas: areas)
        for _ in 0..<2 {
            #expect(try renderer.picture(plan, source: uploading, maxEdge: 0).pixels == expected.pixels)
        }
    }

    /// Renders on other threads at once each take their own textures.
    @Test func rendersAtOnceTakeTexturesOfTheirOwn() throws {
        let renderer = try Renderer(gpu: gpu)
        let plan = try edit()
        let photos = (0..<4).map { Uploading(chart(width: 320, height: 240, seed: UInt32(10 + $0))) }
        let expected = try photos.map { try Renderer(gpu: gpu).picture(plan, source: $0, maxEdge: 0).pixels }
        let drawn = Drawn(count: photos.count * 3)
        DispatchQueue.concurrentPerform(iterations: photos.count * 3) { index in
            drawn.set(index, try? renderer.picture(plan, source: photos[index % photos.count], maxEdge: 0).pixels)
        }
        for index in 0..<(photos.count * 3) {
            #expect(drawn.all[index] == expected[index % photos.count], "render \(index)")
        }
    }

    /// A clock that moves only when told, running the looks arranged on it as their time comes.
    final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var time = 0.0
        private var looks: [(at: Double, look: @Sendable () -> Void)] = []

        var now: Double { lock.withLock { time } }
        /// Whether any look is still arranged.
        var looking: Bool { lock.withLock { !looks.isEmpty } }

        func later(_ delay: Double, _ look: @escaping @Sendable () -> Void) {
            lock.withLock { looks.append((time + delay, look)) }
        }

        /// Moves on by `seconds`, running each look that comes due on the way, the earliest first,
        /// at its own time (unless `looking` is false: they wait for a later move).
        func move(by seconds: Double, looking: Bool = true) {
            let end = lock.withLock { time + seconds }
            while looking {
                let due = lock.withLock { () -> (@Sendable () -> Void)? in
                    guard let index = looks.indices.min(by: { looks[$0].at < looks[$1].at }), looks[index].at <= end else { return nil }
                    let (at, look) = looks.remove(at: index)
                    time = Swift.max(time, at)
                    return look
                }
                guard let due else { break }
                due()
            }
            lock.withLock { time = end }
        }
    }

    final class Drawn: @unchecked Sendable {
        private let lock = NSLock()
        private var pictures: [Data?]
        init(count: Int) { pictures = Array(repeating: nil, count: count) }
        func set(_ index: Int, _ picture: Data?) { lock.withLock { pictures[index] = picture } }
        var all: [Data?] { lock.withLock { pictures } }
    }

    @Test func itKeepsWithinItsBudgetAndLetsGoOfWhatGoesUnused() throws {
        let made = try (0..<4).map { _ in try gpu.texture(width: 16, height: 16, format: .rgba32Float, label: "kept") }
        let bytes = made[0].bytes
        // On a clock the test moves, so nothing waits on a busy machine.
        let clock = ManualClock()
        let pool = TexturePool(budget: 3 * bytes, keptFor: 0.2, clock: { clock.now }, later: clock.later)
        pool.give([made[0]])
        pool.give([made[1]])
        pool.give([made[2], made[3]])
        #expect(pool.count == 3 && pool.idleBytes == 3 * bytes, "the longest unused went")
        let key = Transients.Key(made[0])
        let taken = (0..<4).map { _ in pool.take(key) }
        #expect(taken[3] == nil && pool.idleBytes == 0)
        #expect(Set(taken.compactMap { $0.map(ObjectIdentifier.init) }) == Set(made[1...].map(ObjectIdentifier.init)))
        #expect(pool.take(Transients.Key(width: 16, height: 16, layers: 1, isArray: false, format: .r32Float)) == nil, "only its own size and format")

        // Unused for too long: gone when more comes (the look for it held back), and on its own
        // when nothing does.
        pool.give([made[1]])
        clock.move(by: 0.3, looking: false)
        pool.give([made[2]])
        #expect(pool.take(key).map(ObjectIdentifier.init) != ObjectIdentifier(made[1]), "the one unused too long went")
        pool.give([made[2]])
        clock.move(by: 0.15)
        #expect(pool.count == 1, "not yet unused for long enough")
        clock.move(by: 0.1)
        #expect(pool.count == 0 && pool.idleBytes == 0)
        #expect(!clock.looking, "no look left once none is kept")

        pool.give([made[3]])
        pool.empty()
        #expect(pool.count == 0 && pool.idleBytes == 0)
        // Larger than all it may keep: not kept.
        pool.give([try gpu.texture(width: 64, height: 64, format: .rgba32Float, label: "too large")])
        #expect(pool.count == 0)
    }
}

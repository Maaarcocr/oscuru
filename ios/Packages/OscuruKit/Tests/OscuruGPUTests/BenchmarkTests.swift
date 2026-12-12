import Foundation
@testable import OscuruCore
import Testing

@testable import OscuruGPU

/// The speed test's own workings, on small pictures (Linux's software Vulkan is no place to time
/// anything): every case runs, profiles and reports. OSCURU_BENCHMARK=1 runs the real sizes and
/// prints the report.
@Suite(.serialized) struct BenchmarkTests {
    let gpu: GPU
    let renderer: Renderer

    init() throws {
        gpu = try GPU.shared()
        renderer = try Renderer(gpu: gpu)
    }

    @Test func theMadeUpPhotoIsAPhoto() throws {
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

    /// The round trips read back a picture of their size, taking turns with the other side.
    @Test func roundTripsReadBackTheirPictures() throws {
        let benchmark = Benchmark(gpu: gpu)
        benchmark.runs = 2
        benchmark.minimumRuns = 2
        benchmark.warmUps = 1
        var asked: [String] = []
        benchmark.addRoundTrips(sizes: [(1, 1), (64, 48)]) { width, height in
            { asked.append("\(width) × \(height)") }
        }
        let results = benchmark.run()
        #expect(results.map(\.name) == ["One pixel read back", "A picture of 64 × 48 read back (8-bit)"])
        for result in results {
            #expect(result.failure == nil, "\(result.name): \(result.failure ?? "")")
            #expect(result.seconds.count == 2 && result.apple?.count == 2, "\(result.name)")
            #expect(result.kernels.isEmpty && (result.phases?.submissions ?? 0) == 1, "\(result.name): one submission, no kernel")
        }
        #expect(asked == Array(repeating: "1 × 1", count: 3) + Array(repeating: "64 × 48", count: 3), "warmed up once, then each run")
    }

    @Test func everyCaseRunsAndIsProfiled() throws {
        let benchmark = Benchmark(gpu: gpu)
        benchmark.runs = 1
        benchmark.minimumRuns = 1
        benchmark.warmUps = 0
        var scenes = Benchmark.scenes(sensor: (480, 360), large: (720, 540))
        // Exports of these sizes come as one tile; one at least must come in several.
        scenes.append(Benchmark.Scene(name: "Export in tiles", width: 2200, height: 240, edited: true, maxEdge: 0, export: true))
        var compared = 0
        benchmark.addRenderer(renderer, scenes: scenes) { scene, plan in
            #expect(plan.renderSize(sourceWidth: scene.width, sourceHeight: scene.height, maxEdge: scene.maxEdge).width > 0)
            return { compared += 1 }
        }
        var started: [String] = []
        let results = benchmark.run { _, name in started.append(name) }
        #expect(results.count == scenes.count + 1)
        #expect(started == benchmark.cases.map(\.name))
        for result in results {
            #expect(result.failure == nil, "\(result.name): \(result.failure ?? "")")
            #expect(result.seconds.count >= 1, "\(result.name)")
        }
        for result in results.dropLast() {
            #expect(result.apple?.count == result.seconds.count, "\(result.name): the other side ran as often")
            #expect((result.mostMemory ?? 0) > 0, "\(result.name)")
            #expect((result.phases?.submissions ?? 0) >= 1, "\(result.name)")
            if gpu.hasTimestamps {
                #expect(!result.kernels.isEmpty, "\(result.name)")
                #expect((result.gpuSeconds ?? 0) > 0, "\(result.name)")
                #expect(result.kernels.contains { $0.kernel.hasPrefix("render") }, "\(result.name): the fused kernel ran")
            }
        }
        #expect(compared > 0)
        let report = Benchmark.report(results, title: "Speed test")
        #expect(report.contains("Conversation card (1400 px), edited"))
        #expect(Benchmark.markdown(results, title: "Speed test").contains("| Renderer: Export in tiles |"))
        if ProcessInfo.processInfo.environment["OSCURU_BENCHMARK"] == "1" { print(report) }
    }

    @Test func profilingTimesEveryKernelAndChangesNothing() throws {
        var state = EditingState()
        try state.set(["Exposure2012": 0.3, "Clarity2012": 30, "Sharpness": 40, "PostCropVignetteAmount": -20])
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 4.0 / 3.0)
        let source = PatternSource(width: 400, height: 300)
        let plain = try renderer.picture(plan, source: source, maxEdge: 0)
        var dispatches = 0
        for byClock in [false, true] {
            let (picture, profile) = try gpu.profiled(byProcessorClock: byClock) { try renderer.picture(plan, source: source, maxEdge: 0) }
            #expect(picture.pixels == plain.pixels, "profiled the same")
            #expect(profile.byProcessorClock == (byClock || !gpu.hasTimestamps))
            guard profile.byProcessorClock || gpu.hasTimestamps else { continue }
            #expect(profile.kernels.contains { $0.kernel.hasPrefix("render") }, "the fused kernel ran")
            #expect((profile.gpuSeconds ?? 0) > 0)
            let runs = profile.kernels.reduce(0) { $0 + $1.runs }
            if profile.byProcessorClock {
                // Each kernel (and copy and read) submitted alone.
                #expect(profile.submissions >= runs + 1)
            } else {
                #expect(profile.submissions == 1)
            }
            if dispatches > 0 { #expect(runs == dispatches, "both ways time every kernel") }
            dispatches = runs
        }
        // Without kernels, the work runs as it does unprofiled: one submission, nothing timed.
        let (picture, profile) = try gpu.profiled(kernels: false) { try renderer.picture(plan, source: source, maxEdge: 0) }
        #expect(picture.pixels == plain.pixels)
        #expect(profile.submissions == 1 && profile.kernels.isEmpty && profile.gpuSeconds == nil && !profile.byProcessorClock)
        #expect(profile.phases.recording > 0 && profile.phases.waiting > 0 && profile.phases.readingBack > 0)
        #expect(profile.phases.buffers > 0, "the plan's")
    }

    /// Only the work `profiled` runs is profiled: what another thread gives the device meanwhile
    /// (another photo drawing while the speed test runs) is neither counted nor timed, and runs as
    /// it would.
    @Test func profilingLeavesOtherThreadsWorkAlone() throws {
        var state = EditingState()
        try state.set(["Exposure2012": 0.3, "Clarity2012": 30])
        let plan = RenderPlan(state: state, defaults: PhotoDefaults(), aspect: 4.0 / 3.0)
        let source = PatternSource(width: 320, height: 240)
        let renderer = self.renderer
        let plain = try renderer.picture(plan, source: source, maxEdge: 0)
        func counts(_ profile: GPUProfile) -> [String: Int] {
            Dictionary(uniqueKeysWithValues: profile.kernels.map { ($0.kernel, $0.runs) })
        }
        for (kernels, byClock) in [(false, false), (true, false), (true, true)] {
            let alone = try gpu.profiled(kernels: kernels, byProcessorClock: byClock) { try renderer.picture(plan, source: source, maxEdge: 0) }.profile
            let others = Drawn()
            let (picture, busy) = try gpu.profiled(kernels: kernels, byProcessorClock: byClock) {
                // Another thread draws twice while this work draws once.
                let group = DispatchGroup()
                DispatchQueue.global().async(group: group) {
                    for _ in 0..<2 { others.add(try? renderer.picture(plan, source: source, maxEdge: 0)) }
                }
                let picture = try renderer.picture(plan, source: source, maxEdge: 0)
                group.wait()
                return picture
            }
            #expect(picture.pixels == plain.pixels)
            #expect(others.all.count == 2 && others.all.allSatisfy { $0?.pixels == plain.pixels }, "the other thread's pictures are as unprofiled")
            #expect(busy.submissions == alone.submissions, "kernels \(kernels), by clock \(byClock)")
            #expect(counts(busy) == counts(alone), "kernels \(kernels), by clock \(byClock)")
        }
    }

    /// Pictures another thread drew.
    final class Drawn: @unchecked Sendable {
        private let lock = NSLock()
        private var pictures: [RenderedPicture?] = []
        func add(_ picture: RenderedPicture?) { lock.withLock { pictures.append(picture) } }
        var all: [RenderedPicture?] { lock.withLock { pictures } }
    }

    /// Each side's runs come together, with `between` between the two sides (told which went
    /// first), and Apple's side goes first in every other case.
    @Test func eachSideRunsOnItsOwn() throws {
        final class Log: @unchecked Sendable { var runs = "" }
        let log = Log()
        let benchmark = Benchmark(gpu: gpu)
        benchmark.runs = 2
        benchmark.minimumRuns = 2
        benchmark.warmUps = 1
        benchmark.between = { first in log.runs += first == .ours ? "|o" : "|a" }
        for name in ["first", "second", "ours alone"] {
            benchmark.add(
                Benchmark.Case(group: "Test", name: name, ours: { { log.runs += "o" } }, apple: name == "ours alone" ? nil : { { log.runs += "a" } }))
        }
        let results = benchmark.run()
        // Ours: warmed up once, timed twice, profiled twice; Apple's: warmed up once, timed twice.
        #expect(log.runs == "ooooo|oaaa" + "aaa|aooooo" + "ooooo")
        #expect(results.map { $0.seconds.count } == [2, 2, 2])
        #expect(results.map { $0.apple?.count } == [2, 2, nil])
    }

    @Test func theReportIncludesWhatTheComparisonSupports() {
        let benchmark = Benchmark(gpu: gpu)
        var support: String?
        benchmark.add(Benchmark.Case(group: "Test", name: "RAW", appleNote: { support }, ours: { {} }, apple: {
            support = "colour only"
            return {}
        }))
        let results = benchmark.run()
        #expect(Benchmark.report(results, title: "Test").contains("colour only"))
        #expect(Benchmark.markdown(results, title: "Test").contains("colour only"))
    }

    @Test func aFailingSideIsReportedAndTheOtherStillRuns() throws {
        struct Broken: Error {}
        let benchmark = Benchmark(gpu: gpu)
        benchmark.runs = 2
        benchmark.add(Benchmark.Case(group: "Test", name: "broken", ours: { throw Broken() }, apple: { { } }))
        let result = try #require(benchmark.run().first)
        #expect(result.failure?.contains("Broken") == true)
        #expect(result.seconds.isEmpty)
        #expect(result.apple?.count == 2)
    }

    /// An interruption on the phone is different from a broken case. It must prevent even
    /// the next warm-up, profiling sample or preparation from running, on either side.
    @Test func anInterruptionStopsAllRemainingWork() throws {
        struct Interrupted: Error {}
        let benchmark = Benchmark(gpu: gpu)
        benchmark.warmUps = 1
        benchmark.runs = 1
        var calls: [String] = []
        func prepare(_ side: String) -> () -> Void {
            calls.append("make \(side)")
            return { calls.append(side) }
        }
        for name in ["first", "second"] {
            benchmark.add(Benchmark.Case(group: "Test", name: name, preparationBytes: 123, ours: { prepare("o") }, apple: { prepare("a") }))
        }
        let expected = ["make o", "o", "o", "o", "o", "make a", "a", "a", "make a", "a", "a", "make o", "o", "o", "o", "o"]
        for stop in expected.indices {
            calls = []
            benchmark.check = { bytes in
                #expect(bytes == (expected[calls.count].hasPrefix("make") ? 123 : 0))
                if calls.count == stop { throw Interrupted() }
            }
            let results = benchmark.run()
            #expect(benchmark.interruption is Interrupted)
            #expect(results.count == (stop < 8 ? 1 : 2))
            #expect(calls == Array(expected.prefix(stop)))
        }
        calls = []
        benchmark.check = nil
        #expect(benchmark.run().allSatisfy { $0.failure == nil })
        #expect(benchmark.interruption == nil)
        #expect(calls == expected)
    }

    @Test func quantilesFallBetweenTheNearestValues() {
        #expect(Benchmark.median([3, 1, 2]) == 2)
        #expect(Benchmark.median([4, 1, 2, 3]) == 2.5)
        #expect(Benchmark.quantile([1, 2, 3, 4, 5, 6, 7, 8, 9, 10], 0.9) == 9.1)
        #expect(Benchmark.median([]) == nil)
    }

    /// The real sizes, timed: only when asked (OSCURU_BENCHMARK=1), on a device worth timing. On
    /// CI the table goes into the run's summary too.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OSCURU_BENCHMARK"] == "1")) func realSizes() throws {
        let benchmark = Benchmark(gpu: gpu)
        benchmark.addRenderer(renderer, scenes: Benchmark.scenes())
        let results = benchmark.run { index, name in print("[\(index + 1)/\(benchmark.cases.count)] \(name)") }
        let title = "Oscuru's renderer on \(gpu.name) (\(gpu.backend))"
        print(Benchmark.report(results, title: title))
        if let summary = ProcessInfo.processInfo.environment["GITHUB_STEP_SUMMARY"], let file = FileHandle(forWritingAtPath: summary) {
            file.seekToEndOfFile()
            file.write(Data((Benchmark.markdown(results, title: title) + "\n").utf8))
            try file.close()
        }
        for result in results { #expect(result.failure == nil, "\(result.name): \(result.failure ?? "")") }
    }
}

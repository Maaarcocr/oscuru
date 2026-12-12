import Foundation
import OscuruCore

/// Times what the app asks of the renderer on the device it runs on, against Apple's library doing
/// the same work where there is one to compare with: how long each case takes (the median and the
/// slowest tenth of several runs), each kernel's time on the graphics processor, and the most
/// graphics memory it held. The same cases run on a phone (Settings → Diagnostics), on the CI Macs
/// and on Linux, so their numbers compare. Other parts add cases of their own (`add`).
public final class Benchmark: @unchecked Sendable {
    /// One thing to time. Each side readies its work untimed and returns it; the work is then run
    /// a few times, one side's runs after the other's (`measure`).
    public struct Case {
        public var group: String
        public var name: String
        /// Space to check before preparing either side, in addition to the app's headroom.
        var preparationBytes: Int
        /// Oscuru's way.
        public var ours: () throws -> () throws -> Void
        /// The same work done by Apple's library, when there is one to compare with.
        public var apple: (() throws -> () throws -> Void)?
        /// Details discovered while preparing Apple's side, collected outside the timed work.
        var appleNote: (() -> String?)?

        public init(
            group: String, name: String, preparationBytes: Int = 0, appleNote: (() -> String?)? = nil,
            ours: @escaping () throws -> () throws -> Void, apple: (() throws -> () throws -> Void)? = nil
        ) {
            self.group = group
            self.name = name
            self.preparationBytes = preparationBytes
            self.appleNote = appleNote
            self.ours = ours
            self.apple = apple
        }
    }

    /// What a case measured. Times are in seconds.
    public struct Result: Sendable, Codable, Equatable {
        public var group: String
        public var name: String
        public var seconds: [Double] = []
        /// One run's time on the graphics processor, kernel by kernel (`GPUProfile`); nil when the
        /// device takes no timestamps.
        public var gpuSeconds: Double?
        /// Where one run's time went on the processor, call by call to the device, as it runs
        /// unprofiled (`GPUProfile.Phases`).
        public var phases: GPUProfile.Phases?
        /// One run's kernels, the longest first.
        public var kernels: [GPUProfile.KernelTime] = []
        /// Whether the kernels were timed by the processor's clock, each submitted alone, as on a
        /// device that takes no timestamps (`GPUProfile.byProcessorClock`).
        public var kernelsByProcessorClock = false
        /// The most graphics memory the renderer held at once during the runs, in bytes.
        public var mostMemory: Int?
        /// Apple's library's times for the same work.
        public var apple: [Double]?
        public var appleNote: String?
        /// What went wrong, when a side could not run.
        public var failure: String?

        public var median: Double? { Benchmark.median(seconds) }
        public var p90: Double? { Benchmark.quantile(seconds, 0.9) }
        public var appleMedian: Double? { apple.flatMap(Benchmark.median) }
        /// How many times longer than Apple's library Oscuru takes (below 1: faster).
        public var ratio: Double? {
            guard let median, let appleMedian, appleMedian > 0 else { return nil }
            return median / appleMedian
        }
    }

    public let gpu: GPU
    public private(set) var cases: [Case] = []
    /// Timed runs of each side, at most, after `warmUps` untimed ones; past `budget` seconds a side
    /// stops at `minimumRuns`.
    public var runs = 7
    public var minimumRuns = 3
    public var warmUps = 1
    public var budget = 4.0
    /// The phone checks whether it can still draw before preparing a side and before each
    /// sample, outside the timer. A refusal stops the whole run, unlike an individual failure.
    package var check: ((Int) throws -> Void)?
    package private(set) var interruption: Error?
    /// Run between the two sides' runs of a case with the side that went first, to let go of
    /// what that side keeps (its textures, its caches): the other side then has the memory to
    /// itself, as in an app that draws with one of them.
    public var between: ((Side) -> Void)?

    /// A side of a case: Oscuru's renderer, or Apple's library doing the same work.
    public enum Side: Sendable {
        case ours
        case apple
    }

    public init(gpu: GPU) {
        self.gpu = gpu
    }

    public func add(_ benchmarkCase: Case) {
        cases.append(benchmarkCase)
    }

    /// Runs every case in order, telling `progress` which is next (its index and name). Apple's
    /// side goes first in every other case, so neither side always gets the cooler device.
    public func run(progress: (Int, String) -> Void = { _, _ in }) -> [Result] {
        interruption = nil
        var results: [Result] = []
        for (index, benchmarkCase) in cases.enumerated() {
            progress(index, benchmarkCase.name)
            results.append(measure(benchmarkCase, appleFirst: index % 2 == 1))
            if interruption != nil { break }
        }
        return results
    }

    /// An entire speed test runs in one dispatch block. Drain temporary Objective-C objects
    /// before the next sample so successive filter graphs and RAW decoders cannot pile up.
    private func sample<T>(_ bytes: Int = 0, _ work: () throws -> T) throws -> T {
        do {
            try check?(bytes)
        } catch {
            interruption = error
            throw error
        }
        #if canImport(ObjectiveC)
            return try autoreleasepool(invoking: work)
        #else
            return try work()
        #endif
    }

    /// Times a case: each side readied, run `warmUps` times untimed (kernels compiled, tables
    /// made, caches warm), then timed run after run on its own, and ours profiled. One side's runs
    /// come after the other's, with `between` in between: taking turns run by run slowed both on
    /// the CI Macs, each finding the other's memory and caches in its way (a zoom took 0.94 s
    /// beside Core Image's runs and 0.13 s on its own), and the app never draws with both.
    func measure(_ benchmarkCase: Case, appleFirst: Bool = false) -> Result {
        var result = Result(group: benchmarkCase.group, name: benchmarkCase.name)
        var failures: [String] = []
        // Up to `runs` timed runs of `work`, stopping at `minimumRuns` once past the budget.
        func timed(_ work: () throws -> Void) throws -> [Double] {
            var seconds: [Double] = []
            let started = Benchmark.now()
            for run in 0..<runs {
                if run >= minimumRuns, Benchmark.now() - started > budget { break }
                seconds.append(try sample { try Benchmark.time(work) })
            }
            return seconds
        }
        func measureOurs() {
            let work: () throws -> Void
            do {
                work = try sample(benchmarkCase.preparationBytes, benchmarkCase.ours)
                for _ in 0..<warmUps { try sample { try work() } }
                gpu.resetMostMemory()
                result.seconds = try timed(work)
                result.mostMemory = gpu.mostMemory
            } catch {
                failures.append("\(error)")
                return
            }
            do {
                let (_, profile) = try sample { try gpu.profiled { try work() } }
                result.gpuSeconds = profile.gpuSeconds
                result.kernels = profile.kernels
                result.kernelsByProcessorClock = profile.byProcessorClock
                // Kernels profiled run apart from each other, so where the time goes on the
                // processor is taken from a run as it goes unprofiled.
                result.phases = try sample { try gpu.profiled(kernels: false) { try work() }.profile.phases }
            } catch {
                failures.append("profiling: \(error)")
            }
        }
        func measureApple(_ make: () throws -> () throws -> Void) {
            do {
                let work = try sample(benchmarkCase.preparationBytes, make)
                for _ in 0..<warmUps { try sample { try work() } }
                result.apple = try timed(work)
            } catch {
                failures.append("Apple's: \(error)")
            }
        }
        guard let apple = benchmarkCase.apple else {
            measureOurs()
            result.failure = failures.isEmpty ? nil : failures.joined(separator: "; ")
            return result
        }
        if appleFirst {
            measureApple(apple)
            between?(.apple)
            if interruption == nil { measureOurs() }
        } else {
            measureOurs()
            between?(.ours)
            if interruption == nil { measureApple(apple) }
        }
        result.appleNote = benchmarkCase.appleNote?()
        result.failure = failures.isEmpty ? nil : failures.joined(separator: "; ")
        return result
    }

    // MARK: Numbers

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    static func time(_ work: () throws -> Void) throws -> Double {
        let start = now()
        try work()
        return now() - start
    }

    static func median(_ values: [Double]) -> Double? { quantile(values, 0.5) }

    /// The value below which `q` of them lie, between the two nearest when it falls between.
    static func quantile(_ values: [Double], _ q: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let at = q * Double(sorted.count - 1)
        let below = Int(at.rounded(.down))
        let above = Swift.min(below + 1, sorted.count - 1)
        return sorted[below] + (sorted[above] - sorted[below]) * (at - Double(below))
    }

    // MARK: Reports

    /// The results as plain text, for a log or a report: a line per case, then each case's
    /// slowest kernels.
    public static func report(_ results: [Result], title: String, apple: String = "Core Image") -> String {
        var text = "\(title)\n"
        var group = ""
        for result in results {
            if result.group != group {
                group = result.group
                text += "\n\(group)\n"
            }
            text += "  \(result.name): \(describe(result, apple: apple))\n"
            if let phases = result.phases { text += "    \(describe(phases, of: result.median))\n" }
            if let failure = result.failure { text += "    failed: \(failure)\n" }
        }
        let profiled = results.filter { !$0.kernels.isEmpty }
        if !profiled.isEmpty {
            text += "\nWhere the graphics processor's time goes (one run, each kernel in a pass of its own"
            text += profiled.contains { $0.kernelsByProcessorClock }
                ? "; this device takes no timestamps, so each kernel ran alone, timed by the processor's clock without what submitting it costs)\n"
                : ")\n"
            for result in profiled {
                let total = result.kernels.reduce(0) { $0 + $1.seconds }
                text += "  \(result.name): \(milliseconds(total)) in \(result.kernels.reduce(0) { $0 + $1.runs }) kernels\n"
                for kernel in result.kernels.prefix(8) {
                    text += "    \(milliseconds(kernel.seconds)) \(kernel.kernel) × \(kernel.runs)\n"
                }
            }
        }
        return text
    }

    /// The results as a Markdown table, for a CI run's summary.
    public static func markdown(_ results: [Result], title: String, apple: String = "Core Image") -> String {
        var text = "### \(title)\n\n| Case | Oscuru (median, slowest tenth) | \(apple) | Oscuru ÷ \(apple) | GPU time | Waiting for the GPU | Rest on the processor | Most graphics memory |\n|---|---|---|---|---|---|---|---|\n"
        for result in results {
            let ours = result.median.map { "\(milliseconds($0)) (\(milliseconds(result.p90 ?? $0)))" } ?? "failed"
            let theirs = (result.appleMedian.map(milliseconds) ?? "–") + (result.appleNote.map { " (\($0))" } ?? "")
            let ratio = result.ratio.map { String(format: "%.2f×", $0) } ?? "–"
            let gpu = result.gpuSeconds.map(milliseconds) ?? "–"
            let waiting = result.phases.map { milliseconds($0.waiting) } ?? "–"
            let rest = result.phases.flatMap { phases in result.median.map { milliseconds(Swift.max(0, $0 - phases.waiting)) } } ?? "–"
            let memory = result.mostMemory.map { String(format: "%.0f MB", Double($0) / 1e6) } ?? "–"
            text += "| \(result.group): \(result.name) | \(ours) | \(theirs) | \(ratio) | \(gpu) | \(waiting) | \(rest) | \(memory) |\n"
        }
        let failed = results.filter { $0.failure != nil }
        if !failed.isEmpty {
            text += "\n" + failed.map { "- \($0.name) failed: \($0.failure ?? "")" }.joined(separator: "\n") + "\n"
        }
        if results.contains(where: { $0.kernelsByProcessorClock }) {
            text += "\nThis device takes no timestamps: GPU time is each kernel run alone, timed by the processor's clock without what submitting it costs.\n"
        }
        return text
    }

    static func describe(_ result: Result, apple: String) -> String {
        var parts: [String] = []
        if let median = result.median {
            parts.append("\(milliseconds(median)) (slowest tenth \(milliseconds(result.p90 ?? median)), \(result.seconds.count) runs)")
        } else {
            parts.append("did not run")
        }
        if let theirs = result.appleMedian {
            let note = result.appleNote.map { " (\($0))" } ?? ""
            parts.append("\(apple) \(milliseconds(theirs))\(note)" + (result.ratio.map { String(format: ", %.2f× its time", $0) } ?? ""))
        }
        if let gpu = result.gpuSeconds { parts.append((result.kernelsByProcessorClock ? "kernels one at a time " : "GPU ") + milliseconds(gpu)) }
        if let memory = result.mostMemory { parts.append(String(format: "%.0f MB of graphics memory", Double(memory) / 1e6)) }
        return parts.joined(separator: "; ")
    }

    /// Where a run's time went on the processor, and what was left of `median` for the caller's own work.
    static func describe(_ phases: GPUProfile.Phases, of median: Double?) -> String {
        var parts = [
            "\(phases.textures) textures and \(phases.buffers) buffers made in \(milliseconds(phases.making))",
            String(format: "%.1f MB written in ", Double(phases.uploaded) / 1e6) + milliseconds(phases.uploading),
            "recording \(milliseconds(phases.recording))",
            "submitting \(milliseconds(phases.submitting))",
            "waiting for the GPU \(milliseconds(phases.waiting)) (\(phases.submissions) submissions)",
            "reading back \(milliseconds(phases.readingBack))",
        ]
        if let median { parts.append("the rest \(milliseconds(Swift.max(0, median - phases.seconds)))") }
        return "one run on the processor: " + parts.joined(separator: ", ")
    }

    static func milliseconds(_ seconds: Double) -> String {
        seconds >= 1 ? String(format: "%.2f s", seconds) : String(format: seconds >= 0.1 ? "%.0f ms" : "%.1f ms", seconds * 1000)
    }
}

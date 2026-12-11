import Foundation

/// Where the time goes in the work `GPU.profiled` runs: each kernel's time on the graphics
/// processor, from timestamps written around it, and the time spent recording work and waiting
/// for it. A device that takes no timestamps (a virtual machine's graphics processor) runs each
/// kernel alone instead, timed by the processor's clock (`byProcessorClock`): once, then several
/// times in one submission, so what submitting and waiting cost drops out.
///
/// Profiled work runs each kernel in a compute pass of its own, so kernels cannot overlap there:
/// its graphics-processor time is each kernel's own cost, and can add up to a little more than the
/// same work takes unprofiled.
public final class GPUProfile: @unchecked Sendable {
    /// One kernel's share: how many times it ran and its time on the graphics processor.
    public struct KernelTime: Sendable, Codable, Equatable {
        public var kernel: String
        public var runs: Int
        public var seconds: Double
    }

    /// Where the work's time went on the processor, call by call to the device: making textures
    /// and buffers, writing into them, recording work, submitting it, waiting for the graphics
    /// processor to finish it, and copying out what it read back. In seconds. The caller's own
    /// time between those calls (working out what to draw, say) is the rest of the work's time.
    public struct Phases: Sendable, Codable, Equatable {
        /// Textures and buffers made, and the time that took.
        public var textures = 0
        public var buffers = 0
        public var making = 0.0
        /// Bytes written into textures and buffers from the processor, and the time that took.
        public var uploaded = 0
        public var uploading = 0.0
        public var submissions = 0
        /// Encoding the work, up to handing it to the device.
        public var recording = 0.0
        /// Handing it over: the device's own preparation of the work (such as first clearing new textures).
        public var submitting = 0.0
        /// From then until the graphics processor has finished it.
        public var waiting = 0.0
        /// Copying out what the work read back.
        public var readingBack = 0.0

        public init() {}

        /// All of it together.
        public var seconds: Double { making + uploading + recording + submitting + waiting + readingBack }
    }

    private let lock = NSLock()
    private var times: [String: (runs: Int, seconds: Double)] = [:]
    private var spent = Phases()
    private var timed = true
    private var clocked = false
    private var kernelsWanted = true

    public init() {}

    /// Whether the kernels were timed by the processor's clock, one submission each, rather than by
    /// the graphics processor's timestamps.
    public var byProcessorClock: Bool { lock.withLock { clocked } }

    func clockedByProcessor() { lock.withLock { clocked = true } }

    /// Whether kernels are timed at all: a profile of how work is recorded and submitted alone
    /// leaves the work as it runs unprofiled.
    public var timesKernels: Bool { lock.withLock { kernelsWanted } }

    func timingNoKernels() {
        lock.withLock {
            kernelsWanted = false
            timed = false
        }
    }

    func add(kernel: String, seconds: Double) {
        lock.withLock {
            let known = times[kernel] ?? (0, 0)
            times[kernel] = (known.runs + 1, known.seconds + seconds)
        }
    }

    func add(recording: Double, submitting: Double, waiting: Double) {
        lock.withLock {
            spent.recording += recording
            spent.submitting += submitting
            spent.waiting += waiting
            spent.submissions += 1
        }
    }

    func add(making seconds: Double, texture: Bool) {
        lock.withLock {
            if texture { spent.textures += 1 } else { spent.buffers += 1 }
            spent.making += seconds
        }
    }

    func add(uploading bytes: Int, seconds: Double) {
        lock.withLock {
            spent.uploaded += bytes
            spent.uploading += seconds
        }
    }

    func add(readingBack seconds: Double) {
        lock.withLock { spent.readingBack += seconds }
    }

    /// Notes that some work ran without timestamps (the device has none, or it ran too many kernels).
    func missedTimestamps() { lock.withLock { timed = false } }

    /// Every kernel's time, the longest first.
    public var kernels: [KernelTime] {
        lock.withLock {
            times.map { KernelTime(kernel: $0.key, runs: $0.value.runs, seconds: $0.value.seconds) }
                .sorted { $0.seconds != $1.seconds ? $0.seconds > $1.seconds : $0.kernel < $1.kernel }
        }
    }

    /// The kernels' time on the graphics processor together, or nil when some work ran untimed.
    public var gpuSeconds: Double? {
        lock.withLock { timed && !times.isEmpty ? times.values.reduce(0) { $0 + $1.seconds } : (timed && spent.submissions > 0 ? 0 : nil) }
    }

    /// Where the time went on the processor (`Phases`).
    public var phases: Phases { lock.withLock { spent } }
    /// How many submissions the work took.
    public var submissions: Int { lock.withLock { spent.submissions } }
}

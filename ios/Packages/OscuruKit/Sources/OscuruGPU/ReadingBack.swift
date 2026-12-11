import CWebGPU
import Foundation

/// Buffers the processor reads pictures back from, kept from one run to the next instead of made
/// for each: a new one is memory set up for both processors, which on some devices costs more than
/// the copy into it. Past `most` buffers or `budget` bytes the longest unused go first; any unused
/// for `keptFor` seconds goes when another is taken or given back; `empty` lets go of all of them.
final class ReadableBuffers: @unchecked Sendable {
    let most: Int
    let budget: Int
    let keptFor: Double

    private let lock = NSLock()
    private var kept: [(buffer: Buffer, since: Double)] = []

    init(most: Int = 8, budget: Int = 64 << 20, keptFor: Double = 30) {
        self.most = most
        self.budget = budget
        self.keptFor = keptFor
    }

    /// The smallest kept buffer holding at least `bytes`, and at most twice as many, or nil.
    func take(bytes: Int) -> Buffer? {
        lock.withLock {
            trim(now: GPU.clock())
            let fitting = kept.indices.filter { kept[$0].buffer.size >= bytes && kept[$0].buffer.size <= 2 * Swift.max(bytes, 256) }
            guard let best = fitting.min(by: { kept[$0].buffer.size < kept[$1].buffer.size }) else { return nil }
            return kept.remove(at: best).buffer
        }
    }

    /// Keeps `buffer`, unmapped and unused, for later runs.
    func give(_ buffer: Buffer) {
        lock.withLock {
            kept.append((buffer, GPU.clock()))
            trim(now: GPU.clock())
        }
    }

    /// Lets go of every kept buffer.
    func empty() { lock.withLock { kept.removeAll() } }

    /// How many buffers are kept, and their bytes.
    var count: Int { lock.withLock { kept.count } }
    var bytes: Int { lock.withLock { kept.reduce(0) { $0 + $1.buffer.size } } }

    private func trim(now: Double) {
        kept.removeAll { now - $0.since > keptFor }
        while kept.count > most || kept.reduce(0, { $0 + $1.buffer.size }) > budget { kept.removeFirst() }
    }
}

extension GPU {
    /// Lets go of what the device keeps only to run faster (the buffers pictures are read back
    /// into): for when memory runs short.
    public func letGo() { readables.empty() }

    /// A buffer to copy `bytes` of pictures into and read back: a kept one, or a new one. Holding
    /// `lock` inside `checked`.
    func readable(bytes: Int) throws -> Buffer {
        if let buffer = readables.take(bytes: bytes) { return buffer }
        return try makeBuffer(bytes: bytes, usage: WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst, label: "readback")
    }
}

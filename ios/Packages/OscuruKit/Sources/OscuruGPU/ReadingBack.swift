import CWebGPU
import Foundation

/// How a run finishes: how the pictures it reads back reach the processor, and how it waits for
/// the device. The app's runs take the defaults; the speed test binds others (`GPU.$runWays`) to
/// compare them on the device it runs on.
public struct RunWays: Sendable, Equatable {
    /// Where pictures read back go.
    public enum Readback: Sendable, Equatable {
        /// Copied into a readable buffer made for the run, as WebGPU's samples do.
        case newBuffer
        /// Copied into a readable buffer kept from run to run (`ReadableBuffers`).
        case keptBuffer
        /// 8-bit pictures packed by a kernel (`pack.wgsl`) straight into a kept buffer the
        /// processor maps, where the device allows a buffer to be both (`GPU.hasMappableStorage`):
        /// no copy, and rows without gaps. Anything else is copied into a kept buffer.
        case packed
    }

    public var readback: Readback
    /// Whether the run waits for the device by asking it whether the work is done, every twentieth
    /// of the time waited so far (50 microseconds to a millisecond), rather than by WebGPU's own
    /// wait (on Metal a loop that sleeps a millisecond at a time).
    public var pollsFinely: Bool

    public init(readback: Readback = .packed, pollsFinely: Bool = true) {
        self.readback = readback
        self.pollsFinely = pollsFinely
    }
}

/// Buffers the processor reads pictures back from, kept from one run to the next instead of made
/// for each: a new one is memory set up for both processors, which on some devices costs more than
/// the copy into it. Past `most` buffers or `budget` bytes the longest unused go first; any unused
/// for `keptFor` seconds goes when another is taken or given back; `empty` lets go of all of them.
final class ReadableBuffers: @unchecked Sendable {
    /// What a buffer is for: copies into it (`MapRead | CopyDst`), or kernels writing into it
    /// (`MapRead | Storage`, with mappable storage).
    enum Kind: Sendable, Equatable {
        case copied
        case packed
    }

    let most: Int
    let budget: Int
    let keptFor: Double

    private let lock = NSLock()
    private var kept: [(buffer: Buffer, kind: Kind, since: Double)] = []

    init(most: Int = 8, budget: Int = 64 << 20, keptFor: Double = 30) {
        self.most = most
        self.budget = budget
        self.keptFor = keptFor
    }

    /// The smallest kept buffer of `kind` holding at least `bytes`, and at most twice as many, or nil.
    func take(bytes: Int, kind: Kind) -> Buffer? {
        lock.withLock {
            trim(now: GPU.clock())
            let fitting = kept.indices.filter { kept[$0].kind == kind && kept[$0].buffer.size >= bytes && kept[$0].buffer.size <= 2 * Swift.max(bytes, 256) }
            guard let best = fitting.min(by: { kept[$0].buffer.size < kept[$1].buffer.size }) else { return nil }
            return kept.remove(at: best).buffer
        }
    }

    /// Keeps `buffer`, unmapped and unused, for later runs.
    func give(_ buffer: Buffer, kind: Kind) {
        lock.withLock {
            kept.append((buffer, kind, GPU.clock()))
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

    /// Whether a read of `texture`'s `layer` can be packed by `pack.wgsl`: an 8-bit picture.
    static func packs(_ texture: Texture, layer: Int) -> Bool {
        texture.format == .rgba8Unorm && !texture.isArray && texture.depth == 1 && layer == 0
    }

    /// `commands` with each read of an 8-bit picture made `packer` (`pack.wgsl`) writing it into a
    /// kept buffer the processor maps, collected once the work is done. Holding `lock` inside
    /// `checked`.
    func packingReads(_ commands: Commands, with packer: Kernel) throws -> Commands {
        var packing = Commands()
        for operation in commands.operations {
            guard case .read(let texture, let readback, let layer) = operation, GPU.packs(texture, layer: layer) else {
                packing.operations.append(operation)
                continue
            }
            let region = readback.region
            let buffer = try readable(bytes: region.width * region.height * 4, kind: .packed, keep: true)
            var params = Params()
            params.rect(region)
            packing.dispatch(packer, over: region, [.params(params), .texture(texture), .buffer(buffer)])
            packing.operations.append(.collect(buffer, readback))
        }
        return packing
    }

    /// A readable buffer of `kind` for `bytes`: a kept one when `keep`, otherwise made. Holding
    /// `lock` inside `checked`.
    func readable(bytes: Int, kind: ReadableBuffers.Kind, keep: Bool) throws -> Buffer {
        if keep, let buffer = readables.take(bytes: bytes, kind: kind) { return buffer }
        let usage = kind == .copied ? WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst : WGPUBufferUsage_MapRead | WGPUBufferUsage_Storage
        return try makeBuffer(bytes: bytes, usage: usage, label: kind == .copied ? "readback" : "packed readback")
    }
}

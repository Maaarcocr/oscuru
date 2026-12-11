import Foundation

/// Textures that renders have finished with, kept for later renders to take over instead of making
/// new ones, as Core Image keeps its intermediate pictures: a new texture costs the system memory
/// it must first zero, and WebGPU clears it again on its first use, for each of the dozens a
/// render uses. Only textures whose work has all run come here (`FrameRender.finish`), so any
/// render can take any of them, even to upload into (`Transients.fresh`).
///
/// It holds at most `budget` bytes, letting go of the longest unused first, and lets go of any
/// texture unused for `keptFor` seconds, so memory comes back once the app stops drawing. `empty`
/// lets go of all of them at once (when memory runs short).
final class TexturePool: @unchecked Sendable {
    let budget: Int
    let keptFor: Double
    /// The clock textures go unused by, in seconds, and how a look for those unused too long is
    /// arranged for later: after a delay in seconds.
    private let clock: @Sendable () -> Double
    private let later: @Sendable (Double, @escaping @Sendable () -> Void) -> Void

    private let lock = NSLock()
    private var idle: [Transients.Key: [(texture: Texture, since: Double)]] = [:]
    private var bytes = 0
    /// Whether a later look for textures unused too long is already on its way.
    private var trimming = false

    /// By default on `GPU.clock`, each look at utility priority (housekeeping).
    init(
        budget: Int = TexturePool.defaultBudget, keptFor: Double = 30, clock: @escaping @Sendable () -> Double = GPU.clock,
        later: @escaping @Sendable (Double, @escaping @Sendable () -> Void) -> Void = { delay, look in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: look)
        }
    ) {
        self.budget = budget
        self.keptFor = keptFor
        self.clock = clock
        self.later = later
    }

    /// A sixteenth of the device's memory, between 256 MB and 1 GB: room for the textures of the
    /// previews in use at once (a card, the screen, the model's picture) on a phone.
    static var defaultBudget: Int {
        let share = Int(clamping: ProcessInfo.processInfo.physicalMemory / 16)
        return Swift.min(Swift.max(share, 256 << 20), 1 << 30)
    }

    /// An unused texture of `key`'s size and format, or nil.
    func take(_ key: Transients.Key) -> Texture? {
        lock.withLock {
            guard var list = idle[key], let last = list.popLast() else { return nil }
            idle[key] = list.isEmpty ? nil : list
            bytes -= last.texture.bytes
            return last.texture
        }
    }

    /// Keeps `textures`, which nothing reads or writes any more, for later renders.
    func give(_ textures: [Texture]) {
        guard !textures.isEmpty else { return }
        let now = clock()
        var dropped: [Texture] = []
        let expiry = lock.withLock { () -> Double? in
            for texture in textures where texture.bytes <= budget {
                idle[Transients.Key(texture), default: []].append((texture, now))
                bytes += texture.bytes
            }
            dropped = trim(now: now)
            guard !trimming, let expiry = nextExpiry() else { return nil }
            trimming = true
            return expiry
        }
        // Released outside the lock: letting go of a texture calls into WebGPU.
        dropped.removeAll()
        if let expiry { scheduleTrim(at: expiry) }
    }

    /// Lets go of every texture kept.
    func empty() {
        var dropped: [[(texture: Texture, since: Double)]] = []
        lock.withLock {
            dropped = Array(idle.values)
            idle = [:]
            bytes = 0
        }
        dropped.removeAll()
    }

    /// What the textures kept hold, in bytes.
    var idleBytes: Int { lock.withLock { bytes } }

    /// How many textures are kept.
    var count: Int { lock.withLock { idle.values.reduce(0) { $0 + $1.count } } }

    /// Takes out the textures unused for `keptFor` seconds, then the longest unused until what is
    /// kept fits `budget`, and returns them. Holding `lock`.
    private func trim(now: Double) -> [Texture] {
        var dropped: [Texture] = []
        for (key, list) in idle {
            let (old, recent) = (list.filter { now - $0.since >= keptFor }, list.filter { now - $0.since < keptFor })
            guard !old.isEmpty else { continue }
            dropped += old.map(\.texture)
            idle[key] = recent.isEmpty ? nil : recent
        }
        while bytes - dropped.reduce(0, { $0 + $1.bytes }) > budget {
            guard let (key, index) = oldest() else { break }
            dropped.append(idle[key]!.remove(at: index).texture)
            if idle[key]!.isEmpty { idle[key] = nil }
        }
        bytes -= dropped.reduce(0) { $0 + $1.bytes }
        return dropped
    }

    /// When the longest unused texture will have gone unused for `keptFor` seconds, or nil when
    /// none is kept. Holding `lock`.
    private func nextExpiry() -> Double? {
        idle.values.joined().map(\.since).min().map { $0 + keptFor }
    }

    /// Where the longest unused texture is. Holding `lock`.
    private func oldest() -> (Transients.Key, Int)? {
        var found: (key: Transients.Key, index: Int, since: Double)?
        for (key, list) in idle {
            for (index, entry) in list.enumerated() where found == nil || entry.since < found!.since {
                found = (key, index, entry.since)
            }
        }
        return found.map { ($0.key, $0.index) }
    }

    /// Looks again at `time` (on `clock`), when the longest unused texture expires, and then at
    /// each next expiry while any are kept: memory comes back `keptFor` seconds after the app stops
    /// drawing, not up to twice that. The millisecond after covers rounding between the clocks.
    private func scheduleTrim(at time: Double) {
        let delay = Swift.max(0, time - clock()) + 0.001
        later(delay) { [weak self] in
            guard let self else { return }
            var dropped: [Texture] = []
            let next = self.lock.withLock { () -> Double? in
                dropped = self.trim(now: self.clock())
                let next = self.nextExpiry()
                self.trimming = next != nil
                return next
            }
            dropped.removeAll()
            if let next { self.scheduleTrim(at: next) }
        }
    }
}

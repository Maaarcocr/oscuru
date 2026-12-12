import Foundation

/// The textures a render needs only for a while. Each is given back (`release`) once the last work
/// that reads it has been recorded, and later work, in the same submission or a later region's,
/// takes it over instead of a new one: a render then holds what it uses at once, not every texture
/// it ever used. WebGPU runs the work on a texture in the order it was recorded, so a texture taken
/// over is only written once everything recorded before that read it has run.
///
/// Only textures made here are taken back; anything else given back (a kept development, the
/// renderer's placeholders) is left alone. After each synchronous tile or
/// whole frame, what was given back goes to the renderer's `pool` for later renders, which this one
/// also takes from before making a texture.
final class Transients: @unchecked Sendable {
    let gpu: GPU
    let pool: TexturePool?
    private let lock = NSLock()
    private var free: [Key: [Texture]] = [:]

    struct Key: Hashable {
        let width: Int
        let height: Int
        let layers: Int
        let isArray: Bool
        let format: PixelFormat
    }

    init(gpu: GPU, pool: TexturePool? = nil) {
        self.gpu = gpu
        self.pool = pool
    }

    /// A 2D picture, its contents undefined until written: one given back, one from the pool, or a new one.
    func texture(width: Int, height: Int, format: PixelFormat, label: String) throws -> Texture {
        let key = Key(width: width, height: height, layers: 1, isArray: false, format: format)
        if let taken = take(key) ?? pool?.take(key) { return remember(taken) }
        return remember(try gpu.texture(width: width, height: height, format: format, label: label))
    }

    /// A 2D picture unused by pending commands, which can be given back once read: for what is
    /// written outside the recorded work. A source's upload lands ahead of everything its submission
    /// records, so it must never land in a texture recorded work still reads; the pool's textures
    /// have all their work run.
    func fresh(width: Int, height: Int, format: PixelFormat, label: String) throws -> Texture {
        let key = Key(width: width, height: height, layers: 1, isArray: false, format: format)
        if let taken = pool?.take(key) { return remember(taken) }
        return remember(try gpu.texture(width: width, height: height, format: format, label: label))
    }

    /// `layers` pictures read and written as an array: one given back, one from the pool, or a new one.
    func textureArray(width: Int, height: Int, layers: Int, format: PixelFormat, label: String) throws -> Texture {
        let key = Key(width: width, height: height, layers: layers, isArray: true, format: format)
        if let taken = take(key) ?? pool?.take(key) { return remember(taken) }
        return remember(try gpu.textureArray(width: width, height: height, layers: layers, format: format, label: label))
    }

    /// Called only when all commands recorded so far have completed. Only released
    /// textures go to the pool. The frame can continue recording further tiles.
    func recycle() {
        let given = lock.withLock { () -> [Texture] in
            let all = free.values.flatMap { $0 }
            free = [:]
            return all
        }
        pool?.give(given)
    }

    /// Gives textures back: nothing recorded after this reads them. Nil, anything not made here, and
    /// anything already given back are passed over.
    func release(_ textures: Texture?...) {
        release(textures)
    }

    func release(_ textures: [Texture?]) {
        lock.withLock {
            for case let texture? in textures where texture.transients === self {
                let key = Key(texture)
                guard !(free[key]?.contains { $0 === texture } ?? false) else { continue }
                free[key, default: []].append(texture)
            }
        }
    }

    /// What the textures waiting to be taken over hold, in bytes.
    var idleBytes: Int { lock.withLock { free.values.reduce(0) { $0 + $1.reduce(0) { $0 + $1.bytes } } } }

    private func take(_ key: Key) -> Texture? {
        lock.withLock { free[key]?.popLast() }
    }

    private func remember(_ texture: Texture) -> Texture {
        texture.transients = self
        return texture
    }
}

extension Transients.Key {
    init(_ texture: Texture) {
        self.init(width: texture.width, height: texture.height, layers: texture.layers, isArray: texture.isArray, format: texture.format)
    }
}

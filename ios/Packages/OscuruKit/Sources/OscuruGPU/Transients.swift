import Foundation

/// The textures a render needs only for a while. Each is given back (`release`) once the last work
/// that reads it has been recorded, and later work, in the same submission or a later region's,
/// takes it over instead of a new one: a render then holds what it uses at once, not every texture
/// it ever used. WebGPU runs the work on a texture in the order it was recorded, so a texture taken
/// over is only written once everything recorded before that read it has run.
///
/// Only textures made here are taken back; anything else given back (a kept development, the
/// renderer's placeholders) is left alone. One per frame render, gone with it.
final class Transients: @unchecked Sendable {
    let gpu: GPU
    private let lock = NSLock()
    private var free: [Key: [Texture]] = [:]

    struct Key: Hashable {
        let width: Int
        let height: Int
        let layers: Int
        let isArray: Bool
        let format: PixelFormat
    }

    init(gpu: GPU) {
        self.gpu = gpu
    }

    /// A 2D picture, its contents undefined until written: one given back, or a new one.
    func texture(width: Int, height: Int, format: PixelFormat, label: String) throws -> Texture {
        let key = Key(width: width, height: height, layers: 1, isArray: false, format: format)
        if let taken = take(key) { return taken }
        return remember(try gpu.texture(width: width, height: height, format: format, label: label))
    }

    /// A new 2D picture, never one given back, which can be given back once read: for what is
    /// written outside the recorded work. A source's upload lands ahead of everything its submission
    /// records, so it must never land in a texture recorded work still reads.
    func fresh(width: Int, height: Int, format: PixelFormat, label: String) throws -> Texture {
        remember(try gpu.texture(width: width, height: height, format: format, label: label))
    }

    /// `layers` pictures read and written as an array: one given back, or a new one.
    func textureArray(width: Int, height: Int, layers: Int, format: PixelFormat, label: String) throws -> Texture {
        let key = Key(width: width, height: height, layers: layers, isArray: true, format: format)
        if let taken = take(key) { return taken }
        return remember(try gpu.textureArray(width: width, height: height, layers: layers, format: format, label: label))
    }

    /// Gives textures back: nothing recorded after this reads them. Nil, anything not made here, and
    /// anything already given back are passed over.
    func release(_ textures: Texture?...) {
        release(textures)
    }

    func release(_ textures: [Texture?]) {
        lock.withLock {
            for case let texture? in textures where texture.transients === self {
                let key = Key(width: texture.width, height: texture.height, layers: texture.layers, isArray: texture.isArray, format: texture.format)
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

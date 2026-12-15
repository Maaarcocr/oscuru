import Foundation
import OscuruCore

/// Another source's developments, kept on the graphics processor: a whole development (one scale,
/// one set of raw settings) is made the first time any part of it is asked for, while it is small
/// enough, and the renders that follow read it in place (`whole`) or copy from it. Changing
/// anything but the raw development (white balance, noise reduction, calibration, frames) never
/// develops the photo again. Nor does a change that only takes the camera's colours to ProPhoto
/// differently (black and white leaving out the measured camera response, a calibration): a kept
/// development with the same picture is turned by the source's matrix (`SceneSource.recolouring`).
/// A development larger than `roomForOne` is developed region by region each time instead,
/// as its source does it.
public final class KeptDevelopments: SceneSource, @unchecked Sendable {
    public let source: SceneSource
    public var width: Int { source.width }
    public var height: Int { source.height }
    public var lens: RenderPlan.WarpRectilinear? { source.lens }

    /// What the kept developments may take together, and the most one of them may, in bytes.
    public let room: Int
    public let roomForOne: Int

    private let lock = NSLock()
    /// The kept developments, the one used last at the end.
    private var kept: [(k: Int, settings: RenderPlan.RawDevelopment, gpu: ObjectIdentifier, texture: Texture)] = []

    public init(_ source: SceneSource, room: Int = 256_000_000, roomForOne: Int = 128_000_000) {
        self.source = source
        self.room = room
        self.roomForOne = roomForOne
    }

    public func prepare(gpu: GPU) throws {
        try source.prepare(gpu: gpu)
    }

    public func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands
    ) throws {
        _ = try developedSize(of: region, at: scale)
        if let kept = try whole(scale: scale, settings: settings, gpu: gpu, commands: &commands) {
            commands.copy(kept, region, to: texture, at: origin)
        } else {
            try source.develop(region, scale: scale, settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
        }
    }

    /// The kept development, made the first time; nil when it would take more than `roomForOne`.
    public func whole(scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, commands: inout Commands) throws -> Texture? {
        let (k, size) = try developedSize(at: scale)
        let device = ObjectIdentifier(gpu)
        if let found = development(k, settings, device) { return found }
        guard size.width * size.height * PixelFormat.rgba16Float.bytesPerPixel <= roomForOne else { return nil }
        let made = try gpu.texture(width: size.width, height: size.height, format: .rgba16Float, label: "kept development")
        if let (base, m) = try recolourable(k, settings, device) {
            var params = Params()
            params.ivec2(size.width, size.height)
            for r in 0..<3 { params.vec4(m[r * 3], m[r * 3 + 1], m[r * 3 + 2], 0) }
            commands.dispatch(
                try gpu.kernel(file: "recolour", constants: ["FORMAT": made.format.wgsl]), over: size, [.params(params), .texture(base), .storage(made)])
        } else {
            try source.develop(size, scale: scale, settings: settings, gpu: gpu, into: made, at: (0, 0), commands: &commands)
        }
        keep(k, settings, device, made)
        return made
    }

    /// A kept development at k that the source turns into the one for `settings` by a matrix.
    private func recolourable(_ k: Int, _ settings: RenderPlan.RawDevelopment, _ device: ObjectIdentifier) throws -> (Texture, [Float])? {
        let candidates = lock.withLock { kept.filter { $0.k == k && $0.gpu == device }.reversed() }
        for candidate in candidates {
            if let m = try source.recolouring(from: candidate.settings, to: settings) { return (candidate.texture, m) }
        }
        return nil
    }

    /// Lets go of every kept development (work already recorded that copies from one still can).
    public func letGo() {
        lock.withLock { kept = [] }
    }

    /// What the kept developments take now, in bytes.
    public var keptBytes: Int { lock.withLock { kept.reduce(0) { $0 + $1.texture.bytes } } }

    private func development(_ k: Int, _ settings: RenderPlan.RawDevelopment, _ device: ObjectIdentifier) -> Texture? {
        lock.withLock {
            guard let index = kept.firstIndex(where: { $0.k == k && $0.settings == settings && $0.gpu == device }) else { return nil }
            let found = kept.remove(at: index)
            kept.append(found)
            return found.texture
        }
    }

    private func keep(_ k: Int, _ settings: RenderPlan.RawDevelopment, _ device: ObjectIdentifier, _ texture: Texture) {
        lock.withLock {
            // A device that was lost and opened again leaves nothing usable behind.
            kept.removeAll { $0.gpu != device }
            kept.append((k, settings, device, texture))
            while kept.count > 1, kept.reduce(0, { $0 + $1.texture.bytes }) > room { kept.removeFirst() }
        }
    }
}

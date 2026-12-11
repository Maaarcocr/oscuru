import Foundation
import OscuruCore

/// Another source's developments, kept on the graphics processor: a whole development (one scale,
/// one set of raw settings) is made the first time any part of it is asked for, while it is small
/// enough, and the renders that follow only copy from it. Changing anything but the raw
/// development (white balance, noise reduction, calibration, frames) never develops the photo
/// again. A development larger than `roomForOne` is developed region by region each time instead,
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
        let k = Int((1 / scale).rounded())
        guard k >= 1, abs(Double(k) * scale - 1) < 1e-9 else { throw GPUError.invalid("a photo develops at scales of 1 / k only, not \(scale)") }
        let whole = PixelRect(x: 0, y: 0, width: (width + k - 1) / k, height: (height + k - 1) / k)
        guard !region.isEmpty, region.intersection(whole) == region else { throw GPUError.invalid("developing \(region) of a picture of \(whole)") }
        let device = ObjectIdentifier(gpu)
        if let found = development(k, settings, device) {
            commands.copy(found, region, to: texture, at: origin)
            return
        }
        guard whole.width * whole.height * PixelFormat.rgba16Float.bytesPerPixel <= roomForOne else {
            try source.develop(region, scale: scale, settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
            return
        }
        let made = try gpu.texture(width: whole.width, height: whole.height, format: .rgba16Float, label: "kept development")
        try source.develop(whole, scale: scale, settings: settings, gpu: gpu, into: made, at: (0, 0), commands: &commands)
        keep(k, settings, device, made)
        commands.copy(made, region, to: texture, at: origin)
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

import Foundation
import OscuruCore

/// Another source's developments, kept on the graphics processor: a whole development (one scale,
/// one set of raw settings) is made the first time any part of it is asked for, while it is small
/// enough, and the renders that follow read it in place (`whole`) or copy from it. Changing
/// anything but the raw development (white balance, noise reduction, calibration, frames) never
/// develops the photo again. Nor does a change that only takes the camera's colours to ProPhoto
/// differently. Black and white and calibration use the same colour development as their
/// starting point, regardless of which edit was drawn first (`SceneSource.recolouring`). A
/// development at a coarser scale is averaged down from a finer one kept with the same settings
/// (`k`'s blocks of it), rather than developed again.
/// A development larger than `roomForOne` is developed region by region each time instead,
/// as its source does it. With an `identity` (the file the source reads) and a store
/// (`DevelopmentStore.shared`), developments small enough are also kept on disk and read back
/// the next time the photo is opened, rather than developed again.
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
    typealias Development = (k: Int, settings: RenderPlan.RawDevelopment, gpu: ObjectIdentifier, texture: Texture)
    private var kept: [Development] = []
    private var generation = 0
    /// What the source reads, for its developments' keys in `store`; nil keeps none on disk.
    public let identity: String?
    let store: DevelopmentStore?
    /// Developments being read back for the store, by texture.
    private var storing: [ObjectIdentifier: (key: String, width: Int, height: Int, texture: Texture, gpu: GPU)] = [:]

    public init(_ source: SceneSource, room: Int = 256_000_000, roomForOne: Int = 128_000_000, identity: String? = nil, store: DevelopmentStore? = DevelopmentStore.shared) {
        self.source = source
        self.room = room
        self.roomForOne = roomForOne
        self.identity = identity
        self.store = identity == nil ? nil : store
    }

    /// A file's identity for `identity`: where it is, how big and when it was last written.
    public static func identity(of url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = values.fileSize,
            let date = values.contentModificationDate
        else { return nil }
        return "\(url.path)|\(size)|\(date.timeIntervalSince1970)"
    }

    /// The source is prepared only when something is developed from it: a photo whose
    /// developments are all kept (here or on disk) never reads its file's picture.
    public func prepare(gpu: GPU) throws {}

    public func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands
    ) throws {
        _ = try developedSize(of: region, at: scale)
        if let kept = try whole(scale: scale, settings: settings, gpu: gpu, commands: &commands) {
            commands.copy(kept, region, to: texture, at: origin)
        } else {
            try source.prepare(gpu: gpu)
            try source.develop(region, scale: scale, settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
        }
    }

    /// The kept development, made the first time; nil when it would take more than `roomForOne`.
    public func whole(scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, commands: inout Commands) throws -> Texture? {
        let (k, size) = try developedSize(at: scale)
        let device = ObjectIdentifier(gpu)
        let generation = lock.withLock { self.generation }
        func cached(_ settings: RenderPlan.RawDevelopment) -> Texture? {
            let pending = commands.developments.last {
                $0.owner === self && $0.generation == generation && $0.item.k == k && $0.item.gpu == device && $0.item.settings == settings
            }
            return pending?.item.texture ?? development(k, settings, device)
        }
        if let found = cached(settings) { return found }
        let bytes = size.width * size.height * PixelFormat.rgba16Float.bytesPerPixel
        guard bytes <= roomForOne else { return nil }
        /// Its name in the store, when it is kept there.
        func stored(_ settings: RenderPlan.RawDevelopment) -> String? {
            guard let store, let identity, bytes <= store.mostBytes else { return nil }
            return "\(identity) k=\(k) \(settings)"
        }
        /// Developed before, the same way: read back from disk (the file's picture never read).
        func fromDisk(_ settings: RenderPlan.RawDevelopment) throws -> Texture? {
            guard let key = stored(settings), let pixels = store?.load(key, width: size.width, height: size.height) else { return nil }
            let image = try gpu.texture(width: size.width, height: size.height, format: .rgba16Float, label: "kept development")
            try pixels.withUnsafeBytes { try gpu.write($0, rowBytes: size.width * PixelFormat.rgba16Float.bytesPerPixel, to: image) }
            commands.developments.append((self, generation, (k, settings, device, image)))
            return image
        }
        /// Kept on disk once its run is done, read back in a run of its own after it (not in the
        /// run that shows the picture: on the Pixel 10 Pro a 1400 card's development took 50 ms
        /// to copy out of the read back's memory).
        func toDisk(_ image: Texture, _ settings: RenderPlan.RawDevelopment) {
            guard let key = stored(settings) else { return }
            lock.withLock { storing[ObjectIdentifier(image)] = (key, size.width, size.height, image, gpu) }
        }
        if let found = try fromDisk(settings) { return found }
        func develop(_ base: RenderPlan.RawDevelopment) throws -> Texture {
            let image = try gpu.texture(width: size.width, height: size.height, format: .rgba16Float, label: "kept development")
            defer { toDisk(image, base) }
            if let (fineK, fine) = finer(base) {
                // Averaged down from a finer one already made: a photo developed for the screen
                // gives its thumbnail and small pictures without developing again.
                let fineSize = try developedSize(at: 1 / Double(fineK)).size
                var params = Params()
                params.rect(size)
                params.ivec2(0, 0)
                params.ivec2(0, 0)
                params.ivec2(fineSize.width, fineSize.height)
                params.int(k / fineK)
                commands.dispatch(
                    try gpu.kernel(file: "block", entry: "block_average", constants: ["FORMAT": image.format.wgsl]), over: size,
                    [.params(params), .texture(fine), .storage(image)])
            } else {
                try source.prepare(gpu: gpu)
                try source.develop(size, scale: scale, settings: base, gpu: gpu, into: image, at: (0, 0), commands: &commands)
            }
            commands.developments.append((self, generation, (k, base, device, image)))
            return image
        }
        /// The coarsest development of `settings` made at a finer scale that `k` is a whole multiple of.
        func finer(_ settings: RenderPlan.RawDevelopment) -> (Int, Texture)? {
            guard k > 1 else { return nil }
            func fits(_ item: Development) -> Bool { item.k < k && k % item.k == 0 && item.gpu == device && item.settings == settings }
            let pending = commands.developments.filter { $0.owner === self && $0.generation == generation && fits($0.item) }.map { ($0.item.k, $0.item.texture) }
            let made = lock.withLock { kept.filter(fits).map { ($0.k, $0.texture) } }
            return (pending + made).max { $0.0 < $1.0 }
        }
        guard let (base, m) = try source.recolouring(for: settings) else { return try develop(settings) }
        let input = try cached(base) ?? fromDisk(base) ?? develop(base)
        let made = try gpu.texture(width: size.width, height: size.height, format: .rgba16Float, label: "recoloured development")
        var params = Params()
        params.ivec2(size.width, size.height)
        for r in 0..<3 { params.vec4(m[r * 3], m[r * 3 + 1], m[r * 3 + 2], 0) }
        commands.dispatch(
            try gpu.kernel(file: "recolour", constants: ["FORMAT": made.format.wgsl]), over: size, [.params(params), .texture(input), .storage(made)])
        commands.developments.append((self, generation, (k, settings, device, made)))
        toDisk(made, settings)
        return made
    }

    /// Lets go of every kept development (work already recorded that copies from one still can).
    public func letGo() {
        lock.withLock {
            generation &+= 1
            kept = []
            storing = [:]
        }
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

    /// Publish only once the GPU has produced the pixels. A recording made
    /// before letGo() can finish, but should not fill the cache again.
    func keep(_ item: Development, generation: Int) {
        if let saving = lock.withLock({ storing.removeValue(forKey: ObjectIdentifier(item.texture)) }) {
            store?.save(saving.key, width: saving.width, height: saving.height) {
                var readback: Readback?
                try? saving.gpu.run("keeping a development") { readback = $0.read(saving.texture) }
                return readback?.data
            }
        }
        lock.withLock {
            guard generation == self.generation else { return }
            kept.removeAll { $0.gpu != item.gpu || ($0.k == item.k && $0.settings == item.settings) }
            kept.append(item)
            while kept.count > 1, kept.reduce(0, { $0 + $1.texture.bytes }) > room { kept.removeFirst() }
        }
    }
}

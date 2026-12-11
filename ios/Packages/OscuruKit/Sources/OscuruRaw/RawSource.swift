import Foundation
import OscuruCore
import OscuruGPU

/// Pipeline stage 1 on the graphics processor (docs/pipeline.md): a raw file developed to
/// scene-linear ProPhoto (ROMM, D50), unclipped, upright and cropped, exactly as `RawDeveloper` (the
/// CPU reference) defines it, at scale 1 / k as its k × k blocks averaged.
///
/// Opening reads only the file's layout (its size, colours, crop and lens warp: `facts`) and checks
/// that its picture can be decoded; `prepare` decodes the picture on the processor, linearizes it
/// and uploads it once. Each development then runs on the graphics processor in work areas small
/// enough to bound the memory it takes (`RawWork`), each with a margin around the part it writes so
/// that every step sees what the whole picture would show it. A file whose opcode lists ask for what
/// the kernels don't do is developed by the CPU reference instead, and uploaded.
public final class RawSource: SceneSource, @unchecked Sendable {
    /// What stage 1 tells the stages after it about the file.
    public let facts: RawFacts
    public var width: Int { facts.width }
    public var height: Int { facts.height }
    public var lens: RenderPlan.WarpRectilinear? { facts.lens }
    /// A gain on everything developed, in stops: a merge of frames that holds highlights above its
    /// base frame's white sits that much lower in its file.
    public let exposure: Double

    /// The most pixels a work area takes, and so the memory a development holds at once (about 100
    /// bytes a pixel of its work area).
    public var mostWorkPixels = 3_000_000

    let file: RawFile
    let layout: RawDeveloper.Layout
    let codecs: RawCodecs
    private let lock = NSLock()
    private var decoded: RawDeveloper?
    /// What each graphics processor holds of the file.
    private var uploads: [ObjectIdentifier: RawUpload] = [:]

    public convenience init(data: Data, exposure: Double = 0, codecs: RawCodecs = RawCodecs()) throws {
        try self.init(file: RawFile(data: data), exposure: exposure, codecs: codecs)
    }

    /// Throws for a file it can't develop (found from its layout, before decoding its picture).
    public init(file: RawFile, exposure: Double = 0, codecs: RawCodecs = RawCodecs()) throws {
        self.file = file
        self.codecs = codecs
        self.exposure = exposure
        layout = try RawDeveloper.layout(file.negative)
        try file.checkStored(codecs: codecs)
        facts = layout.facts
    }

    /// The file decoded on the processor (made once).
    func developer() throws -> RawDeveloper {
        try lock.withLock {
            if let decoded { return decoded }
            let made = try RawDeveloper(file: file, layout: layout, codecs: codecs)
            decoded = made
            return made
        }
    }

    /// Lets go of the decoded picture and of what every graphics processor holds of it, for when
    /// memory runs short; the next development decodes and uploads it again.
    public func letGo() {
        lock.withLock {
            decoded = nil
            uploads = [:]
        }
    }

    public func prepare(gpu: GPU) throws {
        let developer = try developer()
        _ = try upload(for: gpu, developer: developer, values: developer.values(RenderPlan.RawDevelopment(whiteBalance: .asShot)))
    }

    /// The file on `gpu` (made once).
    func upload(for gpu: GPU, developer: RawDeveloper, values: RawDeveloper.Values) throws -> RawUpload {
        let key = ObjectIdentifier(gpu)
        if let found = lock.withLock({ uploads[key] }) { return found }
        let made = try RawUpload(gpu: gpu, developer: developer, values: values)
        lock.withLock {
            // A device that was lost and opened again leaves nothing usable behind.
            uploads = [key: made]
        }
        return made
    }

    public func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands
    ) throws {
        let (k, _) = try developedSize(of: region, at: scale)
        let developer = try developer()
        var values = try developer.values(settings)
        if exposure != 0 { values.output = values.output.map { $0 * Float(pow(2, exposure)) } }
        guard let plan = RawWork.Plan(developer: developer, values: values) else {
            try developOnProcessor(region, k: k, settings: settings, developer: developer, gpu: gpu, into: texture, at: origin, commands: &commands)
            return
        }
        let upload = try upload(for: gpu, developer: developer, values: values)
        let work = try RawWork(gpu: gpu, upload: upload, developer: developer, values: values, plan: plan)
        let cores = work.cores(region, k: k, mostPixels: mostWorkPixels)
        do {
            try work.prepare(for: cores, mostPixels: mostWorkPixels, commands: &commands)
            for core in cores {
                try work.record(core, region: region, k: k, into: texture, at: origin, commands: &commands)
            }
        } catch {
            // What the upload kept for these settings is made by work that won't run.
            upload.forgetNoise()
            throw error
        }
    }

    /// The CPU reference's development, block averaged and uploaded: for a file whose opcode lists
    /// ask for what the kernels don't do.
    private func developOnProcessor(
        _ region: PixelRect, k: Int, settings: RenderPlan.RawDevelopment, developer: RawDeveloper, gpu: GPU, into texture: Texture,
        at origin: (x: Int, y: Int), commands: inout Commands
    ) throws {
        let image = try developer.develop(settings)
        let gain = Float(pow(2, exposure))
        var pixels = [Float](repeating: 0, count: region.width * region.height * 4)
        for row in 0..<region.height {
            for column in 0..<region.width {
                let bx = region.x + column, by = region.y + row
                var sum = SIMD3<Double>.zero
                var count = 0.0
                for y in (by * k)..<min((by + 1) * k, image.height) {
                    for x in (bx * k)..<min((bx + 1) * k, image.width) {
                        let i = (y * image.width + x) * 3
                        sum += SIMD3(Double(image.pixels[i]), Double(image.pixels[i + 1]), Double(image.pixels[i + 2]))
                        count += 1
                    }
                }
                let mean = sum / max(count, 1)
                let j = (row * region.width + column) * 4
                pixels[j] = Float(mean.x) * gain
                pixels[j + 1] = Float(mean.y) * gain
                pixels[j + 2] = Float(mean.z) * gain
            }
        }
        let developed = try gpu.texture(width: region.width, height: region.height, format: .rgba32Float, label: "raw developed on the processor")
        try pixels.withUnsafeBytes { try gpu.write($0, rowBytes: region.width * 16, to: developed) }
        var params = Params()
        params.ivec2(region.width, region.height)
        params.ivec2(origin.x, origin.y)
        commands.dispatch(try RawKernels.kernel(gpu, "store"), width: region.width, height: region.height, [.params(params), .texture(developed), .storage(texture)])
    }
}

/// A file's picture on one graphics processor: the sensor's samples linearized with list 2 applied,
/// which samples clipped (one bit each, found before list 2), the highlight field's coarse sums
/// (they don't depend on the white balance), the textures developments take turns with, and the
/// noise reduction's small picture and coarse correction for the last settings.
final class RawUpload: @unchecked Sendable {
    /// What the noise reduction's small picture (no `reduction`) or its coarse correction were made
    /// for.
    struct NoiseKey: Equatable {
        var balance: [Float]
        var knee: Float
        var reduction: NoiseReduction.Parameters?
    }

    /// r32Float for a Bayer mosaic, rgba32Float (three planes) otherwise, over the active area.
    let sensor: Texture
    let clips: Buffer
    let anyClipped: Bool
    /// Highlights.fieldSums' coarse part: the cells' votes averaged in blocks and blurred there;
    /// nil when nothing clipped.
    private(set) var coarse: Texture?
    private let lock = NSLock()
    private var kept: RawTextures?
    /// The small picture and the correction for the last settings, made into the commands of the
    /// development that first needed them (which run before any later development's).
    private var small: (key: NoiseKey, texture: Texture)?
    private var correction: (key: NoiseKey, texture: Texture)?

    init(gpu: GPU, developer: RawDeveloper, values: RawDeveloper.Values) throws {
        let (samples, clipped) = developer.sensor()
        let w = samples.width, h = samples.height
        let picture: Texture
        if samples.planes == 1 {
            picture = try gpu.texture(width: w, height: h, format: .r32Float, label: "raw sensor")
            try samples.samples.withUnsafeBytes { try gpu.write($0, rowBytes: w * 4, to: picture) }
        } else {
            picture = try gpu.texture(width: w, height: h, format: .rgba32Float, label: "raw sensor")
            var rgba = [Float](repeating: 0, count: w * h * 4)
            for i in 0..<(w * h) {
                rgba[i * 4] = samples.samples[i * 3]
                rgba[i * 4 + 1] = samples.samples[i * 3 + 1]
                rgba[i * 4 + 2] = samples.samples[i * 3 + 2]
            }
            try rgba.withUnsafeBytes { try gpu.write($0, rowBytes: w * 16, to: picture) }
        }
        sensor = picture
        var bits = [UInt32](repeating: 0, count: (clipped.count + 31) / 32)
        var any = false
        for (i, flag) in clipped.enumerated() where flag {
            bits[i >> 5] |= 1 << UInt32(i & 31)
            any = true
        }
        anyClipped = any
        let flags = try gpu.buffer(bytes: bits.count * 4, label: "raw clipped samples")
        try bits.withUnsafeBytes { try gpu.write($0, to: flags) }
        clips = flags
        if any { coarse = try RawField(developer: developer, values: values).coarse(gpu: gpu, sensor: picture, clips: flags) }
    }

    /// The small picture (`key.reduction` nil) or the correction kept for `key`.
    func kept(_ key: NoiseKey) -> Texture? {
        lock.withLock {
            let found = key.reduction == nil ? small : correction
            return found?.key == key ? found?.texture : nil
        }
    }

    func keep(_ texture: Texture, for key: NoiseKey) {
        lock.withLock {
            if key.reduction == nil { small = (key, texture) } else { correction = (key, texture) }
        }
    }

    /// Lets go of the small picture and the correction (the work that makes them won't run).
    func forgetNoise() {
        lock.withLock {
            small = nil
            correction = nil
        }
    }

    /// Textures for a development that needs `need`: the ones kept, or larger ones made (and kept).
    func textures(gpu: GPU, _ need: RawTextures.Need) throws -> RawTextures {
        if let kept = lock.withLock({ kept }), kept.need.covers(need) { return kept }
        let made = try RawTextures(gpu: gpu, lock.withLock { kept?.need.union(need) } ?? need, clipped: anyClipped)
        lock.withLock { kept = made }
        return made
    }
}

/// What the highlight field's kernels are told about a file.
struct RawField {
    let bayer: Bool
    let area: (width: Int, height: Int)
    let cells: (width: Int, height: Int)
    let pattern: [Int]
    let levels: [Float]
    let greenBalance: Float

    init(developer: RawDeveloper, values: RawDeveloper.Values) {
        let n = developer.negative
        bayer = n.cfa != nil
        area = (n.activeArea.width, n.activeArea.height)
        cells = bayer ? (area.width / 2, area.height / 2) : area
        pattern = n.cfa.map { cfa in (0..<4).map { cfa.color($0 & 1, $0 >> 1) } } ?? [0, 1, 1, 2]
        levels = values.levels
        greenBalance = values.balance[1]
    }

    /// field.wgsl's numbers, for `extent` cells (or blocks) from `origin`.
    func params(origin: (Int, Int), extent: (Int, Int)) -> Params {
        var p = Params()
        p.ivec2(cells.width, cells.height)
        p.ivec2(area.width, area.height)
        p.ivec4(pattern[0], pattern[1], pattern[2], pattern[3])
        p.vec4(levels[0], levels[1], levels[2], 0)
        p.vec4(Highlights.gate.lower, Highlights.gate.upper, Highlights.closenessPower, Highlights.edgeContrast)
        p.ivec2(origin.0, origin.1)
        p.ivec2(extent.0, extent.1)
        p.float(greenBalance)
        p.int(bayer ? 1 : 3)
        p.int(Highlights.coarseBlock)
        return p
    }

    /// The field's coarse sums (Highlights.coarseBlur before its bilinear: the blocks' blurred
    /// means), worked out now.
    func coarse(gpu: GPU, sensor: Texture, clips: Buffer) throws -> Texture {
        let k = Highlights.coarseBlock
        let sw = (cells.width + k - 1) / k, sh = (cells.height + k - 1) / k
        let blocks = try gpu.texture(width: sw, height: sh, format: .rgba32Float, label: "raw field blocks")
        var commands = Commands()
        commands.dispatch(try RawKernels.kernel(gpu, "field", entry: "blocks"), width: sw, height: sh, [
            .params(params(origin: (0, 0), extent: (sw, sh))), .texture(sensor), .buffer(clips), .storage(blocks),
        ])
        let sigma = Highlights.coarseSigma * Double(max(cells.width, cells.height)) / Double(k)
        guard sigma >= 0.25 else {
            try gpu.run(commands, label: "raw field")
            return blocks
        }
        let weights = RawWork.gaussian(sigma)
        let reach = (weights.count - 1) / 2
        let buffer = try gpu.buffer(bytes: weights.count * 4, label: "raw field weights")
        try weights.withUnsafeBytes { try gpu.write($0, to: buffer) }
        let rows = try gpu.texture(width: sw, height: sh, format: .rgba32Float, label: "raw field rows")
        let coarse = try gpu.texture(width: sw, height: sh, format: .rgba32Float, label: "raw field coarse")
        for (entry, source, output) in [("rows", blocks, rows), ("columns", rows, coarse)] {
            var p = Params()
            p.ivec2(sw, sh)
            p.ivec2(0, 0)
            p.ivec2(0, 0)
            p.ivec2(sw, sh)
            p.int(reach)
            commands.dispatch(try RawKernels.kernel(gpu, "field_blur", entry: entry), width: sw, height: sh, [
                .params(p), .texture(source), .buffer(buffer), .storage(output),
            ])
        }
        try gpu.run(commands, label: "raw field")
        return coarse
    }
}

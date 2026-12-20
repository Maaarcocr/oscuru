import Foundation
import OscuruCore
import OscuruGPU

/// Pipeline stage 1 on the graphics processor (docs/pipeline.md): a raw file developed to
/// scene-linear ProPhoto (ROMM, D50), unclipped, upright and cropped, exactly as `RawDeveloper` (the
/// CPU reference) defines it, at scale 1 / k as its k × k blocks averaged.
///
/// Opening a DNG reads its layout (size, colours, crop and lens warp: `facts`) and checks
/// that its picture can be decoded; `prepare` decodes the picture on the processor, linearizes it
/// and uploads it once, a strip at a time, then lets go of the processor's copy (the half-float
/// sensor on the graphics processor is all later developments read). Each development then runs on
/// the graphics processor in work areas small enough to bound the memory it takes (`RawWork`), each
/// with a margin around the part it writes so that every step sees what the whole picture would
/// show it. A file whose opcode lists ask for what the kernels don't do is developed by the CPU
/// reference instead, and uploaded.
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
    public static let defaultWorkPixels = 3_000_000
    public var mostWorkPixels = RawSource.defaultWorkPixels

    /// Makes the working textures every development of a Bayer file with noise reduction shares
    /// (RawTextures.shared), at the largest work area's size, so that the first development after
    /// launch doesn't wait for them (36 to 67 ms on the Pixel 10 Pro, and the noise reduction's
    /// lattices), nor for the kernels below. For a warm-up, when the photos to come are likely
    /// camera files.
    public static func prepareWorkTextures(gpu: GPU) throws {
        // A work area is at most √mostWorkPixels on a side, and up to 3 more to start on a lattice.
        let side = Int(Double(defaultWorkPixels).squareRoot()) + 4
        var need = RawTextures.Need()
        need.width = side
        need.height = side
        need.bayer = true
        need.reduces = true
        need.noise = (side, side)
        _ = try RawTextures.shared(gpu: gpu, need)
        // And the kernels of the noise reduction on every pixel (a dark photo's every picture, any
        // photo's at its own size), which a warm-up's small photo drawn for the screen doesn't run.
        let states = RawWork.noiseStates, levels = RawWork.noiseLevels
        let kernels: [(String, PixelFormat?)] = [
            ("noise_luma_guide", nil), ("noise_luma_finest", .rg32Float), ("noise_lattice_means", levels), ("noise_lattice_luma", .rg32Float),
            ("noise_lattice_gain", nil), ("noise_luma_return", .rg32Float), ("noise_lattice_chroma", states), ("noise_chroma_return", .rg32Float),
        ]
        for (name, format) in kernels { _ = try RawKernels.kernel(gpu, name, format: format) }
        _ = try RawKernels.kernel(gpu, "noise_end")
    }

    let file: RawFile
    let layout: RawDeveloper.Layout
    let codecs: RawCodecs
    private let lock = NSLock()
    private var decoded: RawDeveloper?
    /// What each graphics processor holds of the file.
    private var uploads: [ObjectIdentifier: RawUpload] = [:]

    public convenience init(data: Data, exposure: Double = 0, codecs: RawCodecs = RawCodecs()) throws {
        let opened: RawFile
        do {
            opened = try RawFile(data: data)
        } catch {
            // Keep the DNG reader's diagnostic if this isn't a supported camera container either.
            guard let camera = try? CameraFile.open(data) else { throw error }
            opened = camera
        }
        try self.init(file: opened, exposure: exposure, codecs: codecs)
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
            let started = DispatchTime.now().uptimeNanoseconds
            let made = try RawDeveloper(file: file, layout: layout, codecs: codecs)
            GPU.trace?("Raw: read the file's picture in \((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) ms (decoded in \(made.reading.decode) ms, surveyed in \(made.reading.survey) ms)")
            decoded = made
            return made
        }
    }

    /// Lets go of the decoded picture and of what every graphics processor holds of it, for when
    /// memory runs short; the next development decodes and uploads it again.
    public func letGo() {
        lock.withLock {
            decoded = nil
            file.releaseCameraSites()
            uploads = [:]
        }
        RawTextures.letGo()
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
        // The graphics processor holds the sensor now. The processor's copy of the picture is for
        // developments the kernels can't do, which decode it again if they come.
        if RawWork.Plan(developer: developer, values: values) != nil { developer.letGoOfPicture() }
        return made
    }

    public func recolouring(for settings: RenderPlan.RawDevelopment) throws -> (base: RenderPlan.RawDevelopment, matrix: [Float])? {
        try developer().recolouring(for: settings)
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
        let small = try developer.smallSettings(settings, k: k).map { try developer.values($0) }
        let work = try RawWork(gpu: gpu, upload: upload, developer: developer, values: values, plan: plan, k: k, small: small)
        let cores = work.cores(region, mostPixels: mostWorkPixels)
        // A style's tile at another balance carries the as-shot development's whole noise
        // reduction (RawDeveloper.carriesReduction); the as-shot one keeps it when it makes it.
        let reduces = values.reduction.lumaAmount > 0 || values.reduction.chromaAmount > 0
        let carries = reduces && developer.carriesReduction(k) && !developer.isLowLight
        let whole = try developedSize(at: scale).size
        do {
            if carries, let small {
                let maker = try RawWork(gpu: gpu, upload: upload, developer: developer, values: small, plan: RawWork.Plan(developer: developer, values: small) ?? plan, k: k)
                let key = maker.reductionKey
                var change = upload.keptReduction(key)
                if change == nil {
                    let makerCores = maker.cores(whole, mostPixels: mostWorkPixels)
                    try maker.prepare(for: makerCores, mostPixels: mostWorkPixels, commands: &commands)
                    let made = try maker.wholeChange()
                    for core in makerCores { try maker.recordReduction(core, keeping: made, commands: &commands) }
                    upload.keepReduction(made, for: key)
                    change = made
                }
                let ratio = SIMD3((0..<3).map { values.balance[$0] / small.balance[$0] })
                try work.prepareCarried(for: cores)
                for core in cores {
                    try work.record(
                        core, region: region, into: texture, at: origin, carried: RawWork.CarriedReduction(change: change!, ratio: ratio), commands: &commands)
                }
                return
            }
            let keeping = carries && region == whole && upload.keptReduction(work.reductionKey) == nil ? try work.wholeChange() : nil
            try work.prepare(for: cores, mostPixels: mostWorkPixels, commands: &commands)
            for core in cores {
                try work.record(core, region: region, into: texture, at: origin, keeping: keeping, commands: &commands)
            }
            if let keeping { upload.keepReduction(keeping, for: work.reductionKey) }
        } catch {
            // What the upload kept for these settings is made by work that won't run.
            upload.forgetNoise()
            throw error
        }
    }

    /// The CPU reference's development at 1/k, uploaded: for a file whose opcode lists ask for what
    /// the kernels don't do.
    private func developOnProcessor(
        _ region: PixelRect, k: Int, settings: RenderPlan.RawDevelopment, developer: RawDeveloper, gpu: GPU, into texture: Texture,
        at origin: (x: Int, y: Int), commands: inout Commands
    ) throws {
        let image = try developer.develop(settings, k: k)
        let gain = Float(pow(2, exposure))
        var pixels = [Float](repeating: 0, count: region.width * region.height * 4)
        for row in 0..<region.height {
            for column in 0..<region.width {
                let i = ((region.y + row) * image.width + region.x + column) * 3
                let j = (row * region.width + column) * 4
                pixels[j] = image.pixels[i] * gain
                pixels[j + 1] = image.pixels[i + 1] * gain
                pixels[j + 2] = image.pixels[i + 2] * gain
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

/// Only clipped photosites read the fine highlight field. Keep a span per sensor row so a
/// development can skip empty tiles and size the field around the highlights in the others.
struct ClippedRows {
    private let spans: [Range<Int>]

    init(bits: [UInt32], width: Int, height: Int, planes: Int) {
        let stride = width * planes
        spans = (0..<height).map { y in
            // Samples are packed continuously, so adjacent rows can share a word.
            let start = y * stride, end = start + stride
            let words = (start / 32)...((end - 1) / 32)
            func marked(_ i: Int) -> UInt32 {
                var word = bits[i]
                if i == words.lowerBound { word &= UInt32.max << (start % 32) }
                if i == words.upperBound { word &= UInt32.max >> (31 - (end - 1) % 32) }
                return word
            }
            guard let first = words.first(where: { marked($0) != 0 }),
                let last = words.last(where: { marked($0) != 0 }) else { return 0..<0 }
            let left = first * 32 + marked(first).trailingZeroBitCount
            let right = last * 32 + 31 - marked(last).leadingZeroBitCount
            return (left - start) / planes ..< (right - start) / planes + 1
        }
    }

    func covering(_ work: RawRect) -> RawRect? {
        var left = work.maxX, right = work.x, top = work.maxY, bottom = work.y
        for y in work.y..<work.maxY {
            let span = spans[y].clamped(to: work.x..<work.maxX)
            if span.isEmpty { continue }
            left = min(left, span.lowerBound)
            right = max(right, span.upperBound)
            top = min(top, y)
            bottom = y + 1
        }
        guard left < right else { return nil }
        return RawRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}

/// A file's picture on one graphics processor: the sensor's samples linearized with list 2 applied,
/// which samples clipped (one bit each, found before list 2), the highlight field's coarse sums
/// (they don't depend on the white balance), the textures developments take turns with, and the
/// noise reduction's small picture and coarse correction for the last settings at each working
/// scale.
final class RawUpload: @unchecked Sendable {
    /// What the noise reduction's small picture (no `reduction`) or its coarse correction were made
    /// for: at the working scale `scale`, its blocks starting at `origin` (RawWork.workingScale and
    /// blockOrigin).
    struct NoiseKey: Equatable {
        var balance: [Float]
        var knee: Float
        /// The demosaic's green blend (RawDeveloper.Values.greenBlend), which colour noise
        /// reduction changes.
        var greenBlend: SIMD2<Float>
        var reduction: NoiseReduction.Parameters?
        var scale: Int
        var origin: [Int]
        /// A correction carried from another balance (RawDeveloper.smallSettings).
        var carried = false
        /// The noise reduction whose colour was reduced inside the demosaic of the picture these
        /// are made from (RawWork.colourInDemosaic), which changes that picture.
        var colour: NoiseReduction.Parameters? = nil

        /// Where a correction is kept: the one made and the one carried from it each have their own.
        var slot: Int { scale * 2 + (carried ? 1 : 0) }
    }

    /// r16Float for a Bayer mosaic, rgba16Float (three planes) otherwise, over the active area.
    let sensor: Texture
    let clips: Buffer
    let clipped: ClippedRows?
    /// Highlights.fieldSums' coarse part: the cells' votes averaged in blocks and blurred there;
    /// nil when nothing clipped.
    private(set) var coarse: Texture?
    private let lock = NSLock()
    /// The small picture and the correction for the last settings at each working scale (previews
    /// at two scales and an export at the photo's own take turns), and the last correction carried
    /// to another balance at each, made into the commands of the development that first needed
    /// them (which run before any later development's).
    private var small: [Int: (key: NoiseKey, texture: Texture)] = [:]
    private var correction: [Int: (key: NoiseKey, texture: Texture)] = [:]
    /// The whole picture's noise reduction (each block's change) for the last settings at each
    /// working scale, which tiles at other balances carry (RawDeveloper.carriesReduction).
    private var reduction: [Int: (key: NoiseKey, texture: Texture)] = [:]
    /// The whole picture's reduced cells for the last settings that reduce the colour inside the
    /// demosaic (RawWork.colourInDemosaic).
    private var cells: (key: NoiseKey, texture: Texture)?

    init(gpu: GPU, developer: RawDeveloper, values: RawDeveloper.Values) throws {
        let n = developer.negative
        let w = n.activeArea.width, h = n.activeArea.height
        // Half floats, as the reference keeps the sensor: one channel for a mosaic, four (the last
        // unused) for three planes.
        let channels = n.planes == 1 ? 1 : 4
        let started = DispatchTime.now().uptimeNanoseconds
        let picture = try gpu.texture(width: w, height: h, format: n.planes == 1 ? .r16Float : .rgba16Float, label: "raw sensor")
        let made = DispatchTime.now().uptimeNanoseconds
        var uploading: UInt64 = 0
        let (bits, any) = try developer.halfSensor(channels: channels) { rows, halves in
            let writing = DispatchTime.now().uptimeNanoseconds
            try gpu.write(UnsafeRawBufferPointer(halves), rowBytes: w * channels * 2, to: picture, region: PixelRect(x: 0, y: rows.lowerBound, width: w, height: rows.count))
            uploading += DispatchTime.now().uptimeNanoseconds - writing
        }
        let now = DispatchTime.now().uptimeNanoseconds
        GPU.trace?(
            "Raw: sensor linearized\(n.opcodes2.isEmpty ? "" : " with list 2") and uploaded in \((now - started) / 1_000_000) ms (texture made in \((made - started) / 1_000_000) ms, uploading \(uploading / 1_000_000) ms)")
        sensor = picture
        clipped = any ? ClippedRows(bits: bits, width: w, height: h, planes: n.planes) : nil
        let flags = try gpu.buffer(bytes: bits.count * 4, label: "raw clipped samples")
        try bits.withUnsafeBytes { try gpu.write($0, to: flags) }
        clips = flags
        if any { coarse = try RawField(developer: developer, values: values).coarse(gpu: gpu, sensor: picture, clips: flags) }
    }

    /// The small picture (`key.reduction` nil) or the correction kept for `key`.
    func kept(_ key: NoiseKey) -> Texture? {
        lock.withLock {
            let found = key.reduction == nil ? small[key.scale] : correction[key.slot]
            return found?.key == key ? found?.texture : nil
        }
    }

    func keep(_ texture: Texture, for key: NoiseKey) {
        lock.withLock {
            if key.reduction == nil { small[key.scale] = (key, texture) } else { correction[key.slot] = (key, texture) }
        }
    }

    /// Lets go of the small pictures and the corrections (the work that makes one won't run).
    func forgetNoise() {
        lock.withLock {
            small = [:]
            correction = [:]
            reduction = [:]
            cells = nil
        }
    }

    func keptReduction(_ key: NoiseKey) -> Texture? {
        lock.withLock { reduction[key.scale].flatMap { $0.key == key ? $0.texture : nil } }
    }

    func keepReduction(_ texture: Texture, for key: NoiseKey) {
        lock.withLock { reduction[key.scale] = (key, texture) }
    }

    func keptCells(_ key: NoiseKey) -> Texture? {
        lock.withLock { cells.flatMap { $0.key == key ? $0.texture : nil } }
    }

    func keepCells(_ texture: Texture, for key: NoiseKey) {
        lock.withLock { cells = (key, texture) }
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

extension RawSource {
    /// A small made-up camera file laid out as phones write theirs (a 16-bit mosaic of 10-bit
    /// samples, a black level), for developing once at launch so the kernels a first photo needs are
    /// compiled before one is opened.
    public static func madeUpFile(width: Int = 1536, height: Int = 1152) -> Data {
        var writer = DNGWriter(width: width, height: height)
        writer.black = 64
        writer.white = 1023
        writer.make = "Oscuru"
        writer.model = "Warm-up"
        var samples = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                // A corner clipped, as bright skies and lamps are, for the highlight field's kernels.
                samples[y * width + x] = x < width / 8 && y < height / 8 ? 1023 : UInt16(64 + (x * 900 / width + y * 50 / height) % 960)
            }
        }
        return writer.data(samples: samples)
    }
}

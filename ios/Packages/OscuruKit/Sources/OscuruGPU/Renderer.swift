import Foundation
import OscuruCore

/// A grey picture over the output frame from the platform: a subject, people, object or sky
/// matte, or the depth estimate (0 nearest, 1 farthest). Sampled as `ReferenceMatte.sample`, so it
/// can be any size.
public final class Matte: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let values: [Float]

    public init(width: Int, height: Int, values: [Float]) {
        precondition(width > 0 && height > 0 && values.count == width * height, "a matte needs width × height values")
        self.width = width
        self.height = height
        self.values = values
    }
}

/// What a photo gives its masks (`ReferenceRenderer.MaskInputs`): the platform's matte for an area,
/// or nil when it found nothing (the area is then empty), and the depth estimate.
public struct MaskMattes {
    public var matte: (MaskArea) -> Matte?
    public var depth: Matte?

    public init(matte: @escaping (MaskArea) -> Matte? = { _ in nil }, depth: Matte? = nil) {
        self.matte = matte
        self.depth = depth
    }
}

/// Runs `RenderPlan`s on the graphics processor, matching `ReferenceRenderer` stage by stage.
///
/// Each run of per-pixel stages between two spatial ones is a single kernel (`render.wgsl`), so a
/// picture is read and written once per spatial stage. Spatial stages work out their fields first:
/// on the coarse tier (the stage's input area-averaged to `proxyEdge`) or, past twice `proxyEdge`,
/// from a first pass of the whole plan at twice the coarse tier's size; on the detail tier from
/// the stage's input itself.
public final class Renderer: @unchecked Sendable {
    public let gpu: GPU

    private let lock = NSLock()
    private var kernels: [String: Kernel] = [:]
    /// Bound where a kernel's input is not used.
    let nothing: Texture
    let noMasks: Texture
    let noData: Buffer

    public init(gpu: GPU) throws {
        self.gpu = gpu
        nothing = try gpu.texture(width: 1, height: 1, format: .rgba16Float, label: "nothing")
        noMasks = try gpu.textureArray(width: 1, height: 1, layers: 1, format: .rgba16Float, label: "no masks")
        noData = try gpu.buffer(bytes: 16, label: "nothing")
    }

    /// What a render leaves.
    public enum Output: Equatable, Sendable {
        /// Encoded in the plan's output space (`ReferenceRenderer.render`): 8-bit for the screen and
        /// files, or half or full floats.
        case encoded(PixelFormat)
        /// Display-light linear ProPhoto in full floats, before the output stage (`ReferenceRenderer.renderLinear`).
        case linear
    }

    /// Renders `plan` over the photo `source` develops into a `width` × `height` picture.
    public func render(
        _ plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes: MaskMattes = MaskMattes(), output: Output = .encoded(.rgba8Unorm)
    ) throws -> Texture {
        guard width > 0, height > 0 else { throw GPUError.invalid("a picture of \(width) × \(height)") }
        try source.prepare(gpu: gpu)
        var commands = Commands()
        let coarse = try firstPass(plan, source: source, width: width, height: height, mattes: mattes, commands: &commands)
        let pass = try RenderPass(renderer: self, plan: plan, source: source, width: width, height: height, mattes: mattes, output: output)
        let image = try pass.execute(region: pass.bounds, coarse: coarse, commands: &commands).0
        try gpu.run(commands, label: "render")
        return image
    }

    /// Every mask of `plan` over a `width` × `height` frame, four to a layer of an rgba16float
    /// array (mask m in layer m / 4, channel m % 4): what a mask's preview shows.
    public func masks(_ plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes: MaskMattes = MaskMattes()) throws -> Texture {
        guard width > 0, height > 0 else { throw GPUError.invalid("a picture of \(width) × \(height)") }
        try source.prepare(gpu: gpu)
        var commands = Commands()
        let coarse = try firstPass(plan, source: source, width: width, height: height, mattes: mattes, commands: &commands)
        let pass = try RenderPass(renderer: self, plan: plan, source: source, width: width, height: height, mattes: mattes, output: .linear)
        var record = RenderPass.CoarseRecord()
        let developed = try pass.develop(pass.bounds, commands: &commands)
        let masks = try pass.maskWeights(pass.bounds, developed: developed, coarse: coarse, record: &record, commands: &commands)
        try gpu.run(commands, label: "masks")
        return masks
    }

    /// For a frame longer than twice the coarse tier, the coarse-tier fields from a pass of the
    /// whole plan at exactly twice the coarse tier's size, so its coarse pictures are 2 × 2
    /// averages on the same grid; nil for a smaller frame, which gives its own.
    func firstPass(_ plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes: MaskMattes, commands: inout Commands) throws -> RenderPass.CoarseRecord? {
        guard Swift.max(width, height) > 2 * plan.proxyEdge else { return nil }
        let (pw, ph) = ReferenceRenderer.proxySize(width: width, height: height, edge: plan.proxyEdge)
        let first = try RenderPass(renderer: self, plan: plan, source: source, width: 2 * pw, height: 2 * ph, mattes: mattes, output: .linear)
        return try first.execute(region: first.bounds, coarse: nil, commands: &commands).1
    }

    /// A kernel of OscuruGPU's library, compiled once.
    func kernel(_ file: String, _ entry: String, format: PixelFormat? = nil) throws -> Kernel {
        let key = "\(file).\(entry).\(format?.wgsl ?? "")"
        if let kernel = lock.withLock({ kernels[key] }) { return kernel }
        let kernel = try gpu.kernel(file: file, entry: entry, constants: format.map { ["FORMAT": $0.wgsl] } ?? [:])
        lock.withLock { kernels[key] = kernel }
        return kernel
    }
}

/// One render of a plan at one frame size: the plan written for the graphics processor, uploaded,
/// and the work it records for a region of the frame.
final class RenderPass {
    let renderer: Renderer
    var gpu: GPU { renderer.gpu }
    let plan: RenderPlan
    let source: SceneSource
    let frame: (width: Int, height: Int)
    let output: Renderer.Output
    /// The developed image is averaged in blocks of k × k before it is resampled.
    let k: Int
    let geometry: UInt32
    let main: RenderRun
    let current: RenderRun?
    let original: RenderRun?
    let masks: [MaskEntry]
    /// Per layer of the masks texture, the word offset of its masks' offsets.
    let layers: [UInt32]
    let matteTable: UInt32
    let data: Buffer
    let mattes: Buffer

    struct MaskEntry {
        let offset: UInt32
        let mask: Mask
        /// Its layer among the masks worked out on the coarse tier, or nil.
        let coarseLayer: Int?
    }

    /// A spatial stage's fields from the coarse tier, by the stage's index in its run.
    enum StageFields {
        case adaptiveTone(base: Texture, clarity: Texture?, veil: Texture?)
        case halation(glow: Texture)
    }

    /// The coarse-tier fields a pass worked out (or was given), for each run, and the measured
    /// pictures on the coarse tier: what a first pass hands to the frame's own pass.
    struct CoarseRecord {
        var main: [Int: StageFields] = [:]
        var current: [Int: StageFields] = [:]
        var original: [Int: StageFields] = [:]
        var currentMeasured: Texture?
        var originalMeasured: Texture?
    }

    var bounds: PixelRect { PixelRect(x: 0, y: 0, width: frame.width, height: frame.height) }
    var longEdge: Double { Double(Swift.max(frame.width, frame.height)) }

    init(renderer: Renderer, plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes given: MaskMattes, output: Renderer.Output) throws {
        self.renderer = renderer
        self.plan = plan
        self.source = source
        self.output = output
        frame = (width, height)
        let geometryStage = plan.stages.lazy.compactMap { stage -> RenderPlan.Geometry? in
            if case .geometry(let geometry) = stage { return geometry }
            return nil
        }.first ?? RenderPlan.Geometry(outputAspect: Double(width) / Double(height), homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])
        k = ReferenceRenderer.blockSize(geometryStage, sourceWidth: source.width, sourceHeight: source.height, width: width, height: height)
        var program = RenderProgram()
        geometry = program.geometry(geometryStage, sourceWidth: source.width, sourceHeight: source.height, k: k)

        // The platform's mattes, each uploaded once.
        var matteList: [Matte] = []
        func index(of matte: Matte?) -> UInt32 {
            guard let matte else { return RenderProgram.none }
            if let found = matteList.firstIndex(where: { $0 === matte }) { return UInt32(found) }
            matteList.append(matte)
            return UInt32(matteList.count - 1)
        }
        let depth = index(of: given.depth)
        var entries: [MaskEntry] = []
        var coarseLayers = 0
        for maskPlan in plan.masks {
            let mask = maskPlan.mask
            var layer: Int?
            if mask.grow != 0 || mask.refine > 0 {
                layer = coarseLayers
                coarseLayers += 1
            }
            let at = program.mask(mask, coarseLayer: layer, depth: depth) { index(of: given.matte($0)) }
            entries.append(MaskEntry(offset: at, mask: mask, coarseLayer: layer))
        }
        masks = entries
        layers = stride(from: 0, to: entries.count, by: 4).map { first in
            let at = program.offset
            for entry in entries[first..<Swift.min(first + 4, entries.count)] { program.uint(entry.offset) }
            return at
        }
        matteTable = program.offset
        var matteValues: [Float] = []
        for matte in matteList {
            program.uint(matteValues.count)
            program.uint(matte.width)
            program.uint(matte.height)
            matteValues += matte.values
        }

        let ending: RenderRun.Ending
        switch output {
        case .linear: ending = .linear
        case .encoded: ending = .output(plan.output.space)
        }
        main = program.run(plan.stages, frame: frame, locals: true, masks: plan.masks.count, ending: ending)
        func measures(_ mask: Mask) -> Bool { mask.luminance != nil || mask.color != nil || mask.refine > 0 }
        current = plan.masks.contains { measures($0.mask) && $0.mask.measure != "original" }
            ? program.run(ReferenceRenderer.measurementStages(plan, original: false), frame: frame, locals: false, masks: 0, ending: .measure) : nil
        original = plan.masks.contains { measures($0.mask) && $0.mask.measure == "original" }
            ? program.run(ReferenceRenderer.measurementStages(plan, original: true), frame: frame, locals: false, masks: 0, ending: .measure) : nil

        let gpu = renderer.gpu
        let data = try gpu.buffer(bytes: program.words.count * 4, label: "plan")
        try program.words.withUnsafeBytes { try gpu.write($0, to: data) }
        self.data = data
        if matteValues.isEmpty {
            mattes = renderer.noData
        } else {
            let mattes = try gpu.buffer(bytes: matteValues.count * 4, label: "mattes")
            try matteValues.withUnsafeBytes { try gpu.write($0, to: mattes) }
            self.mattes = mattes
        }
    }

    // MARK: Running

    /// Records the render of `region` of the frame. Without `coarse` (from a first pass), the region
    /// must be the whole frame, whose own pictures give the coarse tier. Returns the picture and the
    /// coarse-tier fields it used.
    func execute(region: PixelRect, coarse: CoarseRecord?, commands: inout Commands) throws -> (Texture, CoarseRecord) {
        guard coarse != nil || region == bounds else { throw GPUError.invalid("a part of a frame needs its coarse tier from a first pass") }
        var record = CoarseRecord()
        let developed = try develop(region, commands: &commands)
        let maskTexture = try maskWeights(region, developed: developed, coarse: coarse, record: &record, commands: &commands)
        let final: PixelFormat
        switch output {
        case .linear: final = .rgba32Float
        case .encoded(let format): final = format
        }
        let image = try run(main, region: region, developed: developed, masks: maskTexture, coarse: coarse?.main, record: &record.main, final: final, commands: &commands)
        return (image, record)
    }

    /// Every mask over `region`, four to a layer (mask m in layer m / 4, channel m % 4); a
    /// placeholder when the plan has none.
    func maskWeights(
        _ region: PixelRect, developed: (texture: Texture, origin: (x: Int, y: Int)), coarse: CoarseRecord?, record: inout CoarseRecord,
        commands: inout Commands
    ) throws -> Texture {
        guard !masks.isEmpty else { return renderer.noMasks }
        let currentMeasured = try current.map {
            try run($0, region: region, developed: developed, masks: renderer.noMasks, coarse: coarse?.current, record: &record.current, final: .rgba32Float, commands: &commands)
        }
        let originalMeasured = try original.map {
            try run($0, region: region, developed: developed, masks: renderer.noMasks, coarse: coarse?.original, record: &record.original, final: .rgba32Float, commands: &commands)
        }
        let coarseMasks = try self.coarseMasks(current: currentMeasured, original: originalMeasured, coarse: coarse, record: &record, commands: &commands)
        return try compose(region, current: currentMeasured, original: originalMeasured, coarseMasks: coarseMasks, commands: &commands)
    }

    /// The developed image, block-averaged, where `region` takes it from.
    func develop(_ region: PixelRect, commands: inout Commands) throws -> (texture: Texture, origin: (x: Int, y: Int)) {
        let blocks = PixelRect(x: 0, y: 0, width: (source.width + k - 1) / k, height: (source.height + k - 1) / k)
        let texture = try gpu.texture(width: blocks.width, height: blocks.height, format: .rgba16Float, label: "developed")
        try source.develop(blocks, scale: 1 / Double(k), settings: plan.raw, gpu: gpu, into: texture, at: (0, 0), commands: &commands)
        return (texture, (blocks.x, blocks.y))
    }

    /// Records a run's segments over `region`: each spatial stage's fields, then the fused kernel.
    func run(
        _ run: RenderRun, region: PixelRect, developed: (texture: Texture, origin: (x: Int, y: Int)), masks: Texture, coarse: [Int: StageFields]?,
        record: inout [Int: StageFields], final: PixelFormat, commands: inout Commands
    ) throws -> Texture {
        var input: Texture?
        for (index, segment) in run.segments.enumerated() {
            let nothing = renderer.nothing
            var (coarse0, coarse1, coarse2, fine0, fine1) = (nothing, nothing, nothing, nothing, nothing)
            if let spatial = segment.spatial {
                guard let input else { throw GPUError.invalid("a spatial stage without a picture before it") }
                switch spatial {
                case .adaptiveTone(let stage, let tone, let clarity, let texture, let dehaze):
                    let fields: StageFields
                    if let given = coarse?[stage] {
                        fields = given
                    } else {
                        fields = try adaptiveToneFields(try proxy(input, commands: &commands), tone, clarity: clarity, dehaze: dehaze, commands: &commands)
                    }
                    record[stage] = fields
                    guard case .adaptiveTone(let base, let blurred, let veil) = fields else { throw GPUError.invalid("the adaptive tone's fields are missing") }
                    coarse0 = base
                    coarse1 = blurred ?? nothing
                    coarse2 = veil ?? nothing
                    if texture {
                        let l = try extract(input, .logLuminance, format: .r32Float, commands: &commands)
                        fine0 = try blur(l, sigma: tone.textureRadius * longEdge, format: .r32Float, commands: &commands)
                    }
                case .detail(let detail, let smoothing):
                    let y = try extract(input, .luminance, format: .r32Float, commands: &commands)
                    fine0 = try blur(y, sigma: detail.radius * longEdge, format: .r32Float, commands: &commands)
                    if smoothing {
                        fine1 = try guided(y, guide: y, radius: Swift.max(1, Int((3 * detail.radius * longEdge).rounded())), epsilon: 0.0025, commands: &commands)
                    }
                case .halation(let stage, let halation):
                    let glow: Texture
                    if case .halation(let given)? = coarse?[stage] {
                        glow = given
                    } else {
                        let proxy = try self.proxy(input, commands: &commands)
                        let bright = try extract(proxy, .bright, threshold: halation.threshold, format: .r32Float, commands: &commands)
                        glow = try blur(bright, sigma: halation.radius * Double(Swift.max(proxy.width, proxy.height)), format: .r32Float, commands: &commands)
                    }
                    record[stage] = .halation(glow: glow)
                    coarse0 = glow
                }
            }
            let last = index == run.segments.count - 1
            let out = try gpu.texture(width: region.width, height: region.height, format: last ? final : .rgba32Float, label: "picture")
            var params = Params()
            params.rect(out.bounds)
            params.ivec2(region.x, region.y)
            params.ivec2(frame.width, frame.height)
            params.ivec2(developed.origin.x, developed.origin.y)
            params.uint(Int(segment.opStart))
            params.uint(segment.opCount)
            params.uint(input == nil ? 1 : 0)
            params.uint(Int(geometry))
            commands.dispatch(
                try renderer.kernel("render", "run", format: out.format), over: out.bounds,
                [
                    .params(params), .buffer(data), .texture(input ?? developed.texture), .texture(masks), .texture(coarse0), .texture(coarse1),
                    .texture(coarse2), .texture(fine0), .texture(fine1), .storage(out),
                ])
            input = out
        }
        guard let input else { throw GPUError.invalid("a run without segments") }
        return input
    }

    /// The adaptive tone's coarse-tier fields: the guided filter's A and B of log luminance with
    /// itself, its blur for clarity, and the blurred least and greatest channels for dehaze.
    func adaptiveToneFields(_ proxy: Texture, _ tone: RenderPlan.AdaptiveTone, clarity: Bool, dehaze: Bool, commands: inout Commands) throws -> StageFields {
        let edge = Double(Swift.max(proxy.width, proxy.height))
        let l = try extract(proxy, .logLuminance, format: .r32Float, commands: &commands)
        let base = try guided(l, guide: l, radius: Swift.max(1, Int((tone.baseRadius * edge).rounded())), epsilon: 0.25, commands: &commands)
        let blurred = clarity ? try blur(l, sigma: tone.clarityRadius * edge, format: .r32Float, commands: &commands) : nil
        var veil: Texture?
        if dehaze {
            let extremes = try extract(proxy, .extremes, format: .rgba32Float, commands: &commands)
            veil = try blur(extremes, sigma: tone.veilRadius * edge, format: .rgba32Float, commands: &commands)
        }
        return .adaptiveTone(base: base, clarity: blurred, veil: veil)
    }

    // MARK: Masks

    /// The masks that grow, shrink or snap to edges, worked out on the coarse tier: one layer each,
    /// holding the guided filter's A and B (A = 0 when the mask only grows or shrinks).
    func coarseMasks(current: Texture?, original: Texture?, coarse: CoarseRecord?, record: inout CoarseRecord, commands: inout Commands) throws -> Texture? {
        let entries = masks.filter { $0.coarseLayer != nil }
        guard !entries.isEmpty else { return nil }
        let (pw, ph) = ReferenceRenderer.proxySize(width: frame.width, height: frame.height, edge: plan.proxyEdge)
        let currentProxy = try coarse?.currentMeasured ?? current.map { try areaResample($0, width: pw, height: ph, commands: &commands) }
        let originalProxy = try coarse?.originalMeasured ?? original.map { try areaResample($0, width: pw, height: ph, commands: &commands) }
        record.currentMeasured = currentProxy
        record.originalMeasured = originalProxy
        let measured = (currentProxy != nil ? 1 : 0) | (originalProxy != nil ? 2 : 0)
        let array = try gpu.textureArray(width: pw, height: ph, layers: entries.count, format: .rgba32Float, label: "coarse masks")
        for entry in entries {
            let mask = entry.mask
            let weights = try gpu.texture(width: pw, height: ph, format: .r32Float, label: "coarse mask")
            var params = Params()
            params.rect(weights.bounds)
            params.ivec2(pw, ph)
            params.uint(Int(entry.offset))
            params.uint(Int(matteTable))
            params.uint(measured)
            commands.dispatch(
                try renderer.kernel("mask_evaluate", "mask_evaluate"), over: weights.bounds,
                [
                    .params(params), .buffer(data), .buffer(mattes), .texture(currentProxy ?? renderer.nothing), .texture(originalProxy ?? renderer.nothing),
                    .storage(weights),
                ])
            var values = weights
            if mask.grow != 0 {
                values = try morphology(values, radius: abs(mask.grow) * Double(Swift.max(pw, ph)), grow: mask.grow > 0, commands: &commands)
            }
            let coefficients: Texture
            if mask.refine > 0, let measuredProxy = mask.measure == "original" ? originalProxy : currentProxy {
                // EdgeSnap's guided filter on the coarse tier, guided by the measured luma.
                let strength = Swift.min(1, mask.refine)
                let radius = Swift.max(1, Int(((0.006 + 0.03 * strength) * Double(Swift.max(pw, ph))).rounded()))
                let guide = try extract(measuredProxy, .luma, format: .r32Float, commands: &commands)
                coefficients = try guided(values, guide: guide, radius: radius, epsilon: 0.001, commands: &commands)
            } else {
                coefficients = try extract(values, .coefficients, format: .rgba32Float, commands: &commands)
            }
            commands.copy(coefficients, to: array, layer: entry.coarseLayer!)
        }
        return array
    }

    /// Every mask over `region`, four to a layer.
    func compose(_ region: PixelRect, current: Texture?, original: Texture?, coarseMasks: Texture?, commands: inout Commands) throws -> Texture {
        let texture = try gpu.textureArray(width: region.width, height: region.height, layers: layers.count, format: .rgba16Float, label: "masks")
        for (layer, list) in layers.enumerated() {
            var params = Params()
            params.rect(PixelRect(x: 0, y: 0, width: region.width, height: region.height))
            params.ivec2(region.x, region.y)
            params.ivec2(frame.width, frame.height)
            params.uint(Int(list))
            params.uint(Swift.min(4, masks.count - 4 * layer))
            params.uint(layer)
            params.uint(Int(matteTable))
            params.uint((current != nil ? 1 : 0) | (original != nil ? 2 : 0))
            commands.dispatch(
                try renderer.kernel("mask_compose", "mask_compose"), width: region.width, height: region.height,
                [
                    .params(params), .buffer(data), .buffer(mattes), .texture(current ?? renderer.nothing), .texture(original ?? renderer.nothing),
                    .texture(coarseMasks ?? renderer.noMasks), .storage(texture),
                ])
        }
        return texture
    }

    // MARK: Spatial primitives

    /// The whole frame's picture area-averaged to the coarse tier.
    func proxy(_ picture: Texture, commands: inout Commands) throws -> Texture {
        let (pw, ph) = ReferenceRenderer.proxySize(width: picture.width, height: picture.height, edge: plan.proxyEdge)
        return try areaResample(picture, width: pw, height: ph, commands: &commands)
    }

    /// `ReferenceRenderer.areaResample`: rows, then columns, in full floats.
    func areaResample(_ source: Texture, width: Int, height: Int, commands: inout Commands) throws -> Texture {
        let rows = try gpu.texture(width: width, height: source.height, format: .rgba32Float, label: "area rows")
        var across = Params()
        across.rect(rows.bounds)
        across.int(source.width)
        across.int(width)
        commands.dispatch(try renderer.kernel("area", "area_rows"), over: rows.bounds, [.params(across), .texture(source), .storage(rows)])
        let out = try gpu.texture(width: width, height: height, format: .rgba32Float, label: "area")
        var down = Params()
        down.rect(out.bounds)
        down.int(source.height)
        down.int(height)
        commands.dispatch(try renderer.kernel("area", "area_columns"), over: out.bounds, [.params(down), .texture(rows), .storage(out)])
        return out
    }

    /// `ReferenceRenderer.blur`: σ below a quarter pixel leaves the picture as it is.
    func blur(_ source: Texture, sigma: Double, format: PixelFormat, commands: inout Commands) throws -> Texture {
        guard sigma >= 0.25 else { return source }
        let reach = Swift.max(1, Int((3 * sigma).rounded(.up)))
        let kernel = (-reach...reach).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let total = kernel.reduce(0, +)
        let weights = kernel.map { Float($0 / total) }
        let buffer = try gpu.buffer(bytes: weights.count * 4, label: "blur weights")
        try weights.withUnsafeBytes { try gpu.write($0, to: buffer) }
        var params = Params()
        params.rect(source.bounds)
        params.int(reach)
        let rows = try gpu.texture(width: source.width, height: source.height, format: format, label: "blur rows")
        commands.dispatch(try renderer.kernel("blur", "blur_rows", format: format), over: rows.bounds, [.params(params), .texture(source), .buffer(buffer), .storage(rows)])
        let out = try gpu.texture(width: source.width, height: source.height, format: format, label: "blur")
        commands.dispatch(try renderer.kernel("blur", "blur_columns", format: format), over: out.bounds, [.params(params), .texture(rows), .buffer(buffer), .storage(out)])
        return out
    }

    /// `EdgeSnap.boxMean` of every channel, in full floats.
    func boxMean(_ source: Texture, radius: Int, commands: inout Commands) throws -> Texture {
        var params = Params()
        params.rect(source.bounds)
        params.int(radius)
        let rows = try gpu.texture(width: source.width, height: source.height, format: .rgba32Float, label: "box rows")
        commands.dispatch(try renderer.kernel("box", "box_rows"), over: rows.bounds, [.params(params), .texture(source), .storage(rows)])
        let out = try gpu.texture(width: source.width, height: source.height, format: .rgba32Float, label: "box")
        commands.dispatch(try renderer.kernel("box", "box_columns"), over: out.bounds, [.params(params), .texture(rows), .storage(out)])
        return out
    }

    /// `ReferenceRenderer.guidedCoefficients`: the box means of a and b, as x and y.
    func guided(_ values: Texture, guide: Texture, radius: Int, epsilon: Double, commands: inout Commands) throws -> Texture {
        var params = Params()
        params.rect(values.bounds)
        let terms = try gpu.texture(width: values.width, height: values.height, format: .rgba32Float, label: "guided terms")
        commands.dispatch(try renderer.kernel("guided", "guided_terms"), over: terms.bounds, [.params(params), .texture(guide), .texture(values), .storage(terms)])
        let means = try boxMean(terms, radius: radius, commands: &commands)
        var coefficients = Params()
        coefficients.rect(values.bounds)
        coefficients.float(epsilon)
        let ab = try gpu.texture(width: values.width, height: values.height, format: .rgba32Float, label: "guided coefficients")
        commands.dispatch(try renderer.kernel("coefficients", "guided_coefficients"), over: ab.bounds, [.params(coefficients), .texture(means), .storage(ab)])
        return try boxMean(ab, radius: radius, commands: &commands)
    }

    /// The fields `extract.wgsl` works out from a picture.
    enum Field: Int {
        case logLuminance = 0
        case extremes = 1
        case bright = 2
        case luminance = 3
        case luma = 4
        case coefficients = 5
    }

    func extract(_ source: Texture, _ field: Field, threshold: Double = 0, format: PixelFormat, commands: inout Commands) throws -> Texture {
        var params = Params()
        params.rect(source.bounds)
        params.uint(field.rawValue)
        params.float(threshold)
        let out = try gpu.texture(width: source.width, height: source.height, format: format, label: "field")
        commands.dispatch(try renderer.kernel("extract", "extract", format: format), over: out.bounds, [.params(params), .texture(source), .storage(out)])
        return out
    }

    /// `ReferenceRenderer.morphology`: the greatest (grow) or least value within a disc of `radius`
    /// pixels, through a sparse table of each row's windows.
    func morphology(_ values: Texture, radius: Double, grow: Bool, commands: inout Commands) throws -> Texture {
        let reach = Int(radius)
        guard reach > 0 else { return values }
        let (width, height) = (values.width, values.height)
        var widths: [Int32] = []
        for dy in -reach...reach {
            var half = -1
            for dx in 0...reach where Double(dx * dx + dy * dy) <= radius * radius { half = dx }
            widths.append(Int32(half))
        }
        var levels = 1
        while 1 << levels <= Swift.min(width, 2 * reach + 1) { levels += 1 }
        let table = try gpu.buffer(bytes: levels * width * height * 4, label: "sparse table")
        let widthBuffer = try gpu.buffer(bytes: widths.count * 4, label: "disc rows")
        try widths.withUnsafeBytes { try gpu.write($0, to: widthBuffer) }
        var initial = Params()
        initial.rect(values.bounds)
        commands.dispatch(try renderer.kernel("morph_init", "morph_init"), over: values.bounds, [.params(initial), .texture(values), .buffer(table)])
        for level in 1..<levels {
            var params = Params()
            params.rect(values.bounds)
            params.int(level)
            params.uint(grow ? 1 : 0)
            commands.dispatch(try renderer.kernel("morph_level", "morph_level"), over: values.bounds, [.params(params), .buffer(table)])
        }
        var query = Params()
        query.rect(values.bounds)
        query.int(reach)
        query.uint(grow ? 1 : 0)
        let out = try gpu.texture(width: width, height: height, format: .r32Float, label: "morphology")
        commands.dispatch(
            try renderer.kernel("morph_query", "morph_query"), over: out.bounds, [.params(query), .buffer(table), .buffer(widthBuffer), .storage(out)])
        return out
    }
}

extension PixelFormat {
    /// The format's name in WGSL.
    var wgsl: String {
        switch self {
        case .rgba8Unorm: "rgba8unorm"
        case .r8Unorm: "r8unorm"
        case .rgba16Float: "rgba16float"
        case .rgba32Float: "rgba32float"
        case .r32Float: "r32float"
        case .rg32Float: "rg32float"
        }
    }
}

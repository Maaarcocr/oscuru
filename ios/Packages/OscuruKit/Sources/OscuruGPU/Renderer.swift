import Foundation
import OscuruCore

/// A grey picture over the output frame from the platform: a subject, people, object or sky
/// matte, or the depth estimate (0 nearest, 1 farthest). Sampled as `ReferenceMatte.sample`, so it
/// can be any size.
public final class Matte: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let values: [Float]
    /// Whether the model found anything: some of the matte reaches `ReferenceRenderer.foundMatte`.
    /// Decided on the matte as the model gave it, over the whole photo, and kept by the mattes
    /// framed from it (`framed(through:)`), so a subject cropped out of the frame is still found and
    /// its background is the whole frame.
    public let found: Bool

    /// `found`, unless given, is worked out from `values`.
    public init(width: Int, height: Int, values: [Float], found: Bool? = nil) {
        precondition(width > 0 && height > 0 && values.count == width * height, "a matte needs width × height values")
        self.width = width
        self.height = height
        self.values = values
        self.found = found ?? values.contains { $0 >= ReferenceRenderer.foundMatte }
    }
}

/// What a photo gives its masks (`ReferenceRenderer.MaskInputs`): the platform's matte for an area,
/// or nil when it found nothing, and the depth estimate. A subject, people, object or sky area
/// whose matte is nil or not `found` is empty, inverted or not.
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

    /// Bound where a kernel's input is not used.
    let nothing: Texture
    let noMasks: Texture
    let noData: Buffer
    /// The textures renders have finished with, for later renders (`TexturePool`).
    let pool: TexturePool
    /// The platform's mattes as recent renders framed them, for the renders after.
    public let framedMattes = FramedMattes()
    /// The mattes recent renders uploaded, by the framed mattes they hold.
    let uploadedMattes = UploadedMattes()

    public init(gpu: GPU) throws {
        self.gpu = gpu
        pool = TexturePool()
        nothing = try gpu.texture(width: 1, height: 1, format: .rgba16Float, label: "nothing")
        noMasks = try gpu.textureArray(width: 1, height: 1, layers: 1, format: .rgba16Float, label: "no masks")
        noData = try gpu.buffer(bytes: 16, label: "nothing")
    }

    /// Lets go of what is kept for later renders (textures, framed mattes, the buffers pictures
    /// are read back into): for when memory runs short.
    public func letGo() {
        pool.empty()
        framedMattes.letGo()
        uploadedMattes.letGo()
        gpu.letGo()
    }

    /// What the textures kept for later renders hold, in bytes.
    public var keptBytes: Int { pool.idleBytes }

    /// What a render leaves.
    public enum Output: Equatable, Sendable {
        /// Encoded in the plan's output space (`ReferenceRenderer.render`): 8-bit for the screen and
        /// files, or half or full floats.
        case encoded(PixelFormat)
        /// Display-light linear ProPhoto in full floats, before the output stage (`ReferenceRenderer.renderLinear`).
        case linear
    }

    /// Renders `plan` over the photo `source` develops into a whole `width` × `height` picture.
    public func render(
        _ plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes: MaskMattes = MaskMattes(), output: Output = .encoded(.rgba8Unorm)
    ) throws -> Texture {
        let frame = try FrameRender(renderer: self, plan: plan, source: source, width: width, height: height, mattes: mattes, output: output)
        let picture = try frame.render(frame.bounds)
        frame.finish()
        return picture
    }

    /// Every mask of `plan` over a whole `width` × `height` frame, four to a layer of an
    /// rgba16float array (mask m in layer m / 4, channel m % 4): what a mask's preview shows.
    public func masks(_ plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes: MaskMattes = MaskMattes()) throws -> Texture {
        let frame = try FrameRender(renderer: self, plan: plan, source: source, width: width, height: height, mattes: mattes, output: .linear)
        let masks = try frame.masks(frame.bounds)
        frame.finish()
        return masks
    }

    /// Compiles the kernels every picture needs before the first one is asked for: the fused
    /// per-pixel kernel, for pictures read back (8-bit) and kept (32-bit float). A phone's driver can
    /// take seconds over each (3.5 s on the Pixel 10 Pro), which a first photo would otherwise wait for.
    /// Also the short blur a dark photo's first picture needs (15 to 37 ms on the Pixel).
    public func warmUp() throws {
        for format in [PixelFormat.rgba32Float, .rgba8Unorm] { _ = try kernel("render", "run", format: format) }
        for format in [PixelFormat.rg32Float, .r32Float] { _ = try kernel("blur", "blur_short", format: format) }
    }

    /// A kernel of OscuruGPU's library, compiled once.
    func kernel(_ file: String, _ entry: String, format: PixelFormat? = nil) throws -> Kernel {
        var constants = format.map { ["FORMAT": $0.wgsl] } ?? [:]
        if file == "blur" {
            // Keep the fused short blur's working set proportional to the number of channels.
            constants["SAMPLE"] = format == .rg32Float ? "vec2f" : "f32"
            constants["CHANNELS"] = format == .rg32Float ? "xy" : "x"
        }
        return try gpu.kernel(file: file, entry: entry, constants: constants)
    }
}

/// A plan prepared to render one frame, whole or a region at a time: the tiles of an export, or
/// the part of a zoomed-in photo on the screen. A frame longer than twice the plan's coarse tier
/// takes the fields every region shares from a first pass of the whole plan at twice the coarse
/// tier's size (`ReferenceRenderer.renderLinear`), recorded with the first region; a smaller frame
/// is rendered whole, as its coarse tier comes from all of it.
public final class FrameRender: @unchecked Sendable {
    public let width: Int
    public let height: Int
    let renderer: Renderer
    let pass: RenderPass
    let coarse: RenderPass.CoarseRecord?
    /// The first pass's masks, over the whole of its frame: what a mask covers of the frame.
    let firstMasks: (texture: Texture, region: PixelRect, frame: PixelRect)?

    private let lock = NSLock()
    /// The first pass's work, until the first region takes it into its commands.
    private var pending: Commands?
    /// Whether the frame is done (`finish`).
    private var finished = false
    /// What the frame's passes need only for a while (`Transients`), shared by its regions.
    let transients: Transients

    public init(
        renderer: Renderer, plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes: MaskMattes = MaskMattes(),
        output: Renderer.Output = .encoded(.rgba8Unorm)
    ) throws {
        guard width > 0, height > 0 else { throw GPUError.invalid("a picture of \(width) × \(height)") }
        try source.prepare(gpu: renderer.gpu)
        self.renderer = renderer
        self.width = width
        self.height = height
        transients = Transients(gpu: renderer.gpu, pool: renderer.pool)
        pass = try RenderPass(
            renderer: renderer, plan: plan, source: source, width: width, height: height, mattes: mattes, output: output, transients: transients)
        if Swift.max(width, height) > 2 * plan.proxyEdge {
            // Exactly twice the coarse tier, so its coarse pictures are 2 × 2 averages on the same grid.
            let (pw, ph) = ReferenceRenderer.proxySize(width: width, height: height, edge: plan.proxyEdge)
            let first = try RenderPass(
                renderer: renderer, plan: plan, source: source, width: 2 * pw, height: 2 * ph, mattes: mattes, output: .linear, transients: transients,
                keepsFields: true, developingAs: pass)
            var commands = Commands()
            let result = try first.execute(region: first.bounds, coarse: nil, commands: &commands)
            // Only its fields and masks are wanted, not its picture, nor what it worked out on the
            // coarse tier for its own masks (the measured pictures that came from go on in its record).
            transients.release([result.picture] + first.workedOut)
            coarse = result.record
            firstMasks = (result.masks.texture, result.masks.region, first.bounds)
            pending = commands
        } else {
            coarse = nil
            firstMasks = nil
        }
    }

    public var bounds: PixelRect { PixelRect(x: 0, y: 0, width: width, height: height) }

    /// Whether a region smaller than the frame can be rendered on its own.
    public var rendersRegions: Bool { coarse != nil }

    /// Records the render of `region` of the frame into `commands`; the picture is ready once
    /// they run. A frame without a first pass renders whole.
    public func record(_ region: PixelRect, commands: inout Commands) throws -> Texture {
        try check(region)
        takePending(into: &commands)
        let result = try pass.execute(region: region, coarse: coarse, commands: &commands)
        transients.release(result.masks.texture)
        return result.picture
    }

    /// Gives back a picture `record` made once the last work that reads it is recorded (a
    /// readback), for the next region to draw into.
    public func release(_ picture: Texture) {
        transients.release(picture)
    }

    /// Ends the frame, once all the work recorded for it has run: what it kept for its regions and
    /// every texture given back go to the renderer's pool, for later renders to draw in instead of
    /// making new ones. Pictures not given back stay the caller's. The frame records nothing after.
    public func finish() {
        lock.withLock {
            finished = true
            pending = nil
        }
        transients.release(coarse?.textures ?? [])
        transients.release(firstMasks?.texture)
        transients.release(pass.keptTextures)
        transients.recycle()
    }

    /// Records the render of `region` with mask `index` of the plan painted red over it (an 8-bit
    /// picture: the plan's output must be 8-bit), and the sums `MaskCoverage` reads how much of
    /// the whole frame the mask covers from: the frame's own masks when the region is all of it,
    /// otherwise the first pass's, which cover all of its frame.
    public func record(_ region: PixelRect, showing index: Int, commands: inout Commands) throws -> (picture: Texture, coverage: MaskCoverage) {
        try check(region)
        guard index >= 0, index < pass.masks.count else { throw GPUError.invalid("the plan has no mask \(index)") }
        guard case .encoded(.rgba8Unorm) = pass.output else { throw GPUError.invalid("masks are shown over 8-bit pictures") }
        takePending(into: &commands)
        let result = try pass.execute(region: region, coarse: coarse, commands: &commands)
        let masks = result.masks
        let shown = try transients.texture(width: region.width, height: region.height, format: .rgba8Unorm, label: "mask shown")
        var params = Params()
        params.rect(shown.bounds)
        params.ivec2(region.x - masks.region.x, region.y - masks.region.y)
        params.int(index / 4)
        params.int(index % 4)
        commands.dispatch(
            try renderer.kernel("overlay", "paint"), over: shown.bounds,
            [.params(params), .texture(result.picture), .texture(masks.texture), .storage(shown)])
        let over: (texture: Texture, rect: PixelRect)
        if let firstMasks, region != bounds {
            over = (firstMasks.texture, firstMasks.frame.offset(by: firstMasks.region))
        } else {
            over = (masks.texture, bounds.offset(by: masks.region))
        }
        let coverage = try MaskCoverage(over.texture, over.rect, index: index, renderer: renderer, commands: &commands)
        transients.release(result.picture, masks.texture)
        return (shown, coverage)
    }

    /// Renders `region` of the frame.
    public func render(_ region: PixelRect) throws -> Texture {
        var commands = Commands()
        let picture = try record(region, commands: &commands)
        try renderer.gpu.run(commands, label: "render")
        return picture
    }

    /// Every mask over `region`, four to a layer of an rgba16float array (mask m in layer m / 4,
    /// channel m % 4).
    public func masks(_ region: PixelRect) throws -> Texture {
        try check(region)
        var commands = Commands()
        takePending(into: &commands)
        let masks = try pass.masks(region, coarse: coarse, commands: &commands)
        try renderer.gpu.run(commands, label: "masks")
        return masks
    }

    private func check(_ region: PixelRect) throws {
        guard !lock.withLock({ finished }) else { throw GPUError.invalid("the frame is finished") }
        guard !region.isEmpty, region.intersection(bounds) == region else { throw GPUError.invalid("the region \(region) of a frame of \(width) × \(height)") }
        guard coarse != nil || region == bounds else {
            throw GPUError.invalid("a frame of \(width) × \(height) takes its coarse tier from all of it, so it renders whole")
        }
    }

    private func takePending(into commands: inout Commands) {
        lock.withLock {
            if let work = pending {
                commands.append(work)
                pending = nil
            }
        }
    }
}

/// How much of a frame a mask covers, summed on the graphics processor a workgroup at a time
/// (`cover.wgsl`) and read back with the run that records it.
public struct MaskCoverage: Sendable {
    let sums: Readback
    let count: Int

    init(_ masks: Texture, _ rect: PixelRect, index: Int, renderer: Renderer, commands: inout Commands) throws {
        let kernel = try renderer.kernel("cover", "cover")
        let groups = ((rect.width + 15) / 16, (rect.height + 15) / 16)
        let partial = try renderer.gpu.texture(width: groups.0, height: groups.1, format: .r32Float, label: "mask sums")
        var params = Params()
        params.rect(rect)
        params.int(index / 4)
        params.int(index % 4)
        commands.dispatch(kernel, over: rect, [.params(params), .texture(masks), .storage(partial)])
        sums = commands.read(partial)
        count = rect.width * rect.height
    }

    /// The mask's mean weight over the frame, 0 to 1, once the run is done.
    public var value: Double {
        let total = sums.floats.reduce(0.0) { $0 + Double($1) }
        return Swift.min(1, Swift.max(0, total / Double(Swift.max(1, count))))
    }
}

extension PixelRect {
    /// The same rectangle in coordinates whose origin is `other`'s corner.
    func offset(by other: PixelRect) -> PixelRect { PixelRect(x: x - other.x, y: y - other.y, width: width, height: height) }
}

extension PixelFormat {
    /// The format's name in WGSL.
    package var wgsl: String {
        switch self {
        case .rgba8Unorm: "rgba8unorm"
        case .r8Unorm: "r8unorm"
        case .rgba16Float: "rgba16float"
        case .rgba32Float: "rgba32float"
        case .r32Float: "r32float"
        case .rg32Float: "rg32float"
        case .r16Float: "r16float"
        case .rg16Float: "rg16float"
        }
    }
}

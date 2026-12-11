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

    /// Renders `plan` over the photo `source` develops into a whole `width` × `height` picture.
    public func render(
        _ plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes: MaskMattes = MaskMattes(), output: Output = .encoded(.rgba8Unorm)
    ) throws -> Texture {
        let frame = try FrameRender(renderer: self, plan: plan, source: source, width: width, height: height, mattes: mattes, output: output)
        return try frame.render(frame.bounds)
    }

    /// Every mask of `plan` over a whole `width` × `height` frame, four to a layer of an
    /// rgba16float array (mask m in layer m / 4, channel m % 4): what a mask's preview shows.
    public func masks(_ plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes: MaskMattes = MaskMattes()) throws -> Texture {
        let frame = try FrameRender(renderer: self, plan: plan, source: source, width: width, height: height, mattes: mattes, output: .linear)
        return try frame.masks(frame.bounds)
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

    private let lock = NSLock()
    /// The first pass's work, until the first region takes it into its commands.
    private var pending: Commands?

    public init(
        renderer: Renderer, plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes: MaskMattes = MaskMattes(),
        output: Renderer.Output = .encoded(.rgba8Unorm)
    ) throws {
        guard width > 0, height > 0 else { throw GPUError.invalid("a picture of \(width) × \(height)") }
        try source.prepare(gpu: renderer.gpu)
        self.renderer = renderer
        self.width = width
        self.height = height
        pass = try RenderPass(renderer: renderer, plan: plan, source: source, width: width, height: height, mattes: mattes, output: output)
        if Swift.max(width, height) > 2 * plan.proxyEdge {
            // Exactly twice the coarse tier, so its coarse pictures are 2 × 2 averages on the same grid.
            let (pw, ph) = ReferenceRenderer.proxySize(width: width, height: height, edge: plan.proxyEdge)
            let first = try RenderPass(renderer: renderer, plan: plan, source: source, width: 2 * pw, height: 2 * ph, mattes: mattes, output: .linear)
            var commands = Commands()
            coarse = try first.execute(region: first.bounds, coarse: nil, commands: &commands).1
            pending = commands
        } else {
            coarse = nil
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
        return try pass.execute(region: region, coarse: coarse, commands: &commands).0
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

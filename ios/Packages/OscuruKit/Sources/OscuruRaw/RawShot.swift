import Foundation
import OscuruCore
import OscuruGPU

/// A raw photo as the renderer develops it: its file and, for a shot whose frames the camera kept,
/// the other merges of them its settings ask for (`RenderPlan.RawDevelopment.frames`, the whole
/// picture's way or a frame area's), each a `RawSource` the session finds by its way. Every one is
/// developed at the photo's size. A merge onto a finer grid is a whole factor larger than the
/// file, so it is developed that much smaller, pixel for pixel; any other size is developed at the
/// largest whole scale still at least as fine, then resampled to the photo's pixels.
public final class RawShot: SceneSource, @unchecked Sendable {
    public let width: Int
    public let height: Int
    /// The file's own lens distortion: every merge of its frames is of the same lens.
    public let lens: RenderPlan.WarpRectilinear?
    /// The picture for a way of merging the frames; nil asks for the file's own.
    private let picture: (FrameMerge.Way?) throws -> RawSource

    public init(width: Int, height: Int, lens: RenderPlan.WarpRectilinear?, picture: @escaping (FrameMerge.Way?) throws -> RawSource) {
        self.width = width
        self.height = height
        self.lens = lens
        self.picture = picture
    }

    /// Decodes and uploads the file's own picture; a merge is decoded when first developed.
    public func prepare(gpu: GPU) throws {
        try picture(nil).prepare(gpu: gpu)
    }

    public func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands
    ) throws {
        let (k, _) = try developedSize(of: region, at: scale)
        let source = try picture(settings.frames?.way)
        if source.width == width, source.height == height {
            try source.develop(region, scale: scale, settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
            return
        }
        // The picture's pixels per the photo's, along each side, at 1 / k.
        let step = (x: Double(k) * Double(source.width) / Double(width), y: Double(k) * Double(source.height) / Double(height))
        func whole(_ value: Double) -> Int? {
            let rounded = value.rounded()
            return rounded >= 1 && abs(value - rounded) < 1e-9 ? Int(rounded) : nil
        }
        if let m = whole(step.x), whole(step.y) == m {
            let size = try source.developedSize(at: 1 / Double(m)).size
            if region.intersection(size) == region {
                try source.develop(region, scale: 1 / Double(m), settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
                return
            }
        }
        try resample(source, region, step: step, settings: settings, gpu: gpu, into: texture, at: origin, commands: &commands)
    }

    /// `region` of the photo (at 1 / k, `step` the picture's pixels per the photo's there) from a
    /// picture of another size: the picture developed at 1 / m, m the largest whole number at which
    /// it is still at least as fine as the photo, over what the region's samples reach, then
    /// resampled (Catmull-Rom) to the photo's pixels.
    private func resample(
        _ source: RawSource, _ region: PixelRect, step: (x: Double, y: Double), settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture,
        at origin: (x: Int, y: Int), commands: inout Commands
    ) throws {
        let m = max(1, Int((min(step.x, step.y) + 1e-9).rounded(.down)))
        let fine = (x: step.x / Double(m), y: step.y / Double(m))
        // The first and last picture pixel (at 1 / m) a row or column of the region's samples
        // takes, with the taps on either side.
        func reach(_ first: Int, _ count: Int, _ step: Double) -> (Int, Int) {
            let low = Int(((Double(first) + 0.5) * step - 0.5).rounded(.down)) - 1
            let high = Int(((Double(first + count - 1) + 0.5) * step - 0.5).rounded(.down)) + 2
            return (low, high)
        }
        let (x0, x1) = reach(region.x, region.width, fine.x)
        let (y0, y1) = reach(region.y, region.height, fine.y)
        let size = try source.developedSize(at: 1 / Double(m)).size
        let needed = PixelRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1).intersection(size)
        guard !needed.isEmpty else { throw GPUError.invalid("a frame merge of \(source.width) × \(source.height) has nothing at \(region) of a photo of \(width) × \(height)") }
        let developed = try gpu.texture(width: needed.width, height: needed.height, format: .rgba16Float, label: "frame merge before resampling")
        try source.develop(needed, scale: 1 / Double(m), settings: settings, gpu: gpu, into: developed, at: (0, 0), commands: &commands)
        var params = Params()
        params.ivec2(region.width, region.height)
        params.ivec2(origin.x, origin.y)
        params.ivec2(region.x, region.y)
        params.ivec2(needed.x, needed.y)
        params.ivec2(needed.width, needed.height)
        params.vec2(Float(fine.x), Float(fine.y))
        commands.dispatch(
            try RawKernels.kernel(gpu, "resample"), width: region.width, height: region.height, [.params(params), .texture(developed), .storage(texture)])
    }
}

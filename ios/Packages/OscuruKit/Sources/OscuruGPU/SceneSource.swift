import OscuruCore

/// What the renderer develops a photo from (pipeline stage 1): the RAW developer for a raw file,
/// or a decoded picture for any other. One per open photo; it keeps whatever it uploaded to the
/// graphics processor (a RAW file's mosaic, its gain maps) for every development of that photo.
///
/// The developed image is scene-linear ProPhoto RGB (D50), Y = 1 a neutral at the sensor's clip
/// point, upright (the file's orientation already applied), cropped to the file's own crop. The
/// renderer's geometry (stage 2) maps its output frame onto it.
public protocol SceneSource: AnyObject, Sendable {
    /// The developed image's size at scale 1, upright.
    var width: Int { get }
    var height: Int { get }
    /// The file's own lens distortion, in the upright developed image's terms, which stage 2
    /// composes into its one resampling; nil when the file has none.
    var lens: RenderPlan.WarpRectilinear? { get }

    /// Reads and uploads what developing needs. Slow (a raw file's whole mosaic is decoded); called
    /// once, off the main thread, before the first `develop`. Safe to call again: it does nothing then.
    func prepare(gpu: GPU) throws

    /// Records the development of `region` into `texture` (rgba16float) at `origin`. `region` is in
    /// pixels of the developed image at `scale` (≤ 1), which is ⌈width · scale⌉ × ⌈height · scale⌉
    /// pixels; at a scale below 1 each output pixel is the area average of the scale-1 pixels it
    /// covers. Uploads may happen now; GPU work goes into `commands`, run with the rest of the render.
    func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands) throws

    /// The whole development at `scale`, for a render to read in place instead of developing
    /// regions into textures of its own: a texture of ⌈width · scale⌉ × ⌈height · scale⌉ that no
    /// one writes again, made (into `commands`) the first time. Nil when the source keeps none
    /// (the default), or this one would not fit.
    func whole(scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, commands: inout Commands) throws -> Texture?

    /// When the development for `settings` is the one for `other` with only its camera colours
    /// taken to ProPhoto differently (a measured camera response, as black and white leaves out,
    /// or a calibration), the 3 × 3 matrix (row by row) that takes the other's developed pixels to
    /// its own; nil otherwise (the default).
    func recolouring(from other: RenderPlan.RawDevelopment, to settings: RenderPlan.RawDevelopment) throws -> [Float]?
}

extension SceneSource {
    public func whole(scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, commands: inout Commands) throws -> Texture? { nil }

    public func recolouring(from other: RenderPlan.RawDevelopment, to settings: RenderPlan.RawDevelopment) throws -> [Float]? { nil }

    /// k of a development at `scale` = 1 / k (a whole k, the only scales a photo develops at) and
    /// the developed image's size there, ⌈width / k⌉ × ⌈height / k⌉. Throws at any other scale.
    public func developedSize(at scale: Double) throws -> (k: Int, size: PixelRect) {
        guard scale > 0, 1 / scale < 1e9 else { throw GPUError.invalid("a photo develops at scales of 1 / k only, not \(scale)") }
        let k = Int((1 / scale).rounded())
        guard k >= 1, abs(Double(k) * scale - 1) < 1e-9 else { throw GPUError.invalid("a photo develops at scales of 1 / k only, not \(scale)") }
        return (k, PixelRect(x: 0, y: 0, width: (width + k - 1) / k, height: (height + k - 1) / k))
    }

    /// `developedSize(at:)`, throwing too unless `region` lies in the development.
    public func developedSize(of region: PixelRect, at scale: Double) throws -> (k: Int, size: PixelRect) {
        let found = try developedSize(at: scale)
        guard !region.isEmpty, region.intersection(found.size) == region else { throw GPUError.invalid("developing \(region) of a picture of \(found.size)") }
        return found
    }
}

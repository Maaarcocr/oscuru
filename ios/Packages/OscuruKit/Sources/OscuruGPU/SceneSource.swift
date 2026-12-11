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
}

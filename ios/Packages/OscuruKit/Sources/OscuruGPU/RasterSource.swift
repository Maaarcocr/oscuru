import Foundation
import OscuruCore

/// Stage 1 for a picture the camera already processed. The host supplies colour-managed
/// pixels in file order. Oscuru turns them upright, averages in linear light,
/// corrects white and reduces noise. Global exposure and primary changes follow
/// in the render plan, after estimating scene light from the processed image.
public final class RasterSource: SceneSource, Sendable {
    /// A decoder can supply a smaller, prefiltered raster for previews. No rotation or
    /// mirroring is applied yet. Fill a tightly packed strip in extended linear sRGB,
    /// premultiplied RGBA half floats, top row first.
    public struct Raster: Sendable {
        let width: Int
        let height: Int
        let read: @Sendable (PixelRect, UnsafeMutableRawBufferPointer) throws -> Void

        public init(width: Int, height: Int, read: @escaping @Sendable (PixelRect, UnsafeMutableRawBufferPointer) throws -> Void) {
            self.width = width
            self.height = height
            self.read = read
        }
    }

    public let width: Int
    public let height: Int
    public var lens: RenderPlan.WarpRectilinear? { nil }
    private let orientation: Int
    private let decode: @Sendable (Int, Int) throws -> Raster

    /// Width and height as stored. The decoder receives the needed size in file order and may
    /// always return the full raster. A full-size request always requires the original.
    public init(width: Int, height: Int, orientation: Int, decode: @escaping @Sendable (Int, Int) throws -> Raster) {
        precondition(width > 0 && height > 0 && (1...8).contains(orientation))
        self.width = orientation >= 5 ? height : width
        self.height = orientation >= 5 ? width : height
        self.orientation = orientation
        self.decode = decode
    }

    public func prepare(gpu: GPU) throws {}

    public func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands
    ) throws {
        let (k, size) = try developedSize(of: region, at: scale)
        let raster = try orientation >= 5 ? decode(size.height, size.width) : decode(size.width, size.height)
        let w = orientation >= 5 ? raster.height : raster.width
        let h = orientation >= 5 ? raster.width : raster.height
        guard w >= size.width, h >= size.height, w <= width, h <= height else {
            throw GPUError.invalid("the decoded raster does not cover the picture")
        }
        let smooth = settings.luminanceSmoothing > 0 || settings.colorNoiseReduction > 0
        let work = smooth ? region.expanded(by: 2).intersection(size) : region
        let out = smooth ? try gpu.texture(width: work.width, height: work.height, format: .rgba16Float, label: "before noise reduction") : texture
        let offset = smooth ? (0, 0) : (origin.x, origin.y)

        // At full resolution use whole k × k blocks, counting partial blocks on the last
        // row and column. For a decoder preview, map its exact extent onto the output grid.
        let full = w == width && h == height
        let nx = full ? k : w, ny = full ? k : h
        let dx = full ? 1 : size.width, dy = full ? 1 : size.height
        func stored(_ x: Int, _ y: Int) -> (x: Int, y: Int) {
            RawDeveloper.stored(x, y, orientation: orientation, width: raster.width, height: raster.height)
        }
        let a = stored(work.x * nx / dx, work.y * ny / dy)
        let b = stored(min(w - 1, (work.maxX * nx - 1) / dx), min(h - 1, (work.maxY * ny - 1) / dy))
        let input = PixelRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x) + 1, height: abs(b.y - a.y) + 1)
        let pixels = try upload(raster, region: input, gpu: gpu)
        let zero = stored(0, 0), x = stored(1, 0), y = stored(0, 1)
        var p = Params()
        p.ivec4(offset.0, offset.1, work.width, work.height)
        p.ivec2(work.x, work.y)
        p.ivec2(w, h)
        p.ivec2(zero.x - input.x, zero.y - input.y)
        p.ivec2(x.x - zero.x, x.y - zero.y)
        p.ivec2(y.x - zero.x, y.y - zero.y)
        p.ivec2(nx, ny)
        p.ivec2(dx, dy)
        p.mat3(settings.rasterMatrix())
        commands.dispatch(
            try gpu.kernel(file: "raster", entry: "develop", constants: ["FORMAT": out.format.wgsl]), over: work,
            [.params(p), .texture(pixels), .storage(out)])
        guard smooth else { return }
        var n = Params()
        n.ivec4(origin.x, origin.y, region.width, region.height)
        n.ivec2(region.x - work.x, region.y - work.y)
        n.vec2(Float(settings.luminanceSmoothing / 100), Float(settings.colorNoiseReduction / 100))
        n.vec4([settings.luminanceNoiseReductionDetail, settings.luminanceNoiseReductionContrast,
                settings.colorNoiseReductionDetail, settings.colorNoiseReductionSmoothness].map { $0 / 100 })
        commands.dispatch(
            try gpu.kernel(file: "raster_noise", entry: "denoise", constants: ["FORMAT": texture.format.wgsl]), over: region,
            [.params(n), .texture(out), .storage(texture)])
    }

    /// The host decodes only the source rectangle this tile covers. Keep the CPU copy
    /// bounded even when a whole development is requested.
    private func upload(_ raster: Raster, region: PixelRect, gpu: GPU) throws -> Texture {
        let texture = try gpu.texture(width: region.width, height: region.height, format: .rgba16Float, label: "decoded pixels")
        let rowBytes = region.width * 8
        let rows = min(region.height, max(1, (8 << 20) / rowBytes))
        var bytes = Data(count: rows * rowBytes)
        try bytes.withUnsafeMutableBytes { (data: UnsafeMutableRawBufferPointer) in
            for top in stride(from: 0, to: region.height, by: rows) {
                let count = min(rows, region.height - top)
                let strip = UnsafeMutableRawBufferPointer(rebasing: data[..<(count * rowBytes)])
                try raster.read(PixelRect(x: region.x, y: region.y + top, width: region.width, height: count), strip)
                try gpu.write(UnsafeRawBufferPointer(strip), rowBytes: rowBytes, to: texture,
                              region: PixelRect(x: 0, y: top, width: region.width, height: count))
            }
        }
        return texture
    }
}

import Foundation
import OscuruCore

/// A made-up photo of any size, worked out on the graphics processor wherever it is developed
/// (`Kernels/pattern.wgsl`): a sky with a sun far above white, clouds, a skyline with hard edges,
/// textured ground, a face-like patch and saturated colours. Nothing is decoded or uploaded, so it
/// times the renderer alone, on pictures as large as a phone's sensor gives.
public final class PatternSource: SceneSource, @unchecked Sendable {
    public let width: Int
    public let height: Int
    public var lens: RenderPlan.WarpRectilinear? { nil }

    public init(width: Int, height: Int) {
        precondition(width > 0 && height > 0, "a picture needs a size")
        self.width = width
        self.height = height
    }

    public func prepare(gpu: GPU) throws {}

    public func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands
    ) throws {
        let k = Int((1 / scale).rounded())
        guard k >= 1, abs(Double(k) * scale - 1) < 1e-9 else { throw GPUError.invalid("a picture develops at scales of 1 / k only, not \(scale)") }
        let size = PixelRect(x: 0, y: 0, width: (width + k - 1) / k, height: (height + k - 1) / k)
        guard region.intersection(size) == region, !region.isEmpty else { throw GPUError.invalid("developing \(region) of a picture of \(size)") }
        var params = Params()
        params.rect(PixelRect(x: origin.x, y: origin.y, width: region.width, height: region.height))
        params.ivec2(region.x - origin.x, region.y - origin.y)
        params.ivec2(width, height)
        params.int(k)
        commands.dispatch(
            try gpu.kernel(file: "pattern", entry: "pattern", constants: ["FORMAT": texture.format.wgsl]), over: region,
            [.params(params), .storage(texture)])
    }

    /// The face-like patch's matte over the developed image, for a subject or people mask.
    public static func subject(width: Int, height: Int) -> Matte {
        let (w, h) = (Swift.max(1, width), Swift.max(1, height))
        var values = [Float](repeating: 0, count: w * h)
        let aspect = Double(height) / Double(width)
        for y in 0..<h {
            for x in 0..<w {
                let u = (Double(x) + 0.5) / Double(w) - 0.36
                let v = ((Double(y) + 0.5) / Double(h) - 0.66) * aspect
                let r = ((u / 0.07) * (u / 0.07) + (v / 0.1) * (v / 0.1)).squareRoot()
                values[y * w + x] = Float(Swift.min(1, Swift.max(0, (1 - r) / 0.1)))
            }
        }
        return Matte(width: w, height: h, values: values)
    }
}

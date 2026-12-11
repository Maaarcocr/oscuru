import Foundation
import OscuruCore

/// A developed picture already in memory: scene-linear ProPhoto RGB (D50), upright, such as a
/// decoded JPEG, HEIC or PNG brought into the working space, or a test picture. Uploaded once as
/// half floats; developing it is a copy, or block averages below scale 1.
public final class ImageSource: SceneSource, @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let lens: RenderPlan.WarpRectilinear?
    /// Three values per pixel, rows from the top.
    private let pixels: [Float]

    private let lock = NSLock()
    private weak var uploadedTo: GPU?
    private var uploaded: Texture?

    public init(width: Int, height: Int, rgb: [Float], lens: RenderPlan.WarpRectilinear? = nil) {
        precondition(width > 0 && height > 0 && rgb.count == width * height * 3, "a picture needs width × height × 3 values")
        self.width = width
        self.height = height
        self.lens = lens
        pixels = rgb
    }

    public convenience init(_ image: ReferenceImage, lens: RenderPlan.WarpRectilinear? = nil) {
        self.init(width: image.width, height: image.height, rgb: image.pixels, lens: lens)
    }

    public func prepare(gpu: GPU) throws {
        try lock.withLock {
            if uploadedTo === gpu, uploaded != nil { return }
            let texture = try gpu.texture(width: width, height: height, format: .rgba16Float, label: "developed picture")
            // In strips, so the half floats waiting to go up never take much memory.
            let rows = Swift.max(1, (1 << 21) / width)
            var halves = [UInt16](repeating: 0, count: rows * width * 4)
            let one = Half.bits(1)
            for top in stride(from: 0, to: height, by: rows) {
                let count = Swift.min(rows, height - top)
                for row in 0..<count {
                    for x in 0..<width {
                        let from = ((top + row) * width + x) * 3
                        let to = (row * width + x) * 4
                        halves[to] = Half.bits(pixels[from])
                        halves[to + 1] = Half.bits(pixels[from + 1])
                        halves[to + 2] = Half.bits(pixels[from + 2])
                        halves[to + 3] = one
                    }
                }
                try halves.withUnsafeBytes { bytes in
                    try gpu.write(
                        UnsafeRawBufferPointer(rebasing: bytes[0..<(count * width * 8)]), rowBytes: width * 8, to: texture,
                        region: PixelRect(x: 0, y: top, width: width, height: count))
                }
            }
            uploaded = texture
            uploadedTo = gpu
        }
    }

    public func develop(
        _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
        commands: inout Commands
    ) throws {
        guard let picture = lock.withLock({ uploadedTo === gpu ? uploaded : nil }) else {
            throw GPUError.invalid("the picture was not prepared for this graphics processor")
        }
        let k = try developedSize(of: region, at: scale).k
        if k == 1 {
            commands.copy(picture, region, to: texture, at: origin)
            return
        }
        var params = Params()
        params.rect(PixelRect(x: origin.x, y: origin.y, width: region.width, height: region.height))
        params.ivec2(region.x - origin.x, region.y - origin.y)
        params.ivec2(0, 0)
        params.ivec2(width, height)
        params.int(k)
        commands.dispatch(
            try gpu.kernel(file: "block", entry: "block_average", constants: ["FORMAT": texture.format.wgsl]), over: region,
            [.params(params), .texture(picture), .storage(texture)])
    }

    /// At scale 1 the upload itself, which is never written again; below it nil, as each
    /// development there is worked out anew (`KeptDevelopments` keeps them).
    public func whole(scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, commands: inout Commands) throws -> Texture? {
        guard try developedSize(at: scale).k == 1 else { return nil }
        guard let picture = lock.withLock({ uploadedTo === gpu ? uploaded : nil }) else {
            throw GPUError.invalid("the picture was not prepared for this graphics processor")
        }
        return picture
    }
}

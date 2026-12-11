import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import OscuruCore
import OscuruGPU

/// Pipeline stage 1 through Apple's decoders, until Oscuru's own RAW developer takes over: a RAW
/// file through `CIRAWFilter` with its looks off, any other picture through Image I/O, each white
/// balanced, denoised and calibrated as the plan's raw development says (`PhotoSession.developed`),
/// then brought into linear ProPhoto RGB and uploaded as half floats, a region at a time. The
/// session keeps its whole developments on the graphics processor (`KeptDevelopments`).
final class CoreImageSource: SceneSource, @unchecked Sendable {
  let width: Int
  let height: Int
  /// Apple's decoder applies the file's own lens corrections itself.
  var lens: RenderPlan.WarpRectilinear? { nil }

  /// The picture for these settings at about this scale of `width` × `height`, upright, its extent
  /// at the origin, in the context's working space (linear Rec. 709).
  private let developed: (RenderPlan.RawDevelopment, Double) throws -> CIImage
  private let context: CIContext

  /// Linear Rec. 709 (D65) to linear ProPhoto (D50): the inverse of the plan's way out to sRGB.
  static let toProPhoto: [Double] = invert(RenderPlan.Output.matrix(.sRGB))

  init(width: Int, height: Int, context: CIContext, developed: @escaping (RenderPlan.RawDevelopment, Double) throws -> CIImage) {
    self.width = width
    self.height = height
    self.context = context
    self.developed = developed
  }

  /// Core Image decodes when it is drawn: nothing to do ahead.
  func prepare(gpu: GPU) throws {}

  func develop(
    _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
    commands: inout Commands
  ) throws {
    let k = Int((1 / scale).rounded())
    guard k >= 1, abs(Double(k) * scale - 1) < 1e-9 else { throw GPUError.invalid("a photo develops at scales of 1 / k only, not \(scale)") }
    let size = PixelRect(x: 0, y: 0, width: (width + k - 1) / k, height: (height + k - 1) / k)
    guard !region.isEmpty, region.intersection(size) == region else { throw GPUError.invalid("developing \(region) of a picture of \(size)") }
    try upload(try picture(settings, k: k, size: size), region, imageHeight: size.height, to: texture, at: origin, gpu: gpu)
  }

  /// The picture at scale 1 / k in linear ProPhoto, exactly `size` (⌈width / k⌉ × ⌈height / k⌉).
  private func picture(_ settings: RenderPlan.RawDevelopment, k: Int, size: PixelRect) throws -> CIImage {
    var image = try developed(settings, 1 / Double(k)).atOrigin()
    image = CoreImageSource.apply(CoreImageSource.toProPhoto, to: image)
    let extent = image.extent
    guard extent.width >= 1, extent.height >= 1, !extent.isInfinite else { throw GPUError.invalid("the photo developed into an empty picture") }
    let target = CGSize(width: size.width, height: size.height)
    if abs(extent.width - target.width) > 0.001 || abs(extent.height - target.height) > 0.001 {
      // Apple's decoder rounds its scaled sizes its own way: stretched to the block grid exactly.
      image = image.clampedToExtent().transformed(by: CGAffineTransform(scaleX: target.width / extent.width, y: target.height / extent.height))
    }
    return image.cropped(to: CGRect(origin: .zero, size: target))
  }

  /// Draws `region` (pixels from the top) of a picture `imageHeight` high into `texture` at
  /// `origin`, as half floats, in strips that never take much memory.
  private func upload(_ image: CIImage, _ region: PixelRect, imageHeight: Int, to texture: Texture, at origin: (x: Int, y: Int), gpu: GPU) throws {
    let rowBytes = region.width * 8
    let rows = Swift.max(1, Swift.min(region.height, (1 << 23) / rowBytes))
    var strip = Data(count: rows * rowBytes)
    var top = 0
    while top < region.height {
      let count = Swift.min(rows, region.height - top)
      // Core Image counts rows from the bottom; its bitmaps come top row first.
      let bounds = CGRect(x: region.x, y: imageHeight - (region.y + top) - count, width: region.width, height: count)
      try strip.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { throw GPUError.invalid("there is no room for the developed picture") }
        base.initializeMemory(as: UInt8.self, repeating: 0, count: raw.count)
        try context.draw(image, into: base, rowBytes: rowBytes, bounds: bounds, format: .RGBAh, colorSpace: nil)
        try gpu.write(
          UnsafeRawBufferPointer(rebasing: raw[0..<(count * rowBytes)]), rowBytes: rowBytes, to: texture,
          region: PixelRect(x: origin.x, y: origin.y + top, width: region.width, height: count))
      }
      top += count
    }
  }

  /// A 3 × 3 (row-major) on the working space's linear light.
  static func apply(_ matrix: [Double], to image: CIImage) -> CIImage {
    let filter = CIFilter.colorMatrix()
    filter.inputImage = image
    filter.rVector = CIVector(x: CGFloat(matrix[0]), y: CGFloat(matrix[1]), z: CGFloat(matrix[2]), w: 0)
    filter.gVector = CIVector(x: CGFloat(matrix[3]), y: CGFloat(matrix[4]), z: CGFloat(matrix[5]), w: 0)
    filter.bVector = CIVector(x: CGFloat(matrix[6]), y: CGFloat(matrix[7]), z: CGFloat(matrix[8]), w: 0)
    filter.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
    filter.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
    return filter.outputImage ?? image
  }

  /// The inverse of a 3 × 3 (row-major).
  static func invert(_ m: [Double]) -> [Double] {
    let a = m[4] * m[8] - m[5] * m[7]
    let b = m[5] * m[6] - m[3] * m[8]
    let c = m[3] * m[7] - m[4] * m[6]
    let determinant = m[0] * a + m[1] * b + m[2] * c
    let d = 1 / determinant
    return [
      a * d, (m[2] * m[7] - m[1] * m[8]) * d, (m[1] * m[5] - m[2] * m[4]) * d,
      b * d, (m[0] * m[8] - m[2] * m[6]) * d, (m[2] * m[3] - m[0] * m[5]) * d,
      c * d, (m[1] * m[6] - m[0] * m[7]) * d, (m[0] * m[4] - m[1] * m[3]) * d,
    ]
  }
}

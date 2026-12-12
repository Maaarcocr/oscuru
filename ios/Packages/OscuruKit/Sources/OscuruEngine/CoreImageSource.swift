import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import OscuruCore
import OscuruGPU

/// Fallback for camera RAW files the shared reader cannot yet decode. Only these files
/// need Core Image. Keep its context alive while at least one such file is open.
final class CoreImageSource: SceneSource, @unchecked Sendable {
  let width: Int
  let height: Int
  let temperature: Float
  let tint: Float
  let orientation: Int
  var lens: RenderPlan.WarpRectilinear? { nil }
  private let filter: CIRAWFilter
  private let context: CIContext
  private static let lock = NSLock()
  private static weak var current: CIContext?

  init?(url: URL) {
    guard let filter = CIRAWFilter(imageURL: url), let output = filter.outputImage else { return nil }
    let size = output.extent.size
    guard size.width >= 1, size.height >= 1, size.width < CGFloat(Int.max), size.height < CGFloat(Int.max) else { return nil }
    width = Int(size.width.rounded())
    height = Int(size.height.rounded())
    // Keep the file's demosaicing, camera matrix, lens corrections and neutral. No look.
    filter.boostAmount = 0
    if filter.isLocalToneMapSupported { filter.localToneMapAmount = 0 }
    if filter.isSharpnessSupported { filter.sharpnessAmount = 0 }
    if filter.isLuminanceNoiseReductionSupported { filter.luminanceNoiseReductionAmount = 0 }
    if filter.isColorNoiseReductionSupported { filter.colorNoiseReductionAmount = 0 }
    self.filter = filter
    temperature = filter.neutralTemperature
    tint = filter.neutralTint
    orientation = Int(filter.orientation.rawValue)
    context = Self.lock.withLock {
      if let current = Self.current { return current }
      let made = CIContext(options: [
        .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue),
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .cacheIntermediates: true,
      ])
      Self.current = made
      return made
    }
  }

  static func clearCaches() {
    lock.withLock { current }?.clearCaches()
  }

  /// Core Image decodes when it is drawn: nothing to do ahead.
  func prepare(gpu: GPU) throws {}

  func develop(
    _ region: PixelRect, scale: Double, settings: RenderPlan.RawDevelopment, gpu: GPU, into texture: Texture, at origin: (x: Int, y: Int),
    commands: inout Commands
  ) throws {
    let (k, size) = try developedSize(of: region, at: scale)
    try upload(try picture(settings, k: k, size: size), region, imageHeight: size.height, to: texture, at: origin, gpu: gpu)
  }

  /// The picture at scale 1 / k in linear ProPhoto, exactly `size` (⌈width / k⌉ × ⌈height / k⌉).
  private func picture(_ settings: RenderPlan.RawDevelopment, k: Int, size: PixelRect) throws -> CIImage {
    filter.scaleFactor = 1 / Float(k)
    switch settings.whiteBalance {
    case .asShot:
      filter.neutralTemperature = temperature
      filter.neutralTint = tint
    case .temperature(let kelvin, let tint):
      filter.neutralTemperature = Float(kelvin)
      filter.neutralTint = Float(tint)
    }
    if filter.isLuminanceNoiseReductionSupported {
      filter.luminanceNoiseReductionAmount = Float(min(1, max(0, settings.luminanceSmoothing / 100)))
    }
    if filter.isColorNoiseReductionSupported {
      filter.colorNoiseReductionAmount = Float(min(1, max(0, settings.colorNoiseReduction / 100)))
    }
    guard let output = filter.outputImage else { throw EngineError.renderFailed("the RAW decoder produced no image") }
    let origin = output.extent.origin
    let upright = origin == .zero ? output : output.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
    var image = Self.apply(settings.rasterMatrix(whiteBalanced: true), to: upright)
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
        context.render(image.settingAlphaOne(in: bounds), toBitmap: base, rowBytes: rowBytes, bounds: bounds, format: .RGBAh, colorSpace: nil)
        // The decoder can leave memory untouched in the background or under pressure.
        // Each drawn pixel is opaque. Check its half-float alpha across the strip.
        for row in 0..<6 {
          for column in 0..<6 {
            let at = (count - 1) * row / 5 * rowBytes + (region.width - 1) * column / 5 * 8 + 6
            guard base.loadUnaligned(fromByteOffset: at, as: UInt16.self) != 0 else {
              throw EngineError.renderFailed("the picture was not drawn (the phone's graphics processor refused it)")
            }
          }
        }
        try gpu.write(
          UnsafeRawBufferPointer(rebasing: raw[0..<(count * rowBytes)]), rowBytes: rowBytes, to: texture,
          region: PixelRect(x: origin.x, y: origin.y + top, width: region.width, height: count))
      }
      top += count
    }
  }

  /// A 3 × 3 (row-major) on the working space's linear light.
  private static func apply(_ matrix: [Double], to image: CIImage) -> CIImage {
    let filter = CIFilter.colorMatrix()
    filter.inputImage = image
    filter.rVector = CIVector(x: CGFloat(matrix[0]), y: CGFloat(matrix[1]), z: CGFloat(matrix[2]), w: 0)
    filter.gVector = CIVector(x: CGFloat(matrix[3]), y: CGFloat(matrix[4]), z: CGFloat(matrix[5]), w: 0)
    filter.bVector = CIVector(x: CGFloat(matrix[6]), y: CGFloat(matrix[7]), z: CGFloat(matrix[8]), w: 0)
    filter.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
    filter.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)
    return filter.outputImage ?? image
  }
}

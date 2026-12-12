import CoreGraphics
import Foundation
import ImageIO
import OscuruGPU

/// Image I/O decodes the container. Core Graphics honours the embedded colour profile
/// when drawing into the shared developer's linear, extended-range pixel format.
final class ImageFile: @unchecked Sendable {
  let width: Int
  let height: Int
  private let source: CGImageSource
  private let lock = NSLock()
  private var full: CGImage?
  private var preview: (edge: Int, image: CGImage)?
  private static let options: [CFString: Any] = [
    kCGImageSourceShouldAllowFloat: true,
    kCGImageSourceShouldCache: true,
    kCGImageSourceShouldCacheImmediately: false,
  ]

  init(_ source: CGImageSource) throws {
    // Defer decompression until the first draw. Most photos start with a smaller preview.
    guard let image = CGImageSourceCreateImageAtIndex(source, 0, Self.options as CFDictionary) else {
      throw EngineError.cannotOpen("the format is not supported")
    }
    self.source = source
    width = image.width
    height = image.height
    full = image
  }

  func letGo() {
    lock.withLock {
      full = nil
      preview = nil
      CGImageSourceRemoveCacheAtIndex(source, 0)
    }
  }

  func developer(orientation: Int) -> RasterSource {
    RasterSource(width: width, height: height, orientation: orientation) { [self] w, h in
      let image = try lock.withLock { try decoded(width: w, height: h) }
      return RasterSource.Raster(width: image.width, height: image.height) { region, buffer in
        try Self.draw(image, region: region, into: buffer)
      }
    }
  }

  /// Keep one small raster for previews. A larger zoom or export uses the original.
  /// The orientation is applied exactly once, in the shared renderer.
  private func decoded(width w: Int, height h: Int) throws -> CGImage {
    let long = max(width, height), edge = max(w, h)
    if edge < long && long > 2560 {
      // One fixed preview for small requests. A larger cached zoom must never
      // change the pixels of a subsequent preview at the same scale.
      let target = max(2560, edge)
      if preview?.edge != target {
        let options: [CFString: Any] = [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: false,
          kCGImageSourceThumbnailMaxPixelSize: target,
          kCGImageSourceShouldAllowFloat: true,
          kCGImageSourceShouldCacheImmediately: true,
        ]
        preview = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { (target, $0) }
      }
      // The decoder may round an odd short edge down. The same thumbnail can
      // cover a quarter-size request and fall a row short at half size.
      if let image = preview?.image, image.width >= w, image.height >= h, image.width <= width, image.height <= height { return image }
    }
    if let full { return full }
    guard let image = CGImageSourceCreateImageAtIndex(source, 0, Self.options as CFDictionary) else {
      throw EngineError.cannotOpen("the image cannot be read")
    }
    full = image
    return image
  }

  private static func draw(_ image: CGImage, region: PixelRect, into buffer: UnsafeMutableRawBufferPointer) throws {
    let info = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
      let context = CGContext(
        data: buffer.baseAddress, width: region.width, height: region.height, bitsPerComponent: 16,
        bytesPerRow: region.width * 8, space: space, bitmapInfo: info)
    else { throw EngineError.renderFailed("could not draw the decoded picture in linear colour") }
    context.setBlendMode(.copy)
    context.interpolationQuality = .none
    // Quartz's drawing origin is at the bottom, but its bitmap rows start at the top.
    context.draw(image, in: CGRect(x: -region.x, y: region.maxY - image.height, width: image.width, height: image.height))
  }
}

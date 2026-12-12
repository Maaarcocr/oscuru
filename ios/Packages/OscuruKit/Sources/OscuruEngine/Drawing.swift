import CoreGraphics
import Foundation
import ImageIO
import OscuruGPU
import UniformTypeIdentifiers

extension RenderedPicture {
  /// The picture as an image in `space`, the output space the renderer encoded it in.
  func image(space: CGColorSpace) throws -> CGImage {
    guard let provider = CGDataProvider(data: pixels as CFData),
      let picture = CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: true,
        intent: .defaultIntent)
    else { throw EngineError.renderFailed("the picture could not be kept") }
    return picture
  }
}

enum JPEG {
  /// A picture as a JPEG file's bytes, with its colour space's profile.
  static func data(of picture: CGImage, quality: Double) throws -> Data {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
      throw EngineError.renderFailed("the image could not be encoded")
    }
    let options = [kCGImageDestinationLossyCompressionQuality as String: min(1, max(0.1, quality))]
    CGImageDestinationAddImage(destination, picture, options as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw EngineError.renderFailed("the image could not be encoded") }
    return data as Data
  }
}

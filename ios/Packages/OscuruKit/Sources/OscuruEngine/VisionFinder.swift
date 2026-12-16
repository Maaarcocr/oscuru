import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import OscuruCore
import Vision

/// The finder on Apple's devices (`Finder`): Vision's subject, person and object segmentation,
/// and the depth model (`DepthEstimator`, Core ML) the sky is found from. They only find what is
/// there; they never make pixels.
public final class VisionFinder: Finder, @unchecked Sendable {
  public let name = "Vision"
  /// Where the depth model is (see `DepthEstimator`); nil when this build has none.
  private let models: URL?
  private let lock = NSLock()
  private var estimator: DepthEstimator?
  /// When loading it last failed: tried again a little later, not on every render, and not never.
  private var estimatorFailed: Date?
  /// Vision's reading of the last picture an object was selected in, kept so that more selections
  /// in it are quick.
  private var reading: (picture: FinderPicture, reading: ObjectSelection.Reading)?
  /// The last picture's depth, so that its sky does not estimate it again.
  private var lastDepth: (picture: FinderPicture, map: DepthMap?)?

  public init(models: URL? = nil) {
    self.models = models
  }

  /// Vision's foreground instances, all of them.
  public func subject(in picture: FinderPicture) -> ReferenceMatte? {
    guard let image = Self.image(picture) else { return nil }
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    let request = VNGenerateForegroundInstanceMaskRequest()
    do {
      try handler.perform([request])
      guard let observation = request.results?.first, !observation.allInstances.isEmpty else { return nil }
      return Self.matte(of: try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler))
    } catch {
      return nil
    }
  }

  /// Vision's person segmentation, at its most accurate.
  public func people(in picture: FinderPicture) -> ReferenceMatte? {
    guard let image = Self.image(picture) else { return nil }
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    let request = VNGeneratePersonSegmentationRequest()
    request.qualityLevel = .accurate
    request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    do {
      try handler.perform([request])
      guard let buffer = request.results?.first?.pixelBuffer else { return nil }
      return Self.matte(of: buffer)
    } catch {
      return nil
    }
  }

  /// Forgets the kept object reading and depth, and unloads the depth model.
  public func letGo() {
    lock.withLock {
      reading = nil
      lastDepth = nil
      estimator = nil
    }
  }

  /// Vision's iterative segmentation (`ObjectSelection`), which reads a picture once for every
  /// selection in it.
  public func object(in picture: FinderPicture, points: [[Double]], exclude: [[Double]]) -> ReferenceMatte? {
    let reading: ObjectSelection.Reading? = lock.withLock {
      if let kept = self.reading, kept.picture == picture { return kept.reading }
      guard let image = Self.image(picture) else { return nil }
      let made = ObjectSelection.Reading(image)
      self.reading = (picture, made)
      return made
    }
    guard let reading else { return nil }
    return ObjectSelection.select(in: reading, points: points, exclude: exclude).flatMap { Self.matte(of: $0) }
  }

  /// The depth model's estimate; nil when this build has no model.
  public func depth(in picture: FinderPicture) -> DepthMap? {
    lock.withLock {
      if let kept = lastDepth, kept.picture == picture { return kept.map }
      if estimator == nil, let models, estimatorFailed.map({ Date().timeIntervalSince($0) > 30 }) ?? true {
        estimator = try? DepthEstimator(folder: models)
        estimatorFailed = estimator == nil ? Date() : nil
      }
      guard let estimator, let image = Self.image(picture) else { return nil }
      let map = try? estimator.depth(of: image)
      lastDepth = (picture, map)
      return map
    }
  }

  private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

  /// The picture as an image for Vision and Core ML.
  static func image(_ picture: FinderPicture) -> CGImage? {
    guard let provider = CGDataProvider(data: Data(picture.rgb) as CFData) else { return nil }
    return CGImage(
      width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: picture.width * 3, space: sRGB,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil, shouldInterpolate: true,
      intent: .defaultIntent)
  }

  /// A one-channel mask from Vision (8-bit, half or full floats), rows from the top.
  static func matte(of buffer: CVPixelBuffer) -> ReferenceMatte? {
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    guard width > 0, height > 0 else { return nil }
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
    var values = [Float](repeating: 0, count: width * height)
    switch CVPixelBufferGetPixelFormatType(buffer) {
    case kCVPixelFormatType_OneComponent8:
      for row in 0..<height {
        let line = base.advanced(by: row * rowBytes).assumingMemoryBound(to: UInt8.self)
        for column in 0..<width { values[row * width + column] = Float(line[column]) / 255 }
      }
    case kCVPixelFormatType_OneComponent32Float:
      for row in 0..<height {
        let line = base.advanced(by: row * rowBytes).assumingMemoryBound(to: Float.self)
        for column in 0..<width { values[row * width + column] = min(1, max(0, line[column])) }
      }
    case kCVPixelFormatType_OneComponent16Half:
      let converted = values.withUnsafeMutableBytes { out -> vImage_Error in
        var source = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
        var target = vImage_Buffer(data: out.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
        return vImageConvert_Planar16FtoPlanarF(&source, &target, vImage_Flags(kvImageNoFlags))
      }
      guard converted == kvImageNoError else { return nil }
      values = values.map { min(1, max(0, $0)) }
    default:
      return nil
    }
    return ReferenceMatte(width: width, height: height, values: values)
  }

  /// A grey mask picture (a selection Vision made) as a matte: its values as they are, unconverted,
  /// rows from the top.
  static func matte(of mask: CGImage) -> ReferenceMatte? {
    let width = mask.width
    let height = mask.height
    guard width > 0, height > 0 else { return nil }
    // Vision supplies a grey image. Drawing in its own space keeps coverage values
    // unchanged and handles row padding and bit depth without assuming a layout.
    let space = mask.colorSpace.flatMap { $0.model == .monochrome ? $0 : nil } ?? CGColorSpaceCreateDeviceGray()
    var pixels = [UInt8](repeating: 0, count: width * height)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
      guard
        let context = CGContext(
          data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
          space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return false }
      context.draw(mask, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { return nil }
    return ReferenceMatte(width: width, height: height, values: pixels.map { Float($0) / 255 })
  }
}

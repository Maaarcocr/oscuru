import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import OscuruCore
import OscuruGPU
import Vision

/// What the phone's models find in a picture, as mattes for the renderer's masks: grey, 0 to 1,
/// over the whole picture, rows from the top. They only find what is there; they never make pixels.
enum Finding {
  /// The picture's subjects: Vision's foreground instances, all of them. Nil when it finds none.
  static func subject(in picture: CGImage) -> Matte? {
    let handler = VNImageRequestHandler(cgImage: picture, options: [:])
    let request = VNGenerateForegroundInstanceMaskRequest()
    do {
      try handler.perform([request])
      guard let observation = request.results?.first, !observation.allInstances.isEmpty else { return nil }
      return matte(of: try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler))
    } catch {
      return nil
    }
  }

  /// Every person, from Vision's person segmentation. Nil when it cannot run.
  static func people(in picture: CGImage) -> Matte? {
    let handler = VNImageRequestHandler(cgImage: picture, options: [:])
    let request = VNGeneratePersonSegmentationRequest()
    request.qualityLevel = .accurate
    request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    do {
      try handler.perform([request])
      guard let buffer = request.results?.first?.pixelBuffer else { return nil }
      return matte(of: buffer)
    } catch {
      return nil
    }
  }

  /// How far each part of the picture is, nearest 0 to farthest 1, on the depth map's grid.
  static func depth(_ map: DepthMap) -> Matte {
    Matte(width: map.width, height: map.height, values: map.values)
  }

  /// The sky (`SkyMatte`), from the depth map and the picture it was estimated from; nil when there
  /// is none.
  static func sky(_ map: DepthMap, picture: CGImage) -> Matte? {
    // The picture's brightness on the map's grid, rows from the top.
    var luma = [UInt8](repeating: 0, count: map.width * map.height)
    let drawn = luma.withUnsafeMutableBytes { buffer -> Bool in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: map.width, height: map.height, bitsPerComponent: 8, bytesPerRow: map.width,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return false }
      context.interpolationQuality = .medium
      context.draw(picture, in: CGRect(x: 0, y: 0, width: map.width, height: map.height))
      return true
    }
    guard drawn,
      let sky = SkyMatte.estimate(inverseDepth: map.inverseDepth, luma: luma.map { Float($0) / 255 }, width: map.width, height: map.height)
    else { return nil }
    return Matte(width: map.width, height: map.height, values: sky)
  }

  /// A one-channel mask from Vision (8-bit, half or full floats), rows from the top.
  static func matte(of buffer: CVPixelBuffer) -> Matte? {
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
    return Matte(width: width, height: height, values: values)
  }

  /// A grey mask picture (a selection Vision made) as a matte: its values as they are, unconverted,
  /// rows from the top.
  static func matte(of mask: CGImage) -> Matte? {
    let width = mask.width
    let height = mask.height
    guard width > 0, height > 0 else { return nil }
    // Vision supplies a grey image. Drawing in its own space keeps coverage values
    // unchanged and handles row padding and bit depth without assuming a layout.
    let space = mask.colorSpace.flatMap { $0.model == .monochrome ? $0 : nil } ?? CGColorSpaceCreateDeviceGray()
    var pixels = [UInt8](repeating: 0, count: width * height)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
      guard let context = CGContext(
        data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
        space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return false }
      context.draw(mask, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { return nil }
    return Matte(width: width, height: height, values: pixels.map { Float($0) / 255 })
  }
}

import CoreGraphics
import Foundation
import ImageIO
import RawTestFiles
import UniformTypeIdentifiers
import XCTest

import OscuruCore

@testable import OscuruEngine

/// Apple's decoders for the raw tiles Oscuru's reader leaves to the platform (`RawCodecs.system`):
/// the samples come back as stored, whatever layout Image I/O hands them over in.
final class SystemCodecsTests: XCTestCase {
  /// An image of `planes` channels (1 grey, 3 RGB) of `bits`-bit samples (floats when `float`),
  /// rows from the top, written by Image I/O as a `type` file.
  private func file(_ type: UTType, width: Int, height: Int, planes: Int, bits: Int, float: Bool = false, _ samples: [Double]) throws -> Data {
    var bytes = Data()
    var info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
    switch (bits, float) {
    case (8, _):
      bytes = Data(samples.map { UInt8($0) })
    case (16, false):
      for s in samples { withUnsafeBytes(of: UInt16(s).bigEndian) { bytes.append(contentsOf: $0) } }
      info.insert(CGBitmapInfo(rawValue: CGImageByteOrderInfo.order16Big.rawValue))
    case (16, true):
      for s in samples { withUnsafeBytes(of: Float16(Float(s)).bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
      info.insert(.floatComponents)
      info.insert(CGBitmapInfo(rawValue: CGImageByteOrderInfo.order16Little.rawValue))
    default:
      for s in samples { withUnsafeBytes(of: Float(s).bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
      info.insert(.floatComponents)
      info.insert(CGBitmapInfo(rawValue: CGImageByteOrderInfo.order32Little.rawValue))
    }
    let space = try XCTUnwrap(CGColorSpace(name: planes == 1 ? CGColorSpace.linearGray : CGColorSpace.linearSRGB))
    let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
    let image = try XCTUnwrap(
      CGImage(
        width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * planes, bytesPerRow: width * planes * bits / 8,
        space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let out = NSMutableData()
    let destination = try XCTUnwrap(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
    XCTAssertTrue(CGImageDestinationFinalize(destination), "writing \(type.identifier)")
    return out as Data
  }

  func testWholeNumberSamplesComeBackAsStored() throws {
    let (width, height) = (16, 8)
    for planes in [1, 3] {
      let count = width * height * planes
      for (bits, top) in [(16, 65536), (8, 256)] {
        let values = (0..<count).map { Double(($0 * 40503 + 17) % top) }
        let tile = try SystemCodecs.tile(try file(.png, width: width, height: height, planes: planes, bits: bits, values))
        XCTAssertEqual(tile.width, width)
        XCTAssertEqual(tile.height, height)
        XCTAssertEqual(tile.planes, planes, "\(planes) planes, \(bits) bits")
        XCTAssertEqual(tile.samples, values.map(Float.init), "\(planes) planes, \(bits) bits")
      }
    }
  }

  func testFloatSamplesComeBackAsStored() throws {
    let (width, height) = (8, 4)
    // Below 0 and above 1 too: a float picture keeps both.
    let values = (0..<(width * height * 3)).map { Double($0) / 9 - 1.5 }
    var formats: [(UTType, Int)] = [(.tiff, 32)]
    if let exr = UTType(filenameExtension: "exr") { formats.append((exr, 16)) }
    var read = 0
    for (type, bits) in formats {
      let data = try file(type, width: width, height: height, planes: 3, bits: bits, float: true, values)
      let source = CGImageSourceCreateWithData(data as CFData, nil)
      let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
      // A format this Image I/O writes without floats tells nothing here.
      guard (properties?[kCGImagePropertyIsFloat] as? Bool) == true else { continue }
      let tile = try SystemCodecs.tile(data)
      XCTAssertEqual(tile.planes, 3)
      for (got, wanted) in zip(tile.samples, values) {
        XCTAssertEqual(Double(got), wanted, accuracy: bits == 16 ? 2e-3 * max(1, abs(wanted)) : 1e-6, "\(type.identifier)")
      }
      read += 1
    }
    XCTAssertGreaterThan(read, 0, "no float file was written to read back")
  }

  /// A linear raw whose picture is a lossy JPEG (DNG compression 34892): Oscuru's own developer
  /// reads it through Apple's JPEG decoder, and the engine draws it.
  func testALossyJPEGRawIsDevelopedByOscurusOwnDeveloper() throws {
    let (width, height) = (64, 48)
    let values = (0..<(width * height * 3)).map { i -> Double in
      let x = (i / 3) % width, y = (i / 3) / width
      return Double(40 + (3 * x + 2 * y + 20 * (i % 3)) % 180)
    }
    let jpeg = try file(.jpeg, width: width, height: height, planes: 3, bits: 8, values)
    var raw = TestRaw(width: width, height: height, samples: [], planes: 3, white: 255)
    raw.bits = 8
    raw.compression = 34892
    raw.strip = [UInt8](jpeg)
    let data = raw.data()

    let tile = try SystemCodecs.tile(jpeg)
    for (got, wanted) in zip(tile.samples, values) { XCTAssertEqual(Double(got), wanted, accuracy: 8) }
    let stored = try RawFile(data: data).stored(codecs: .system)
    XCTAssertFalse(stored.isFloat)
    XCTAssertEqual(stored.integers, tile.samples.map { UInt16($0) })

    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lossy-\(UUID().uuidString).dng")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    XCTAssertTrue(try PhotoSession(url: url).ownRawDeveloper)
    let engine = Engine()
    let info = try engine.open(id: "lossy", url: url)
    XCTAssertTrue(info.isRaw)
    let image = try engine.image(id: "lossy", state: EditingState(defaults: info.defaults), options: RenderOptions(maxEdge: 0))
    XCTAssertEqual(image.width, width)
    XCTAssertEqual(image.height, height)
  }
}

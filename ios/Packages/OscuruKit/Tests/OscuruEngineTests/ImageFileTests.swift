import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

import OscuruCore
import OscuruGPU
@testable import OscuruEngine

final class ImageFileTests: XCTestCase {
  /// Display P3 primaries, red on top and blue below. JPEG deliberately stores
  /// its rows sideways to exercise orientation metadata and cropped strips.
  private func file(_ type: UTType, w: Int, h: Int, orientation: Int = 1) throws -> URL {
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    for i in 0..<(w * h) {
      bytes[i * 4 + (i / w < h / 2 ? 0 : 2)] = 255
      bytes[i * 4 + 3] = 255
    }
    let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
    let image = try XCTUnwrap(CGImage(
      width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
      space: CGColorSpace(name: CGColorSpace.displayP3)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(type.preferredFilenameExtension!)
    let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return url
  }

  /// Read stage 1 directly. At the output end a conversion to sRGB could hide
  /// clipping of out-of-gamut P3 primaries in the native adapter.
  private func colour(_ session: PhotoSession, x: Int, y: Int, k: Int = 1) throws -> [Float] {
    let source = try XCTUnwrap(session.developer().source as? RasterSource)
    let gpu = try GPU.shared()
    let texture = try gpu.texture(width: 1, height: 1, format: .rgba16Float)
    var commands = Commands()
    try source.develop(
      PixelRect(x: x, y: y, width: 1, height: 1), scale: 1 / Double(k), settings: .init(whiteBalance: .asShot),
      gpu: gpu, into: texture, at: (0, 0), commands: &commands)
    let read = commands.read(texture)
    try gpu.run(commands)
    return read.floats
  }

  func testJPEGReadsOrientedStripsAndReopensAfterMemoryPressure() throws {
    let url = try file(.jpeg, w: 96, h: 64, orientation: 6)
    defer { try? FileManager.default.removeItem(at: url) }
    let session = try PhotoSession(url: url)
    XCTAssertFalse(session.isRaw)
    XCTAssertEqual(session.orientation, 6)
    XCTAssertEqual(session.size, CGSize(width: 64, height: 96))
    let left = try colour(session, x: 8, y: 8)
    let right = try colour(session, x: 50, y: 8)
    XCTAssertGreaterThan(left[2], left[0] + 0.4)
    XCTAssertGreaterThan(right[0], right[2] + 0.4)
    session.letGo()
    XCTAssertEqual(try colour(session, x: 8, y: 8), left)
  }

  func testHEICDecodesWithTheSameRasterDeveloper() throws {
    let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
    try XCTSkipUnless(writable.contains(UTType.heic.identifier), "No HEIC writer on this Mac")
    let url = try file(.heic, w: 128, h: 128)
    defer { try? FileManager.default.removeItem(at: url) }
    let session = try PhotoSession(url: url)
    let top = try colour(session, x: 64, y: 16)
    let bottom = try colour(session, x: 64, y: 112)
    XCTAssertGreaterThan(top[0], top[2] + 0.4)
    XCTAssertGreaterThan(bottom[2], bottom[0] + 0.4)
  }

  func testDisplayP3SurvivesBothThePreviewAndFullDecoder() throws {
    let url = try file(.png, w: 3072, h: 144)
    defer { try? FileManager.default.removeItem(at: url) }
    let session = try PhotoSession(url: url)
    let toP3 = RenderPlan.Output.matrix(.displayP3)
    for k in [3, 1] {
      let red = try colour(session, x: 12, y: 8, k: k)
      for row in 0..<3 {
        var channel: Float = 0
        for c in 0..<3 { channel += Float(toP3[3 * row + c]) * red[c] }
        XCTAssertEqual(channel, row == 0 ? 1 : 0, accuracy: 0.015)
      }
    }
  }

  func testOddPreviewEdgeDoesNotDependOnWhichScaleWasOpenedFirst() throws {
    let url = try file(.png, w: 5120, h: 257)
    defer { try? FileManager.default.removeItem(at: url) }
    let session = try PhotoSession(url: url)
    _ = try colour(session, x: 2, y: 64, k: 4)
    let afterPreview = try colour(session, x: 2, y: 128, k: 2)
    session.letGo()
    let fresh = try colour(session, x: 2, y: 128, k: 2)
    XCTAssertGreaterThan(fresh[2], fresh[0] + 0.4)
    XCTAssertEqual(afterPreview, fresh)
  }

  func testVisionMaskValuesAndTopRowSurvivePadding() throws {
    let provider = try XCTUnwrap(CGDataProvider(data: Data([0, 128, 255, 88, 192, 64, 32, 99]) as CFData))
    let mask = try XCTUnwrap(CGImage(
      width: 3, height: 2, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 4,
      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let matte = try XCTUnwrap(VisionFinder.matte(of: mask))
    XCTAssertEqual(matte.values, [0, 128, 255, 192, 64, 32].map { Float($0) / 255 })
  }
}

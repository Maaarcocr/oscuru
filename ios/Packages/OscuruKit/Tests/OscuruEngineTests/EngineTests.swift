import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

import OscuruCore

@testable import OscuruEngine

/// The engine as the app uses it: sizes and regions, colour spaces, directions of rotation and
/// white balance, masks through Vision and the depth model, exports in tiles, RAW files through
/// the decoder, and a shot's frames. (Each stage's maths is pinned against the reference renderer
/// in OscuruGPUTests.)
final class EngineTests: XCTestCase {
  private var directory: URL!
  private var engine: Engine!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent("oscuru-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    engine = Engine()
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directory)
  }

  // MARK: Helpers

  typealias RGB = (r: Double, g: Double, b: Double)

  /// Writes an sRGB PNG whose pixels come from `paint(x, y)`, with y counted from the top.
  private func makePNG(_ name: String, width: Int, height: Int, paint: (Int, Int) -> RGB) throws -> URL {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        let colour = paint(x, y)
        let offset = (y * width + x) * 4
        bytes[offset] = UInt8(max(0, min(255, (colour.r * 255).rounded())))
        bytes[offset + 1] = UInt8(max(0, min(255, (colour.g * 255).rounded())))
        bytes[offset + 2] = UInt8(max(0, min(255, (colour.b * 255).rounded())))
      }
    }
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    let image = CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let url = directory.appendingPathComponent(name)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return url
  }

  private func grey(_ value: Double) -> (Int, Int) -> RGB {
    { _, _ in (value, value, value) }
  }

  private struct Pixels {
    let data: Data
    let width: Int
    let height: Int

    func at(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
      let offset = (y * width + x) * 4
      return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
    }

    var mean: (r: Double, g: Double, b: Double) {
      var sums = (0.0, 0.0, 0.0)
      for index in 0..<(width * height) {
        sums.0 += Double(data[index * 4])
        sums.1 += Double(data[index * 4 + 1])
        sums.2 += Double(data[index * 4 + 2])
      }
      let count = Double(width * height)
      return (sums.0 / count, sums.1 / count, sums.2 / count)
    }
  }

  private struct Size: Equatable {
    let width: Int
    let height: Int
  }

  /// Renders through the same paths the app uses and returns the picture's size and its pixels.
  private func render(_ id: String, _ state: EditingState = EditingState(), maxEdge: Double = 512, fullFrame: Bool = false, region: CGRect? = nil) throws -> (Size, Pixels) {
    let options = RenderOptions(maxEdge: maxEdge, fullFrame: fullFrame, region: region)
    let image = try engine.image(id: id, state: state, options: options)
    let bitmap = try engine.bitmap(id: id, state: state, options: options, longEdge: 512)
    return (Size(width: image.width, height: image.height), Pixels(data: bitmap.pixels, width: bitmap.width, height: bitmap.height))
  }

  /// A state changed from an untouched photo's.
  private func state(_ change: (inout EditingState) throws -> Void) throws -> EditingState {
    var state = EditingState()
    try change(&state)
    return state
  }

  // MARK: Opening

  func testOpenReportsSizeAndDefaults() throws {
    let url = try makePNG("plain.png", width: 60, height: 40, paint: grey(0.5))
    let info = try engine.open(id: "a", url: url)
    XCTAssertEqual(info.width, 60)
    XCTAssertEqual(info.height, 40)
    XCTAssertFalse(info.isRaw)
    XCTAssertEqual(info.fileName, "plain.png")
    XCTAssertEqual(info.defaults, PhotoDefaults())
  }

  func testOpeningSomethingThatIsNotAnImageFails() throws {
    let url = directory.appendingPathComponent("notes.txt")
    try Data("hello".utf8).write(to: url)
    XCTAssertThrowsError(try engine.open(id: "a", url: url))
  }

  func testRenderingAnUnknownSessionFails() {
    XCTAssertThrowsError(try engine.image(id: "nope", state: EditingState(), options: RenderOptions()))
    XCTAssertThrowsError(try engine.jpeg(id: "nope", state: EditingState(), options: RenderOptions()))
  }

  // MARK: Output

  func testAnUntouchedPictureKeepsItsColours() throws {
    let url = try makePNG("ramp.png", width: 64, height: 32) { x, _ in
      let value = Double(x) / 63
      return (value, value * 0.5, 1 - value)
    }
    _ = try engine.open(id: "a", url: url)
    let (result, pixels) = try render("a")
    XCTAssertEqual(result, Size(width: 64, height: 32))
    for x in [0, 20, 40, 63] {
      let expected = Double(x) / 63
      let pixel = pixels.at(x, 10)
      XCTAssertEqual(Double(pixel.r), expected * 255, accuracy: 3)
      XCTAssertEqual(Double(pixel.g), expected * 0.5 * 255, accuracy: 3)
      XCTAssertEqual(Double(pixel.b), (1 - expected) * 255, accuracy: 3)
      XCTAssertEqual(pixel.a, 255)
    }
  }

  func testBitmapIsTopRowFirst() throws {
    let url = try makePNG("halves.png", width: 20, height: 20) { _, y in y < 10 ? (1, 0, 0) : (0, 0, 1) }
    _ = try engine.open(id: "a", url: url)
    let (_, pixels) = try render("a")
    XCTAssertGreaterThan(pixels.at(10, 2).r, 200)
    XCTAssertGreaterThan(pixels.at(10, 17).b, 200)
  }

  func testPreviewsAreScaledAndExportsAreNot() throws {
    let url = try makePNG("big.png", width: 400, height: 200, paint: grey(0.4))
    _ = try engine.open(id: "a", url: url)
    let (preview, _) = try render("a", maxEdge: 100)
    XCTAssertEqual(preview, Size(width: 100, height: 50))
    let (full, _) = try render("a", maxEdge: 0)
    XCTAssertEqual(full, Size(width: 400, height: 200))
  }

  func testAnEditsPlanIsMadeOnceForEverySpaceItIsDrawnIn() throws {
    let url = try makePNG("plan.png", width: 64, height: 48, paint: grey(0.4))
    let session = try PhotoSession(url: url)
    let defaults = session.info.defaults
    var edited = try state { try $0.set(["Exposure2012": 0.5, "Saturation": 20, "Vibrance": 15]) }
    edited.crop.width = 0.5
    let screen = session.plan(edited, defaults: defaults, space: .displayP3)
    let model = session.plan(edited, defaults: defaults, space: .sRGB)
    XCTAssertEqual(screen.output.space, .displayP3)
    XCTAssertEqual(model.output.space, .sRGB)
    var sameButEncoded = model
    sameButEncoded.output = screen.output
    XCTAssertEqual(sameButEncoded, screen, "only the encoding differs")
    // Kept or made afresh, it is the same plan.
    XCTAssertEqual(screen, RenderPlan(state: edited, defaults: defaults, aspect: 64.0 / 48.0, output: RenderPlan.Output(space: .displayP3)))
    // The whole frame has no crop; another edit is another plan.
    XCTAssertNotEqual(session.plan(edited, defaults: defaults, space: .displayP3, fullFrame: true).stages, screen.stages)
    try edited.set(["Exposure2012": 1])
    XCTAssertNotEqual(session.plan(edited, defaults: defaults, space: .displayP3).stages, screen.stages)
  }

  func testExportWritesAFullResolutionFile() throws {
    let url = try makePNG("big.png", width: 400, height: 200, paint: grey(0.4))
    let original = try Data(contentsOf: url)
    _ = try engine.open(id: "a", url: url)
    var turned = EditingState()
    turned.crop.rotation = 90
    let target = directory.appendingPathComponent("export.jpg")
    let size = try engine.export(id: "a", state: turned, to: target)
    XCTAssertEqual(size.width, 200)
    XCTAssertEqual(size.height, 400)
    let written = try XCTUnwrap(CGImageSourceCreateWithURL(target as CFURL, nil))
    let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(written, 0, nil))
    XCTAssertEqual(image.width, 200)
    XCTAssertEqual(image.height, 400)
    // The original is only ever read.
    XCTAssertEqual(try Data(contentsOf: url), original)
  }

  /// A full-size export of a photo larger than the coarse tier allows whole is rendered in tiles.
  /// Across the seams it must be the very picture rendered whole, with clarity, halation and a
  /// grown, feathered local adjustment reaching over them, and it keeps the original's capture
  /// details.
  func testAnExportRenderedInTilesIsThePictureRenderedWhole() throws {
    let (width, height) = (2600, 1400)
    // Stripes and a gradient, so a misplaced or cut-off tile would show.
    let url = try makePNG("tiles.png", width: width, height: height) { x, y in
      let stripe = (x / 60 + y / 100) % 2 == 0 ? 0.25 : 0.0
      return (0.2 + stripe + Double(x) / 6500, 0.3 + Double(y) / 3500, 0.6 - stripe)
    }
    _ = try engine.open(id: "a", url: url)
    let edited = try state {
      try $0.set(["Exposure2012": 0.3, "Clarity2012": 60, "Texture": 30, "HalationAmount": 50, "HalationRadius": 40, "PostCropVignetteAmount": -40])
      try $0.setLocal(
        name: "lift",
        settings: [
          "mask": ["area": ["type": "radial", "x": 0.5, "y": 0.45, "width": 0.6, "height": 0.4, "feather": 0.5], "grow": 0.03],
          "settings": ["LocalExposure2012": 0.5, "LocalTemperature": -20],
        ])
    }

    let saved = Engine.exportTileEdge
    defer { Engine.exportTileEdge = saved }
    func export(tile: Int, to name: String) throws -> CGImageSource {
      Engine.exportTileEdge = tile
      let target = directory.appendingPathComponent(name)
      let size = try engine.export(id: "a", state: edited, to: target)
      XCTAssertEqual(size.width, width)
      XCTAssertEqual(size.height, height)
      return try XCTUnwrap(CGImageSourceCreateWithURL(target as CFURL, nil))
    }
    let once = try export(tile: 1 << 20, to: "whole.jpg")
    let written = try export(tile: 700, to: "tiles.jpg")  // four across, two down, the last ones short
    func pixels(_ source: CGImageSource) throws -> [UInt8] {
      let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
      var data = [UInt8](repeating: 0, count: width * height * 4)
      let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
      try data.withUnsafeMutableBytes { buffer in
        let context = try XCTUnwrap(
          CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      }
      return data
    }
    let a = try pixels(once)
    let b = try pixels(written)
    var worst = 0
    var total = 0
    for index in 0..<a.count where index % 4 != 3 {
      let difference = abs(Int(a[index]) - Int(b[index]))
      worst = max(worst, difference)
      total += difference
    }
    XCTAssertLessThan(Double(total) / Double(width * height * 3), 0.3, "rendered in tiles, it is the picture rendered whole")
    // A tile out of place by even a row would differ by 50 or more at the stripes' edges; the
    // JPEG's own rounding of near-equal pictures stays within a few levels.
    XCTAssertLessThanOrEqual(worst, 16, "and no seam or tile out of place shows")

    let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(written, 0, nil) as? [String: Any])
    XCTAssertEqual(properties[kCGImagePropertyOrientation as String] as? Int ?? 1, 1)
    XCTAssertEqual(properties[kCGImagePropertyPixelWidth as String] as? Int, width)
  }

  /// On a large render (a zoom into part of a big photo, an export) a mask that snaps to the
  /// photo's edges is worked out on a small development, rather than by developing the whole frame
  /// at full size. It must be the same mask: a zoom into a corner looks like that corner of the
  /// whole photo.
  func testAZoomIntoABigPhotoSnapsMasksAsTheWholePhotoDoes() throws {
    // 4096 × 3072: a hard edge for the mask to snap to, and texture.
    let url = try makePNG("big-edge.png", width: 4096, height: 3072) { x, y in
      let base = x < 1500 ? 0.75 : 0.2
      return (base, base * 0.9 + Double((x / 64 + y / 64) % 2) * 0.05, base * 0.8)
    }
    _ = try engine.open(id: "b", url: url)
    // A soft gradient across the edge, snapped to it, darkening what it covers.
    let darkened = try state {
      try $0.setLocal(
        name: "edge",
        settings: [
          "mask": ["area": ["type": "linear", "from": [0.3, 0.5], "to": [0.45, 0.5]], "refine": 1], "settings": ["LocalExposure2012": -1.3],
        ])
    }
    // The whole photo at preview size (masks worked out on the frame itself), and its top-left
    // quarter at twice that (the frame then 4096 across: masks worked out on a first pass).
    let whole = try render("b", darkened, maxEdge: 2048).1
    let zoom = try render("b", darkened, maxEdge: 2048, region: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)).1
    // `render` reads both back at 512 across: the zoom's (x, y) is the whole's (x / 2, y / 2).
    XCTAssertEqual(whole.width, 512)
    XCTAssertEqual(zoom.width, 512)
    var total = 0.0
    var count = 0.0
    for y in stride(from: 2, to: zoom.height - 2, by: 3) {
      for x in stride(from: 2, to: zoom.width - 2, by: 3) {
        let a = whole.at(x / 2, y / 2)
        let b = zoom.at(x, y)
        total += Double(abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b)) / 3
        count += 1
      }
    }
    XCTAssertLessThan(total / count, 8, "the corner, zoomed, is that corner of the whole photo")
    // The snapped mask darkens up to the photo's edge (1500 of 4096 across, so 0.73 of the zoom):
    // just left of it is the bright side darkened (undarkened it would be about 190).
    let edge = Int(0.732 * Double(zoom.width))
    XCTAssertLessThan(zoom.at(edge - 12, zoom.height / 2).r, 160)
  }

  func testTheCaptureDetailsOfARawAreMadeTrueOfItsJPEG() {
    let source: [String: Any] = [
      kCGImagePropertyPixelWidth as String: 4032, kCGImagePropertyDepth as String: 16, kCGImagePropertyOrientation as String: 6,
      kCGImagePropertyDNGDictionary as String: ["DNGVersion": [1, 4, 0, 0]],
      kCGImagePropertyTIFFDictionary as String: [kCGImagePropertyTIFFOrientation as String: 6, kCGImagePropertyTIFFModel as String: "iPhone", kCGImagePropertyTIFFCompression as String: 7],
      kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifISOSpeedRatings as String: [1600], kCGImagePropertyExifPixelXDimension as String: 4032],
    ]
    let made = Engine.exportProperties(source, width: 3024, height: 4032, quality: 0.95)
    XCTAssertNil(made[kCGImagePropertyPixelWidth as String])
    XCTAssertNil(made[kCGImagePropertyDepth as String])
    XCTAssertNil(made[kCGImagePropertyDNGDictionary as String], "the sensor's layout is not the JPEG's")
    XCTAssertEqual(made[kCGImagePropertyOrientation as String] as? Int, 1, "the turn is in the pixels")
    let tiff = made[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
    XCTAssertEqual(tiff?[kCGImagePropertyTIFFOrientation as String] as? Int, 1)
    XCTAssertEqual(tiff?[kCGImagePropertyTIFFModel as String] as? String, "iPhone", "the camera is still named")
    XCTAssertNil(tiff?[kCGImagePropertyTIFFCompression as String])
    let exif = made[kCGImagePropertyExifDictionary as String] as? [String: Any]
    XCTAssertEqual(exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [Int], [1600], "and how it was taken")
    XCTAssertEqual(exif?[kCGImagePropertyExifPixelXDimension as String] as? Int, 3024)
  }

  func testThePictureForTheModelIsAJPEGOfTheRequestedSize() throws {
    let url = try makePNG("big.png", width: 400, height: 200, paint: grey(0.4))
    _ = try engine.open(id: "a", url: url)
    let data = try engine.jpeg(id: "a", state: EditingState(), options: RenderOptions(maxEdge: 200))
    XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8])
    let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
    let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    XCTAssertEqual(image.width, 200)
    XCTAssertEqual(image.height, 100)
  }

  func testARegionZoomsIntoPartOfTheFrame() throws {
    // Left half red, right half blue; the top-right quarter is asked for.
    let url = try makePNG("sides.png", width: 400, height: 200) { x, _ in x < 200 ? (1, 0, 0) : (0, 0, 1) }
    _ = try engine.open(id: "a", url: url)
    let (size, pixels) = try render("a", maxEdge: 0, region: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
    XCTAssertEqual(size, Size(width: 200, height: 100))
    XCTAssertGreaterThan(pixels.at(10, 10).b, 200)
    XCTAssertLessThan(pixels.at(10, 10).r, 60)
    // A small region of a large photo comes back at up to the requested size, from full-resolution data.
    let (zoomed, _) = try render("a", maxEdge: 50, region: CGRect(x: 0, y: 0, width: 0.25, height: 0.25))
    XCTAssertEqual(zoomed, Size(width: 50, height: 25))
  }

  // MARK: Light

  func testProcessedExposureMatchesLightroomAcrossTheGreyScale() throws {
    // Lightroom Classic, tagged sRGB, sharpening and noise reduction off.
    // These are 8-bit sRGB samples of the same grey ramp at each exposure.
    let input = [0, 16, 32, 64, 96, 128, 160, 192, 224, 240, 255]
    let cases: [(Double, [Int])] = [
      (-2.25, [0, 4, 9, 18, 30, 44, 60, 82, 115, 140, 183]),
      (-1, [0, 9, 18, 38, 60, 83, 108, 141, 185, 213, 255]),
      (0, input),
      (1, [0, 28, 55, 102, 146, 181, 207, 229, 245, 251, 255]),
    ]
    let url = try makePNG("ramp.png", width: input.count * 16, height: 16) { x, _ in
      let level = Double(input[x / 16]) / 255
      return (level, level, level)
    }
    _ = try engine.open(id: "a", url: url)
    for (ev, expected) in cases {
      let edit = try state { try $0.set(["Exposure2012": .number(ev)]) }
      let (_, pixels) = try render("a", edit)
      XCTAssertEqual(expected.count, input.count)
      for (i, code) in expected.enumerated() {
        let p = pixels.at(i * 16 + 8, 8)
        for channel in [p.r, p.g, p.b] {
          XCTAssertEqual(channel, code, accuracy: 1, "Grey \(input[i]) at \(ev) EV")
        }
      }
    }
  }

  func testLocalExposureDoublesLinearLightAtOneStop() throws {
    let url = try makePNG("grey.png", width: 16, height: 16, paint: grey(0.5))
    _ = try engine.open(id: "a", url: url)
    let edit = try state {
      try $0.setLocal(name: "light", settings: ["mask": ["area": ["type": "frame"]], "settings": ["LocalExposure2012": 1]])
    }
    let (_, pixels) = try render("a", edit)
    // Local exposure applies a gain directly. sRGB 128 becomes 175 at twice the linear intensity.
    XCTAssertEqual(pixels.mean.g, 175, accuracy: 1)
  }

  func testShadowAndHighlightRecoveryMoveTheRightWay() throws {
    let url = try makePNG("split.png", width: 64, height: 64) { x, _ in x < 32 ? (0.12, 0.12, 0.12) : (0.92, 0.92, 0.92) }
    _ = try engine.open(id: "a", url: url)
    let (_, before) = try render("a")
    let (_, after) = try render("a", try state { try $0.set(["Shadows2012": 80, "Highlights2012": -70]) })
    XCTAssertGreaterThan(after.at(8, 32).g, before.at(8, 32).g + 3, "shadows should open")
    XCTAssertLessThan(after.at(56, 32).g, before.at(56, 32).g - 3, "highlights should come down")
  }

  func testLocalContrastLeavesFlatAreasAlone() throws {
    let url = try makePNG("grey.png", width: 64, height: 64, paint: grey(0.5))
    _ = try engine.open(id: "a", url: url)
    let (_, pixels) = try render("a", try state { try $0.set(["Clarity2012": 70, "Texture": -60]) })
    XCTAssertEqual(pixels.at(32, 32).g, 128, accuracy: 3)
    XCTAssertEqual(pixels.at(1, 1).g, 128, accuracy: 3)
  }

  // MARK: White balance

  func testHigherTemperatureIsWarmerAndPositiveTintIsMagenta() throws {
    let url = try makePNG("grey.png", width: 16, height: 16, paint: grey(0.5))
    _ = try engine.open(id: "a", url: url)
    let warmMean = try render("a", try state { try $0.set(["Temperature": 9000, "Tint": 0]) }).1.mean
    XCTAssertGreaterThan(warmMean.r, warmMean.b + 5, "a higher temperature should warm the photo")

    let coolMean = try render("a", try state { try $0.set(["Temperature": 4500, "Tint": 0]) }).1.mean
    XCTAssertGreaterThan(coolMean.b, coolMean.r + 5, "a lower temperature should cool the photo")

    let magentaMean = try render("a", try state { try $0.set(["Temperature": 6500, "Tint": 60]) }).1.mean
    XCTAssertLessThan(magentaMean.g, (magentaMean.r + magentaMean.b) / 2 - 3, "a positive tint should be magenta")
  }

  // MARK: Geometry

  private func leftRedRightBlue() throws -> URL {
    try makePNG("sides.png", width: 80, height: 40) { x, _ in x < 40 ? (1, 0, 0) : (0, 0, 1) }
  }

  func testRotationIsClockwise() throws {
    _ = try engine.open(id: "a", url: try leftRedRightBlue())
    var turned = EditingState()
    turned.crop.rotation = 90
    let (result, pixels) = try render("a", turned)
    XCTAssertEqual(result, Size(width: 40, height: 80))
    // Turning clockwise brings the left side to the top.
    XCTAssertGreaterThan(pixels.at(20, 10).r, 200)
    XCTAssertGreaterThan(pixels.at(20, 70).b, 200)
  }

  func testFlipAndCrop() throws {
    _ = try engine.open(id: "a", url: try leftRedRightBlue())
    var flipped = EditingState()
    flipped.crop.flipHorizontal = true
    XCTAssertGreaterThan(try render("a", flipped).1.at(10, 20).b, 200)

    var cropped = EditingState()
    cropped.crop.x = 0.5
    cropped.crop.width = 0.5
    cropped.crop.y = 0.25
    cropped.crop.height = 0.5
    let (result, pixels) = try render("a", cropped)
    XCTAssertEqual(result, Size(width: 40, height: 20))
    XCTAssertGreaterThan(pixels.at(2, 2).b, 200)

    let (whole, _) = try render("a", cropped, fullFrame: true)
    XCTAssertEqual(whole, Size(width: 80, height: 40))
  }

  func testCropMeasuresFromTheTop() throws {
    let url = try makePNG("halves.png", width: 40, height: 40) { _, y in y < 20 ? (1, 0, 0) : (0, 0, 1) }
    _ = try engine.open(id: "a", url: url)
    var cropped = EditingState()
    cropped.crop.y = 0
    cropped.crop.height = 0.4
    let (_, pixels) = try render("a", cropped)
    XCTAssertGreaterThan(pixels.at(20, 8).r, 200)
  }

  func testStraighteningTrimsEmptyCorners() throws {
    let url = try makePNG("white.png", width: 120, height: 80, paint: grey(1))
    _ = try engine.open(id: "a", url: url)
    var straightened = EditingState()
    straightened.crop.angle = 10
    let (result, pixels) = try render("a", straightened)
    let trim = EditingState.straightenScale(angle: 10, aspect: 1.5)
    XCTAssertEqual(Double(result.width), 120 * trim, accuracy: 2)
    XCTAssertEqual(Double(result.height), 80 * trim, accuracy: 2)
    for (x, y) in [(1, 1), (pixels.width - 2, 1), (1, pixels.height - 2), (pixels.width - 2, pixels.height - 2)] {
      XCTAssertGreaterThan(pixels.at(x, y).g, 235, "corner \(x),\(y) should be photo, not empty")
    }
  }

  func testVignetteDarkensOrLightensTheCorners() throws {
    let url = try makePNG("grey.png", width: 80, height: 60, paint: grey(0.5))
    _ = try engine.open(id: "a", url: url)
    let darkened = try render("a", try state { try $0.set(["PostCropVignetteAmount": -100]) }).1
    XCTAssertEqual(darkened.at(40, 30).g, 128, accuracy: 4)
    XCTAssertLessThan(darkened.at(1, 1).g, 100)

    let lightened = try render("a", try state { try $0.set(["PostCropVignetteAmount": 100]) }).1
    XCTAssertGreaterThan(lightened.at(1, 1).g, 150)
  }

  // MARK: RAW

  /// An uncompressed DNG of a flat mid-grey scene: a Bayer mosaic, or already demosaiced
  /// ("linear", as Apple ProRAW is). `extended` adds the optional tags real cameras write.
  /// Apple's decoder ignores very small files (64 × 48 comes back empty), hence the size.
  private func makeDNG(
    _ name: String, width: Int = 320, height: Int = 240, linear: Bool = false, extended: Bool = false, level: UInt16 = 11796,
    toneCurve: [Float] = []
  ) throws -> URL {
    var extra = Data()
    var entries: [(tag: UInt16, type: UInt16, count: UInt32, value: Data)] = []
    func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
      withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
    func add(_ tag: UInt16, _ type: UInt16, _ count: Int, _ value: Data) {
      entries.append((tag, type, UInt32(count), value))
    }
    func short(_ tag: UInt16, _ values: [UInt16]) {
      add(tag, 3, values.count, values.reduce(Data()) { $0 + bytes($1) })
    }
    func long(_ tag: UInt16, _ values: [UInt32]) {
      add(tag, 4, values.count, values.reduce(Data()) { $0 + bytes($1) })
    }
    func byte(_ tag: UInt16, _ values: [UInt8]) {
      add(tag, 1, values.count, Data(values))
    }
    func ascii(_ tag: UInt16, _ text: String) {
      let data = Data(text.utf8) + Data([0])
      add(tag, 2, data.count, data)
    }
    func rational(_ tag: UInt16, signed: Bool, _ values: [Double]) {
      var data = Data()
      for value in values {
        data += bytes(Int32((value * 10000).rounded()))
        data += bytes(Int32(10000))
      }
      add(tag, signed ? 10 : 5, values.count, data)
    }

    let samples = linear ? 3 : 1
    let pixelBytes = width * height * 2 * samples
    long(254, [0])
    long(256, [UInt32(width)])
    long(257, [UInt32(height)])
    short(258, [UInt16](repeating: 16, count: samples))
    short(259, [1])
    short(262, [linear ? 34892 : 32803])
    ascii(271, "Oscuru")
    ascii(272, "Test Camera")
    long(273, [0])  // strip offset, patched below
    short(274, [1])
    short(277, [UInt16(samples)])
    long(278, [UInt32(height)])
    long(279, [UInt32(pixelBytes)])
    short(284, [1])
    if !linear {
      short(33421, [2, 2])
      byte(33422, [0, 1, 1, 2])
    }
    byte(50706, [1, 4, 0, 0])
    byte(50707, [1, 1, 0, 0])
    ascii(50708, "Oscuru Test Camera")
    long(50717, [UInt32](repeating: 65535, count: samples))
    // XYZ (D65) to linear sRGB, so the "camera" sees sRGB primaries.
    rational(50721, signed: true, [3.2406, -1.5372, -0.4986, -0.9689, 1.8758, 0.0415, 0.0557, -0.2040, 1.0570])
    rational(50728, signed: false, [1, 1, 1])
    short(50778, [21])
    if !toneCurve.isEmpty {
      add(50940, 11, toneCurve.count, toneCurve.reduce(Data()) { $0 + bytes($1.bitPattern) })
    }
    if extended {
      if !linear {
        byte(50710, [0, 1, 2])
        short(50711, [1])
      }
      short(50713, [1, 1])
      long(50714, [UInt32](repeating: 0, count: samples))
      rational(50718, signed: false, [1, 1])
      long(50719, [0, 0])
      long(50720, [UInt32(width), UInt32(height)])
      rational(50727, signed: false, [1, 1, 1])
      rational(50730, signed: true, [0])
      rational(50731, signed: false, [1])
      rational(50732, signed: false, [1])
      rational(50734, signed: false, [1])
      long(50829, [0, 0, UInt32(height), UInt32(width)])
    }
    entries.sort { $0.tag < $1.tag }

    let headerSize = 8
    let directorySize = 2 + entries.count * 12 + 4
    let extraStart = headerSize + directorySize
    var ifd = Data()
    ifd += bytes(UInt16(entries.count))
    var stripOffsetPosition = 0
    for entry in entries {
      ifd += bytes(entry.tag)
      ifd += bytes(entry.type)
      ifd += bytes(entry.count)
      if entry.tag == 273 { stripOffsetPosition = headerSize + ifd.count }
      if entry.value.count <= 4 {
        ifd += entry.value + Data(count: 4 - entry.value.count)
      } else {
        ifd += bytes(UInt32(extraStart + extra.count))
        extra += entry.value
        if extra.count % 2 == 1 { extra += Data([0]) }
      }
    }
    ifd += bytes(UInt32(0))

    var file = Data([0x49, 0x49]) + bytes(UInt16(42)) + bytes(UInt32(headerSize))
    file += ifd
    file += extra
    let stripOffset = UInt32(file.count)
    file.replaceSubrange(stripOffsetPosition..<(stripOffsetPosition + 4), with: bytes(stripOffset))
    var pixels = Data(capacity: pixelBytes)
    for _ in 0..<(width * height * samples) {
      pixels += bytes(level)
    }
    file += pixels
    let url = directory.appendingPathComponent(name)
    try file.write(to: url)
    return url
  }

  // MARK: Grain, halation, local adjustments

  private func spread(_ pixels: Pixels) -> Double {
    let mean = pixels.mean.g
    var sum = 0.0
    for y in 0..<pixels.height {
      for x in 0..<pixels.width {
        let d = Double(pixels.at(x, y).g) - mean
        sum += d * d
      }
    }
    return (sum / Double(pixels.width * pixels.height)).squareRoot()
  }

  func testCalibrationMovesColoursAndLeavesGreysAlone() throws {
    let greyURL = try makePNG("grey-calibration.png", width: 16, height: 16, paint: grey(0.5))
    let skyURL = try makePNG("sky.png", width: 16, height: 16) { _, _ in (0.25, 0.4, 0.75) }
    _ = try engine.open(id: "grey", url: greyURL)
    _ = try engine.open(id: "sky", url: skyURL)
    let calibrated = try state { try $0.set(["BlueSaturation": 80, "BlueHue": 40, "RedHue": 30]) }
    let grey = try render("grey", calibrated).1.mean
    XCTAssertEqual(grey.r, grey.g, accuracy: 1.5)
    XCTAssertEqual(grey.g, grey.b, accuracy: 1.5)
    let plain = try render("sky").1.mean
    let sky = try render("sky", try state { try $0.set(["BlueSaturation": 80]) }).1.mean
    XCTAssertGreaterThan(sky.b - sky.r, plain.b - plain.r + 5, "more blue saturation should make a sky more colourful")
  }

  func testGrainAddsTextureWithoutChangingBrightnessTheSameEveryTime() throws {
    _ = try engine.open(id: "g", url: try makePNG("grey.png", width: 400, height: 300, paint: grey(0.5)))
    let (_, plain) = try render("g")
    let grainy = try state { try $0.set(["GrainAmount": 60, "GrainSize": 100]) }
    let (_, first) = try render("g", grainy)
    XCTAssertLessThan(spread(plain), 1)
    XCTAssertGreaterThan(spread(first), 3, "grain shows")
    XCTAssertEqual(first.mean.g, plain.mean.g, accuracy: 3, "grain does not brighten or darken")
    XCTAssertEqual(try render("g", grainy).1.data, first.data, "the same grain every time")
  }

  func testHalationGlowsRedAroundBrightAreasOnly() throws {
    let url = try makePNG("lamp.png", width: 400, height: 300) { x, y in
      (150..<250).contains(x) && (100..<200).contains(y) ? (1, 1, 1) : (0.15, 0.15, 0.15)
    }
    _ = try engine.open(id: "h", url: url)
    let (_, plain) = try render("h")
    let (_, glowing) = try render("h", try state { try $0.set(["HalationAmount": 80, "HalationRadius": 60]) })
    let near = (before: plain.at(140, 150), after: glowing.at(140, 150))
    XCTAssertGreaterThan(near.after.r, near.before.r + 8, "light spreads just outside the bright area")
    XCTAssertGreaterThan(near.after.r - near.after.b, near.before.r - near.before.b + 5, "and it is red")
    XCTAssertEqual(Double(glowing.at(10, 10).r), Double(plain.at(10, 10).r), accuracy: 2, "far away nothing changes")
  }

  func testARadialAdjustmentChangesItsAreaOnly() throws {
    _ = try engine.open(id: "r", url: try makePNG("mid.png", width: 400, height: 300, paint: grey(0.4)))
    let (_, plain) = try render("r")
    let lit = try state {
      try $0.setLocal(
        name: "middle", settings: ["mask": ["area": ["type": "radial", "x": 0.5, "y": 0.5, "width": 0.5, "height": 0.5, "feather": 0.2]], "settings": ["LocalExposure2012": 1]])
    }
    let (_, result) = try render("r", lit)
    XCTAssertGreaterThan(result.at(200, 150).g, plain.at(200, 150).g + 25)
    XCTAssertEqual(Double(result.at(10, 10).g), Double(plain.at(10, 10).g), accuracy: 1)
    XCTAssertEqual(Double(result.at(390, 290).g), Double(plain.at(390, 290).g), accuracy: 1)
  }

  func testALinearGradientFadesFromItsStartToItsEnd() throws {
    _ = try engine.open(id: "s", url: try makePNG("sky.png", width: 400, height: 300, paint: grey(0.6)))
    let (_, plain) = try render("s")
    let sky = try state { try $0.setLocal(name: "sky", settings: ["mask": ["area": ["type": "linear", "from": [0.5, 0], "to": [0.5, 0.5]]], "settings": ["LocalExposure2012": -1]]) }
    let (_, result) = try render("s", sky)
    XCTAssertLessThan(result.at(200, 2).g, plain.at(200, 2).g - 20, "full strength at the top")
    XCTAssertLessThan(result.at(200, 75).g, plain.at(200, 75).g - 5, "fading")
    XCTAssertEqual(Double(result.at(200, 290).g), Double(plain.at(200, 290).g), accuracy: 1, "nothing past the end")
  }

  func testRangesNarrowAMaskToTonesAndColours() throws {
    let url = try makePNG("halves.png", width: 400, height: 300) { x, y in
      if y < 150 { return x < 200 ? (0.2, 0.2, 0.2) : (0.8, 0.8, 0.8) }
      return x < 200 ? (0.8, 0.15, 0.1) : (0.15, 0.7, 0.2)
    }
    _ = try engine.open(id: "q", url: url)
    let (_, plain) = try render("q")
    let bright = try state { try $0.setLocal(name: "bright", settings: ["mask": ["area": ["type": "frame"], "luminance": ["from": 0.6, "to": 1]], "settings": ["LocalExposure2012": -1]]) }
    let (_, toned) = try render("q", bright)
    XCTAssertLessThan(toned.at(300, 50).g, plain.at(300, 50).g - 20, "bright tones change")
    XCTAssertEqual(Double(toned.at(100, 50).g), Double(plain.at(100, 50).g), accuracy: 2, "dark tones do not")

    let reds = try state { try $0.setLocal(name: "reds", settings: ["mask": ["area": ["type": "frame"], "color": ["hue": 0, "range": 60]], "settings": ["LocalSaturation": -100]]) }
    let (_, muted) = try render("q", reds)
    let red = muted.at(100, 220)
    XCTAssertLessThan(red.r - red.b, (plain.at(100, 220).r - plain.at(100, 220).b) / 3, "red loses its colour")
    XCTAssertEqual(Double(muted.at(300, 220).g), Double(plain.at(300, 220).g), accuracy: 2, "green keeps its own")
  }

  /// A local adjustment's own hue, HSL, grade and curves reach the photo inside its mask only,
  /// through a colour cube in Display P3, red fastest, as the global one.
  func testColourToolsInsideAMaskChangeItsAreaOnly() throws {
    _ = try engine.open(id: "c", url: try makePNG("red.png", width: 400, height: 300) { _, _ in (0.7, 0.2, 0.2) })
    let (_, plain) = try render("c")
    let left: JSONValue = ["area": ["type": "linear", "from": [0.3, 0.5], "to": [0.4, 0.5]]]
    let (_, turned) = try render("c", try state { try $0.setLocal(name: "turn", settings: ["mask": left, "settings": ["LocalHue": 120]]) })
    let inside = turned.at(20, 150)
    XCTAssertGreaterThan(inside.g, inside.r + 40, "red turned 120° is green")
    XCTAssertEqual(Double(turned.at(380, 150).r), Double(plain.at(380, 150).r), accuracy: 1, "outside the mask nothing changes")

    let (_, graded) = try render("c", try state {
      try $0.setLocal(name: "grade", settings: ["mask": left, "settings": ["SaturationAdjustmentRed": -100, "ToneCurvePV2012": [[0, 51], [255, 255]]]])
    })
    let grey = graded.at(20, 150)
    XCTAssertLessThan(abs(grey.r - grey.b), (plain.at(20, 150).r - plain.at(20, 150).b) / 3, "red loses its colour")
    XCTAssertEqual(Double(graded.at(380, 150).g), Double(plain.at(380, 150).g), accuracy: 1)
  }

  func testAMaskPreviewPaintsItsAreaAndSaysHowMuchItCovers() throws {
    _ = try engine.open(id: "m", url: try makePNG("plain.png", width: 400, height: 300, paint: grey(0.5)))
    let ellipse = try Mask.parse("mask", ["area": ["type": "radial", "x": 0.5, "y": 0.5, "width": 0.5, "height": 0.5, "feather": 0]])
    let preview = try engine.maskPreview(id: "m", state: EditingState(), mask: ellipse, options: RenderOptions(maxEdge: 512))
    XCTAssertFalse(preview.jpeg.isEmpty)
    XCTAssertEqual(preview.coverage, Double.pi * 0.25 * 0.25, accuracy: 0.03)

    let nothing = try Mask.parse("mask", ["area": ["type": "frame"], "invert": true])
    XCTAssertEqual(try engine.maskPreview(id: "m", state: EditingState(), mask: nothing, options: RenderOptions(maxEdge: 256)).coverage, 0, accuracy: 0.001)

    // A plain grey has no subject: the mask is empty, not an error.
    let subject = try Mask.parse("mask", ["area": ["type": "subject"]])
    let found = try engine.maskPreview(id: "m", state: EditingState(), mask: subject, options: RenderOptions(maxEdge: 256))
    XCTAssertGreaterThanOrEqual(found.coverage, 0)
    XCTAssertLessThanOrEqual(found.coverage, 1)
  }

  private func coverage(_ id: String, _ mask: JSONValue, state: EditingState = EditingState(), engine: Engine? = nil) throws -> Double {
    let target: Engine = engine ?? self.engine
    return try target.maskPreview(id: id, state: state, mask: try Mask.parse("mask", mask), options: RenderOptions(maxEdge: 400)).coverage
  }

  func testJoinedAreasNeverDoubleAndCanBeCutOutOrIntersected() throws {
    _ = try engine.open(id: "j", url: try makePNG("grey.png", width: 400, height: 300, paint: grey(0.4)))
    let left: JSONValue = ["type": "outline", "points": [[0, 0], [0.6, 0], [0.6, 1], [0, 1]], "feather": 0]
    let right: JSONValue = ["type": "outline", "points": [[0.4, 0], [1, 0], [1, 1], [0.4, 1]], "feather": 0]
    XCTAssertEqual(try coverage("j", ["area": left]), 0.6, accuracy: 0.02)
    XCTAssertEqual(try coverage("j", ["area": [left, right]]), 1, accuracy: 0.02, "joined, the overlap counts once")
    XCTAssertEqual(try coverage("j", ["area": left, "subtract": right]), 0.4, accuracy: 0.02)
    XCTAssertEqual(try coverage("j", ["area": left, "intersect": right]), 0.2, accuracy: 0.02)

    // Where two joined areas overlap, the change is the same as where only one is.
    let joined = try state { try $0.setLocal(name: "both", settings: ["mask": ["area": [left, right]], "settings": ["LocalExposure2012": 1]]) }
    let (_, result) = try render("j", joined)
    XCTAssertEqual(Double(result.at(200, 150).g), Double(result.at(40, 150).g), accuracy: 2)
  }

  func testOutlinesAndBrushStrokesAreDrawnWhereTheySay() throws {
    _ = try engine.open(id: "d", url: try makePNG("grey.png", width: 400, height: 300, paint: grey(0.4)))
    let square: JSONValue = ["type": "outline", "points": [[0.25, 0.25], [0.75, 0.25], [0.75, 0.75], [0.25, 0.75]], "feather": 0]
    XCTAssertEqual(try coverage("d", ["area": square]), 0.25, accuracy: 0.02)
    let lit = try state { try $0.setLocal(name: "square", settings: ["mask": ["area": square], "settings": ["LocalExposure2012": 1]]) }
    let (_, plain) = try render("d")
    let (_, result) = try render("d", lit)
    XCTAssertGreaterThan(result.at(200, 150).g, plain.at(200, 150).g + 25, "inside")
    XCTAssertEqual(Double(result.at(40, 40).g), Double(plain.at(40, 40).g), accuracy: 1, "outside, top left")
    XCTAssertEqual(Double(result.at(200, 30).g), Double(plain.at(200, 30).g), accuracy: 1, "outside, above: measured from the top")

    // A stroke across the middle, a tenth of the long edge thick, and a dot.
    let stroke: JSONValue = ["type": "brush", "strokes": [[[0.1, 0.5], [0.9, 0.5]]], "size": 0.1, "feather": 0]
    let frameArea: Double = 400 * 300
    let band: Double = 320 * 40  // the stroke's straight part
    let caps: Double = Double.pi * 20 * 20  // its two round ends
    XCTAssertEqual(try coverage("d", ["area": stroke]), (band + caps) / frameArea, accuracy: 0.02)
    let dot: JSONValue = ["type": "brush", "strokes": [[[0.5, 0.2]]], "size": 0.1, "feather": 0]
    XCTAssertEqual(try coverage("d", ["area": dot]), caps / frameArea, accuracy: 0.005)
    // A brush cuts what a shape spilled into.
    let crossing: Double = 200 * 40  // where the stroke crosses the square
    XCTAssertEqual(try coverage("d", ["area": square, "subtract": stroke]), 0.25 - crossing / frameArea, accuracy: 0.02)
  }

  func testRangesCanBeMeasuredOnThePhotoBeforeItsStyle() throws {
    let url = try makePNG("leaves.png", width: 400, height: 300) { x, _ in x < 200 ? (0.8, 0.15, 0.1) : (0.15, 0.7, 0.2) }
    _ = try engine.open(id: "o", url: url)
    // A style that turns everything grey: on the photo as it is now, nothing is red any more.
    let grey = try state { try $0.set(["Saturation": -100]) }
    XCTAssertLessThan(try coverage("o", ["area": ["type": "frame"], "color": ["hue": 0, "range": 60]], state: grey), 0.05)
    XCTAssertEqual(try coverage("o", ["area": ["type": "frame"], "color": ["hue": 0, "range": 60], "measure": "original"], state: grey), 0.5, accuracy: 0.05)
  }

  func testMasksGrowShrinkAndSnapToEdges() throws {
    _ = try engine.open(id: "e", url: try makePNG("grey.png", width: 400, height: 300, paint: grey(0.4)))
    let square: JSONValue = ["type": "outline", "points": [[0.25, 0.25], [0.75, 0.25], [0.75, 0.75], [0.25, 0.75]], "feather": 0]
    let base = try coverage("e", ["area": square])
    XCTAssertGreaterThan(try coverage("e", ["area": square, "grow": 0.02]), base + 0.02)
    XCTAssertLessThan(try coverage("e", ["area": square, "grow": -0.02]), base - 0.02)

    // A soft gradient across a hard edge in the photo steps at that edge once refined. The mask's
    // weight is read from the stops a local exposure of one stop lifts each place by.
    let edge = try makePNG("edge.png", width: 400, height: 300) { x, _ in x < 210 ? (0.35, 0.35, 0.35) : (0.65, 0.65, 0.65) }
    _ = try engine.open(id: "edge", url: edge)
    let plain = try render("edge").1
    func weights(_ mask: JSONValue) throws -> (Int) -> Double {
      let lifted = try render("edge", try state { try $0.setLocal(name: "lift", settings: ["mask": mask, "settings": ["LocalExposure2012": 1]]) }).1
      func linear(_ value: Int) -> Double {
        let encoded = Double(value) / 255
        return encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
      }
      return { x in log2(linear(lifted.at(x, 150).g) / linear(plain.at(x, 150).g)) }
    }
    let gradient = try weights(["area": ["type": "linear", "from": [0.55, 0.5], "to": [0.45, 0.5]]])
    let refined = try weights(["area": ["type": "linear", "from": [0.55, 0.5], "to": [0.45, 0.5]], "refine": 0.6])
    // Unrefined, it rises there only as Camera Raw's gradient does (FittedModel.linearMask) between
    // those pixels' middles: 1 at `from` (x 220), 0 at `to` (x 180).
    let along = { (x: Double) in FittedModel.linearMask(1 - (220 - (x + 0.5)) / 40) }
    XCTAssertEqual(gradient(212) - gradient(207), along(212) - along(207), accuracy: 0.04)
    XCTAssertGreaterThan(refined(212) - refined(207), 0.25, "the step moves onto the photo's edge")
    XCTAssertEqual(refined(20), 0, accuracy: 0.05)
    XCTAssertEqual(refined(380), 1, accuracy: 0.05)
  }

  /// The folder holding the model `name`, when it has been fetched (scripts/fetch-models.sh).
  private func models(with name: String) -> URL? {
    let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    for folder in ["Models", "ModelSources"] {
      let url = ios.appendingPathComponent(folder)
      if FileManager.default.fileExists(atPath: url.appendingPathComponent("\(name).mlmodelc").path)
        || FileManager.default.fileExists(atPath: url.appendingPathComponent("\(name).mlpackage").path)
      {
        return url
      }
    }
    return nil
  }

  func testDepthRangesKeepWhatIsFarAndShowTheirScale() throws {
    guard let models = models(with: DepthEstimator.name) else { throw XCTSkip("the depth model has not been fetched (scripts/fetch-models.sh)") }
    let measuring = Engine(models: models)
    // Checkered ground receding to a horizon two fifths of the way down, sky above.
    let horizon: Double = 0.4 * 384
    let url = try makePNG("ground.png", width: 512, height: 384) { x, y in
      let row = Double(y)
      if row < horizon {
        let t: Double = row / horizon
        return (0.55 + 0.35 * t, 0.7 + 0.25 * t, 0.95)
      }
      let distance: Double = 40 / (row - horizon + 0.5)
      let across: Double = (Double(x) - 256) * distance / 60
      let check = (Int(across.rounded(.down)) + Int((distance * 4).rounded(.down))) % 2
      return check == 0 ? (0.2, 0.55, 0.2) : (0.85, 0.85, 0.7)
    }
    _ = try measuring.open(id: "d", url: url)

    // The far part: the sky and the ground near the horizon, not the ground at your feet.
    let far: JSONValue = ["area": ["type": "frame"], "depth": ["from": 0.6, "to": 1]]
    let share = try coverage("d", far, engine: measuring)
    XCTAssertGreaterThan(share, 0.45)
    XCTAssertLessThan(share, 0.8)
    let lit = try state { try $0.setLocal(name: "far", settings: ["mask": far, "settings": ["LocalExposure2012": 1]]) }
    let plain = try measuring.bitmap(id: "d", state: EditingState(), options: RenderOptions(maxEdge: 512), longEdge: 512)
    let result = try measuring.bitmap(id: "d", state: lit, options: RenderOptions(maxEdge: 512), longEdge: 512)
    let before = Pixels(data: plain.pixels, width: plain.width, height: plain.height)
    let after = Pixels(data: result.pixels, width: result.width, height: result.height)
    XCTAssertGreaterThan(after.at(256, 20).r, before.at(256, 20).r + 15, "the sky brightens")
    XCTAssertEqual(Double(after.at(256, 370).g), Double(before.at(256, 370).g), accuracy: 3, "the near ground does not")

    // Shown as greys: black nearest, white farthest, the right way up.
    let shown = try measuring.bitmap(id: "d", state: EditingState(), options: RenderOptions(maxEdge: 256, depth: true), longEdge: 256)
    let greys = Pixels(data: shown.pixels, width: shown.width, height: shown.height)
    XCTAssertGreaterThan(greys.at(128, 10).g, 220, "the sky is far")
    XCTAssertLessThan(greys.at(128, 185).g, 90, "the ground at the bottom is near")
  }

  func testTappingAnObjectSelectsItAndNothingElse() async throws {
    // Vision fetches its model the first time; a Mac that cannot have it skips.
    guard await ObjectSelection.prepare() else { throw XCTSkip("Vision's segmentation model is not on this Mac") }
    let tapping = Engine()
    // A dark blue disc on the left and a red square on the right, on light grey.
    let url = try makePNG("things.png", width: 512, height: 384) { x, y in
      let dx = Double(x - 154)
      let dy = Double(y - 192)
      if dx * dx + dy * dy < 60 * 60 { return (0.1, 0.15, 0.45) }
      if (330..<430).contains(x), (142..<242).contains(y) { return (0.8, 0.12, 0.1) }
      return (0.85, 0.85, 0.82)
    }
    _ = try tapping.open(id: "t", url: url)
    let disc = try coverage("t", ["area": ["type": "object", "points": [[0.3, 0.5]]]], engine: tapping)
    let picture: Double = 512 * 384
    let discArea: Double = Double.pi * 60 * 60
    XCTAssertEqual(disc, discArea / picture, accuracy: 0.025, "about the disc")
    let square = try coverage("t", ["area": ["type": "object", "points": [[0.74, 0.5]]]], engine: tapping)
    let squareArea: Double = 100 * 100
    XCTAssertEqual(square, squareArea / picture, accuracy: 0.025, "about the square")

    // Through a local adjustment: the disc changes, the square and the background do not.
    let lit = try state { try $0.setLocal(name: "disc", settings: ["mask": ["area": ["type": "object", "points": [[0.3, 0.5]]]], "settings": ["LocalExposure2012": 1]]) }
    let plain = try tapping.bitmap(id: "t", state: EditingState(), options: RenderOptions(maxEdge: 512), longEdge: 512)
    let result = try tapping.bitmap(id: "t", state: lit, options: RenderOptions(maxEdge: 512), longEdge: 512)
    let before = Pixels(data: plain.pixels, width: plain.width, height: plain.height)
    let after = Pixels(data: result.pixels, width: result.width, height: result.height)
    XCTAssertGreaterThan(after.at(154, 192).b, before.at(154, 192).b + 20, "the disc brightens")
    XCTAssertEqual(Double(after.at(380, 192).r), Double(before.at(380, 192).r), accuracy: 2, "the square does not")
    XCTAssertEqual(Double(after.at(20, 20).g), Double(before.at(20, 20).g), accuracy: 2, "nor the background")
  }

  func testBayerRAWGoesThroughTheRAWDecoder() throws {
    try checkRAW(try makeDNG("bayer.dng", linear: false))
  }

  func testLinearRAWLikeProRAWGoesThroughTheRAWDecoder() throws {
    try checkRAW(try makeDNG("linear.dng", linear: true, extended: true))
  }

  func testScreenAndExportUseTheFilesToneCurveAndEditableDetail() throws {
    let url = try makeDNG("curve.dng", linear: true, toneCurve: [0, 0, 0.25, 0.5, 1, 1])
    let session = try PhotoSession(url: url)
    XCTAssertTrue(session.ownRawDeveloper)
    let defaults = session.info.defaults
    let state = EditingState(defaults: defaults)
    for space in [RenderPlan.Output.Space.displayP3, .sRGB] {
      let plan = session.plan(state, defaults: defaults, space: space)
      XCTAssertEqual(plan.raw.colorNoiseReduction, 25)
      guard plan.stages.count == 3, case .profile(let base) = plan.stages[0],
        case .toneCurve(let tone) = plan.stages[1], case .detail(let detail) = plan.stages[2]
      else {
        return XCTFail("Expected the embedded black floor, one file tone curve and editable detail")
      }
      XCTAssertTrue(base.maps.isEmpty, "A camera look would apply a second colour treatment")
      XCTAssertEqual(base.blackFloorWeight, 1)
      XCTAssertEqual(base.shadowTint, 0)
      XCTAssertEqual(tone.curve.evaluate(0.125), 0.25, accuracy: 0.0001)
      XCTAssertEqual(detail.sharpen, 40.0 / 150)
    }
  }

  /// The camera's frames end in a DNG written back with another raw picture in it
  /// (`DNG.replacingFrame`). Oscuru's RAW developer must open that file, and develop it as the
  /// samples and the levels in it say.
  func testARawPictureWrittenBackGoesThroughTheRAWDecoder() throws {
    let original = try makeDNG("frame.dng", extended: true)
    let file = try Data(contentsOf: original)
    let frame = try DNG.frame(of: file)
    XCTAssertEqual(frame.samples.count, 320 * 240)
    XCTAssertEqual(frame.whiteLevel, 65535)
    let opened = EditingState(defaults: try engine.open(id: "before", url: original).defaults)
    let before = try render("before", opened).1.mean

    // The same picture at half the numbers, with half the white level, is the same picture.
    let halved = frame.samples.map { $0 / 2 }
    let same = directory.appendingPathComponent("frame-same.dng")
    try DNG.replacingFrame(
      of: file, with: RawFrame(width: frame.width, height: frame.height, samples: halved, blackLevels: frame.blackLevels, whiteLevel: 32767, noiseProfile: frame.noiseProfile)
    ).write(to: same)
    XCTAssertTrue(try PhotoSession(url: same).ownRawDeveloper)
    let info = try engine.open(id: "same", url: same)
    XCTAssertTrue(info.isRaw)
    XCTAssertEqual(info.width, 320)
    XCTAssertEqual(info.model, "Test Camera", "the rest of the file is still there")
    let after = try render("same", opened).1.mean
    XCTAssertEqual(after.g, before.g, accuracy: 4, "levels scaled with the samples develop the same")
    XCTAssertEqual(after.r, after.g, accuracy: 12)

    // Half the numbers at the old white level is a stop darker.
    let darker = directory.appendingPathComponent("frame-darker.dng")
    try DNG.replacingFrame(
      of: file, with: RawFrame(width: frame.width, height: frame.height, samples: halved, blackLevels: frame.blackLevels, whiteLevel: frame.whiteLevel, noiseProfile: frame.noiseProfile)
    ).write(to: darker)
    _ = try engine.open(id: "darker", url: darker)
    XCTAssertLessThan(try render("darker", opened).1.mean.g, before.g - 15)
  }

  func testAShotsFramesAreMergedTheWayItsSettingsSay() throws {
    // A photo's folder as the camera leaves it: its file, and the frames it was merged from.
    let folder = directory.appendingPathComponent("shot", isDirectory: true)
    let kept = folder.appendingPathComponent(FrameSet.folder, isDirectory: true)
    try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
    let template = try Data(contentsOf: makeDNG("template.dng", extended: true))
    let wall = try DNG.frame(of: template)
    // Three frames of a grey wall, with a lamp further along it in each.
    func place(_ frame: Int) -> (x: Int, y: Int) { (50 + 100 * (frame - 1), 120) }
    let frames: [RawFrame] = (1...3).map { number in
      var frame = wall
      for y in 100..<140 {
        for x in (place(number).x - 20)..<(place(number).x + 20) { frame.samples[y * frame.width + x] = 40000 }
      }
      return frame
    }
    let made = try FrameSet.make(frames: frames, shots: (0..<3).map { FrameSet.Shot(time: 1.0 / 30, iso: 100, after: Double($0)) })
    let original = folder.appendingPathComponent("original.dng")
    try DNG.replacingFrame(of: template, with: made.merged.frame).write(to: original)
    for (index, frame) in frames.enumerated() {
      try DNG.replacingFrame(of: template, with: frame).write(to: kept.appendingPathComponent(FrameSet.fileName(of: index + 1)))
    }
    try JSONEncoder().encode(made.set).write(to: kept.appendingPathComponent(FrameSet.manifest))

    let info = try engine.open(id: "shot", url: original)
    XCTAssertEqual(info.frameSet, made.set)
    XCTAssertEqual(info.defaults.frames, FrameMerge(way: made.set.merge), "its settings start with the camera's own merge")
    XCTAssertEqual(info.json["frames"], 3)
    XCTAssertEqual(info.json["framesKept"], true)

    /// The photo merged as `frames` say.
    func merged(_ frames: FrameMerge?) -> EditingState {
      var state = EditingState(defaults: info.defaults)
      state.frames = frames
      return state
    }
    /// Where the picture has a lamp, of the three places: brighter than the wall below them.
    func lamps(_ id: String, _ frames: FrameMerge?) throws -> [Bool] {
      let pixels = try render(id, merged(frames)).1
      let wall = pixels.at(160, 200).g
      return (1...3).map { pixels.at(place($0).x, place($0).y).g > wall + 30 }
    }
    let base = made.set.merge.base
    let camera = (1...3).map { $0 == base }
    XCTAssertEqual(try lamps("shot", nil), camera, "the file is the camera's merge: the lamp where its base frame has it")
    XCTAssertEqual(try lamps("shot", FrameMerge(way: made.set.merge)), camera)
    XCTAssertEqual(try lamps("shot", FrameMerge(way: .single(2))), [false, true, false], "one frame alone is that frame")
    let drawn = FrameMerge(way: FrameMerge.Way(base: 1, use: [1, 2, 3], align: .camera, combine: .brightest))
    let removed = FrameMerge(way: FrameMerge.Way(base: 1, use: [1, 2, 3], align: .camera, combine: .median))
    XCTAssertEqual(try lamps("shot", drawn), [true, true, true])
    XCTAssertEqual(try lamps("shot", removed), [false, false, false])
    XCTAssertEqual(try lamps("shot", FrameMerge(way: FrameMerge.Way(base: 3, use: [1, 3]))), [false, false, true], "built on another frame, the moment is that frame's")
    let merges = folder.appendingPathComponent(FrameSet.mergesFolder)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: merges.path).filter { $0.hasSuffix(".dng") }.count, 3, "each merge is kept as a file")

    // A part of the picture merged another way: the lamps drawn on the right, removed on the left.
    let right = try Mask.parse("mask", ["area": ["type": "linear", "from": [0.4, 0.5], "to": [0.3, 0.5]]])
    let mixed = FrameMerge(way: removed.way, areas: [FrameMerge.Area(mask: right, way: drawn.way)])
    XCTAssertEqual(try lamps("shot", mixed), [false, true, true])

    // Onto a finer grid (off in the app for now): drawn at scale 1, the photo keeps its size.
    let finer = FrameMerge(way: FrameMerge.Way(base: 1, use: [1, 2, 3], align: .camera, combine: .median, scale: 2))
    let atScaleOne = try render("shot", merged(finer), maxEdge: 0).0
    XCTAssertEqual(atScaleOne.width, wall.width)
    XCTAssertEqual(atScaleOne.height, wall.height)
    engine.finerGrid = true
    engine.close(id: "shot")
    _ = try engine.open(id: "shot", url: original)

    // Drawn as such: the photo is twice as wide and high, with all three colours at every
    // pixel; another way laid in through a mask is developed to that size.
    func fineLamps(_ frames: FrameMerge) throws -> [Bool] {
      let (size, pixels) = try render("shot", merged(frames), maxEdge: 0)
      XCTAssertEqual(size.width, 2 * wall.width)
      XCTAssertEqual(size.height, 2 * wall.height)
      let factor = Double(pixels.width) / Double(wall.width)
      let ground = pixels.at(Int(160 * factor), Int(200 * factor)).g
      return (1...3).map { pixels.at(Int(Double(place($0).x) * factor), Int(Double(place($0).y) * factor)).g > ground + 30 }
    }
    XCTAssertEqual(try fineLamps(finer), [false, false, false])
    XCTAssertEqual(try render("shot", merged(finer)).1.mean.g, try render("shot", merged(removed)).1.mean.g, accuracy: 10, "it develops as the mosaic does")
    XCTAssertEqual(try fineLamps(FrameMerge(way: finer.way, areas: [FrameMerge.Area(mask: right, way: drawn.way)])), [false, true, true])

    // What merging found of each frame: the other two differ from the base where their lamps are.
    let reports = try XCTUnwrap(try engine.frameReports(id: "shot", state: merged(drawn)))
    XCTAssertEqual(reports.keys.sorted(), [2, 3])
    XCTAssertGreaterThan(reports[2]?.differs ?? 0, 0.005)
    XCTAssertNil(try engine.frameReports(id: "shot", state: merged(nil)))

    // With the frames gone, a merge already made is still the picture; one that was never made
    // leaves the photo as its file has it.
    engine.close(id: "shot")
    for frame in 1...3 { try FileManager.default.removeItem(at: kept.appendingPathComponent(FrameSet.fileName(of: frame))) }
    var gone = made.set
    gone.kept = false
    try JSONEncoder().encode(gone).write(to: kept.appendingPathComponent(FrameSet.manifest))
    XCTAssertEqual(try engine.open(id: "later", url: original).json["framesKept"], false)
    XCTAssertEqual(try lamps("later", drawn), [true, true, true])
    XCTAssertEqual(try lamps("later", FrameMerge(way: .single(2))), camera)
    XCTAssertEqual(try lamps("later", FrameMerge(way: FrameMerge.Way(base: 2, use: [1, 2, 3], align: .camera, combine: .mean))), camera)
    XCTAssertNil(try engine.frameReports(id: "later", state: merged(FrameMerge(way: .single(2)))))
  }

  private func checkRAW(_ url: URL) throws {
    XCTAssertTrue(try PhotoSession(url: url).ownRawDeveloper, "Oscuru's own RAW developer reads it")
    let info = try engine.open(id: "raw", url: url)
    XCTAssertTrue(info.isRaw)
    XCTAssertEqual(info.model, "Test Camera")
    XCTAssertGreaterThan(info.defaults.temperature, 2000)

    let opened = EditingState(defaults: info.defaults)
    let (result, neutral) = try render("raw", opened)
    XCTAssertGreaterThan(result.width, 40)
    let base = neutral.mean
    XCTAssertEqual(base.r, base.g, accuracy: 12, "a grey scene with a neutral white balance should stay grey")
    XCTAssertEqual(base.b, base.g, accuracy: 12)

    var brighter = opened
    try brighter.set(["Exposure2012": 1])
    XCTAssertGreaterThan(try render("raw", brighter).1.mean.g, base.g + 15)

    var warmer = opened
    try warmer.set(["Temperature": .number(opened.value("Temperature") + 3000)])
    let warm = try render("raw", warmer).1.mean
    XCTAssertGreaterThan(warm.r - warm.b, base.r - base.b + 5, "a higher temperature should warm a RAW too")

    // Full-resolution export keeps the RAW's size.
    let (full, _) = try render("raw", opened, maxEdge: 0)
    XCTAssertEqual(full.width, info.width)

    // The kept development serves renders of other sizes and other settings after it.
    var toned = brighter
    try toned.set(["Contrast2012": 40])
    let (small, _) = try render("raw", toned, maxEdge: 100)
    XCTAssertEqual(max(small.width, small.height), 100)
  }
}

import CoreImage
import ImageIO
import Foundation
import XCTest

import OscuruCore
import OscuruGPU

@testable import OscuruEngine

/// The speed test as the app and the CI Macs run it: Oscuru's renderer and Core Image doing the
/// same work, case by case. Small pictures here; OSCURU_BENCHMARK=1 times the real sizes (the CI
/// Macs' speed job, whose table goes into the run's summary).
final class SpeedTests: XCTestCase {
  func testBothSidesDrawEveryScene() throws {
    let benchmark = try SpeedTest.benchmark(
      scenes: Benchmark.scenes(sensor: (480, 360), large: (720, 540)), raws: RawSpeed.files(sensor: (480, 360), large: (720, 540)))
    benchmark.runs = 1
    benchmark.minimumRuns = 1
    benchmark.warmUps = 0
    let results = benchmark.run()
    // Two round trips, five developments of each raw file, the scenes, and making the plan.
    XCTAssertEqual(results.count, 2 + 5 * RawSpeed.files().count + Benchmark.scenes().count + 1)
    for result in results {
      XCTAssertNil(result.failure, "\(result.name): \(result.failure ?? "")")
      XCTAssertEqual(result.seconds.count, 1, result.name)
    }
    for result in results.dropLast() {
      XCTAssertEqual(result.apple?.count, 1, "\(result.name): Core Image drew it too")
      XCTAssertNotNil(result.ratio, result.name)
    }
    let report = Benchmark.report(results, title: SpeedTest.title(gpu: try GPU.shared()))
    XCTAssertTrue(report.contains("Core Image"), report)
    let annotated = results.filter { $0.appleNote != nil }
    XCTAssertEqual(annotated.count, 4)
    XCTAssertTrue(annotated.allSatisfy { $0.name.contains("noise reduction 25") })
    XCTAssertTrue(report.contains("noise reduction support, luminance"), report)
  }

  /// The app's way in: the engine runs it as full-size work, says how far it is, and keeps it in
  /// its activity.
  func testTheEngineRunsItAndSaysSo() throws {
    let engine = Engine()
    var steps: [Int] = []
    let scene = Benchmark.Scene(name: "a small card", width: 480, height: 360, edited: true, maxEdge: 200)
    let report = try engine.speedTest(scenes: [scene], raws: []) { step, count, _ in
      steps.append(step)
      XCTAssertEqual(count, 4, "two round trips, the scene and making its plan")
    }
    XCTAssertEqual(steps, [1, 2, 3, 4])
    XCTAssertTrue(report.contains("a small card") && report.contains("Core Image"), report)
    let activity = try XCTUnwrap(engine.recentActivity.first)
    XCTAssertEqual(activity.what, "speed test")
    XCTAssertTrue(activity.large)
    XCTAssertFalse(activity.failed)
  }

  func testLeavingTheScreenInterruptsTheRunningSpeedTest() throws {
    let engine = Engine()
    var started: [Int] = []
    XCTAssertThrowsError(try engine.speedTest(scenes: [], raws: []) { step, _, _ in
      started.append(step)
      engine.isInBackground = true
    }) { error in
      XCTAssertTrue(String(describing: error).contains("left the screen"))
    }
    XCTAssertEqual(started, [1])
    XCTAssertTrue(engine.activity.isEmpty)
    XCTAssertEqual(engine.recentActivity.first?.failed, true)
    engine.isInBackground = false
    XCTAssertNoThrow(try engine.speedTest(scenes: [], raws: []))
  }

  /// Same colours and orientation as the original bitmap comparison, including the last
  /// short band and a crop whose rows don't start at the origin.
  func testBitmapTaskReadsTheRightRowsAndFinishesBeforeDelivery() throws {
    let apple = try CoreImageScenes(gpu: try GPU.shared())
    let width = 53, height = 17
    let bounds = CGRect(x: 7, y: 9, width: width, height: height)
    let blue = CIImage(color: CIColor(red: 0, green: 0, blue: 1)).cropped(to: bounds)
    let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 7, y: 18, width: 35, height: 8))
    let image = red.composited(over: blue)
    let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
    var reference = Data(count: width * height * 4)
    try reference.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
      try apple.context.draw(image, into: try XCTUnwrap(bytes.baseAddress), rowBytes: width * 4, bounds: bounds, format: .RGBA8, colorSpace: p3)
    }
    XCTAssertGreaterThan(reference[0], reference[2])
    XCTAssertLessThan(reference[reference.count - 4], reference[reference.count - 2])
    for rows in [height, 5, 1] {
      let actual = try apple.bitmap(image, bounds: bounds, rows: rows)
      XCTAssertEqual(actual.count, reference.count)
      let worst = zip(actual, reference).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
      XCTAssertLessThanOrEqual(worst, 1, "rows per band: \(rows)")
    }
    XCTAssertThrowsError(try apple.bitmap(image, bounds: bounds, rows: 0))
  }

  /// Core Image's side draws the frame Oscuru's draws: the same size, the photo the same way up.
  func testCoreImageDrawsTheSameFrame() throws {
    let scene = Benchmark.Scene(name: "card", width: 600, height: 400, edited: true, maxEdge: 300)
    let plan = Benchmark.plan(try Benchmark.edit(), width: scene.width, height: scene.height)
    let size = plan.renderSize(sourceWidth: scene.width, sourceHeight: scene.height, maxEdge: scene.maxEdge)
    let coreImage = try CoreImageScenes(gpu: try GPU.shared())
    // Drawn into memory the test can read.
    var drawn: (width: Int, height: Int, pixels: Data)?
    coreImage.deliver = { drawn = ($0, $1, $2) }
    try coreImage.ready(scene, plan)()
    let picture = try XCTUnwrap(drawn)
    XCTAssertEqual(picture.width, size.width)
    XCTAssertEqual(picture.height, size.height)
    let ours = try Renderer(gpu: try GPU.shared()).picture(
      plan, source: PatternSource(width: scene.width, height: scene.height), maxEdge: scene.maxEdge,
      mattes: PhotoMattes(found: { _ in PatternSource.subject(width: 300, height: 200) }))
    XCTAssertEqual(ours.width, size.width)
    // The sky is above the ground in both, and neither is black or white.
    func mean(_ pixels: Data, rows: Range<Int>) -> Double {
      var sum = 0.0
      for y in rows {
        for x in 0..<size.width { sum += Double(pixels[(y * size.width + x) * 4 + 1]) }
      }
      return sum / Double(rows.count * size.width)
    }
    let top = 0..<(size.height / 5)
    let bottom = (size.height * 4 / 5)..<size.height
    XCTAssertGreaterThan(mean(picture.pixels, rows: top), mean(picture.pixels, rows: bottom), "Core Image's sky is above its ground")
    XCTAssertGreaterThan(mean(ours.pixels, rows: top), mean(ours.pixels, rows: bottom), "Oscuru's sky is above its ground")
    for pixels in [picture.pixels, ours.pixels] {
      XCTAssertEqual(mean(pixels, rows: 0..<size.height), 128, accuracy: 100)
    }
  }

  /// Apple's decoder develops the made-up raw files the speed test times (a mosaic and a linear
  /// picture), opened as the speed test opens them, at their size. When it can't, what Image I/O
  /// makes of the file says why. (Core Image made an empty picture of a 320 × 240 mosaic, its
  /// tiles 48 × 64 or 40 × 60 with the last column of them partly outside, so the mosaic here is
  /// larger and its tiles fit it exactly.)
  func testAppleDevelopsTheMadeUpRawFiles() throws {
    let apple = try CoreImageRaw()
    let made = RawSpeed.MadeFiles()
    for file in RawSpeed.files(sensor: (1024, 768), large: (480, 360)) {
      let url = try made.url(file)
      let texture = try apple.texture(width: 160, height: 120)
      do {
        let filter = try apple.filter(url)
        let extent = filter.outputImage?.extent ?? .null
        XCTAssertEqual(extent.width, CGFloat(file.width), accuracy: 8, "\(file.name): Apple's development is the file's size (\(extent))")
        XCTAssertEqual(extent.height, CGFloat(file.height), accuracy: 8, "\(file.name): Apple's development is the file's size (\(extent))")
        try apple.render(
          filter, scale: 0.5, settings: RenderPlan.RawDevelopment(whiteBalance: .temperature(kelvin: 5000, tint: 0)), region: PixelRect(x: 0, y: 0, width: 160, height: 120),
          into: texture)
        // Whether Core Image reduces these files' noise at all, for reading the speed test's noise
        // reduction cases: what its strongest setting changes.
        func developed(_ amount: Float) -> [Float] {
          filter.scaleFactor = 1
          if filter.isLuminanceNoiseReductionSupported { filter.luminanceNoiseReductionAmount = amount }
          if filter.isColorNoiseReductionSupported { filter.colorNoiseReductionAmount = amount }
          guard let image = filter.outputImage?.atOrigin() else { return [] }
          var out = [Float](repeating: 0, count: file.width * file.height * 4)
          apple.context.render(
            image, toBitmap: &out, rowBytes: file.width * 16, bounds: CGRect(x: 0, y: 0, width: file.width, height: file.height), format: .RGBAf,
            colorSpace: nil)
          return out
        }
        let plain = developed(0), reduced = developed(1)
        let change = zip(plain, reduced).reduce(0.0) { $0 + Double(abs($1.0 - $1.1)) } / Double(max(plain.count, 1))
        print(
          "\(file.name): Core Image's noise reduction (luminance \(filter.isLuminanceNoiseReductionSupported ? "supported" : "not supported"), colour \(filter.isColorNoiseReductionSupported ? "supported" : "not supported")) at its strongest changes a sample by \(change) on average"
        )
      } catch {
        var seen = "nothing"
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
          seen = "type \(CGImageSourceGetType(source) as String? ?? "none"), \(CGImageSourceGetCount(source)) images, status \(CGImageSourceGetStatus(source).rawValue), \(properties)"
        }
        XCTFail("\(file.name): \(error). Image I/O sees \(seen)")
      }
    }
  }

  func testSpeedAtRealSizes() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["OSCURU_BENCHMARK"] == "1", "timed only when asked (OSCURU_BENCHMARK=1)")
    let gpu = try GPU.shared()
    let benchmark = try SpeedTest.benchmark()
    let results = benchmark.run { index, name in print("[\(index + 1)/\(benchmark.cases.count)] \(name)") }
    let title = SpeedTest.title(gpu: gpu)
    print(Benchmark.report(results, title: title))
    if let summary = ProcessInfo.processInfo.environment["GITHUB_STEP_SUMMARY"], let file = FileHandle(forWritingAtPath: summary) {
      file.seekToEndOfFile()
      file.write(Data((Benchmark.markdown(results, title: title) + "\n").utf8))
      try file.close()
    }
    for result in results { XCTAssertNil(result.failure, "\(result.name): \(result.failure ?? "")") }
  }
}

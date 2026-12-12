import CoreImage
import Foundation
import Metal
import OscuruCore
import OscuruGPU
import OscuruRaw

/// Stage 1 in the speed test: a raw file developed by Oscuru's RAW developer (`RawSource`) and by
/// Apple's (`CIRAWFilter`, its looks off as the app had it), each into a half-float picture on the
/// graphics processor, nothing read back. The files are made up, as the phone's are in size, kind
/// and storage: its Bayer RAW and ProRAW (a linear picture at the sensor's full size), in lossless
/// JPEG tiles. Each side opens the file from disk as the app does (`PhotoSession`): Apple's decoder
/// by its name, which is how it knows the file for a DNG.
public enum RawSpeed {
  /// A made-up raw file to time.
  public struct File: Sendable {
    public var name: String
    public var width: Int
    public var height: Int
    /// A linear picture (demosaiced, three planes), as ProRAW is; else a Bayer mosaic.
    public var linear: Bool

    public init(name: String, width: Int, height: Int, linear: Bool) {
      self.name = name
      self.width = width
      self.height = height
      self.linear = linear
    }
  }

  /// The phone's: its Bayer RAW (`sensor`) and ProRAW at the sensor's full size (`large`).
  public static func files(sensor: (width: Int, height: Int) = (4224, 3024), large: (width: Int, height: Int)? = (8064, 6048)) -> [File] {
    func megapixels(_ width: Int, _ height: Int) -> Int { Int((Double(width * height) / 1e6).rounded()) }
    var files = [File(name: "Bayer RAW, \(megapixels(sensor.width, sensor.height)) MP", width: sensor.width, height: sensor.height, linear: false)]
    if let large {
      files.append(File(name: "ProRAW, \(megapixels(large.width, large.height)) MP", width: large.width, height: large.height, linear: true))
    }
    return files
  }

  /// The pictures developed: the full screen's (as the renderer develops the file for a picture
  /// 2048 pixels on its long edge: at 1/k, k its block size), and an export's tiles.
  static let screen = 2048
  static let tile = 2048

  /// The scale the renderer develops `file` at for the full screen (ReferenceRenderer.blockSize).
  static func screenScale(_ file: File) -> Int {
    let long = max(file.width, file.height)
    let width = file.width * screen / long, height = file.height * screen / long
    let geometry = RenderPlan.Geometry(outputAspect: Double(width) / Double(height), homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])
    return ReferenceRenderer.blockSize(geometry, sourceWidth: file.width, sourceHeight: file.height, width: width, height: height)
  }

  /// Adds the cases for `files` to `benchmark`: each file opened and developed for the full
  /// screen; developed again for it after a white balance change (as dragging it does), without
  /// and with noise reduction; and developed at full size in tiles, as an export is, without and
  /// with noise reduction.
  static func add(to benchmark: Benchmark, files: [File], apple: CoreImageRaw) {
    let gpu = benchmark.gpu
    let made = MadeFiles()
    let group = "Developing a RAW file"
    for file in files {
      // Allow for the unpacked sensor and the copy on the GPU before making either.
      let bytes = file.width * file.height * (file.linear ? 6 + 8 : 2 + 2)
      let k = screenScale(file)
      let size = (width: (file.width + k - 1) / k, height: (file.height + k - 1) / k)
      let whole = PixelRect(x: 0, y: 0, width: size.width, height: size.height)
      var reduced = RenderPlan.RawDevelopment(whiteBalance: .asShot)
      reduced.luminanceSmoothing = 25
      reduced.colorNoiseReduction = 25

      benchmark.add(
        Benchmark.Case(
          group: group, name: "\(file.name): opened, for the full screen", preparationBytes: bytes,
          ours: {
            let url = try made.url(file)
            let texture = try gpu.texture(width: size.width, height: size.height, format: .rgba16Float, label: "speed test development")
            return {
              let source = try RawSource(data: try Data(contentsOf: url, options: .mappedIfSafe))
              try source.prepare(gpu: gpu)
              try gpu.run("speed test development") { commands in
                try source.develop(whole, scale: 1 / Double(k), settings: RenderPlan.RawDevelopment(whiteBalance: .asShot), gpu: gpu, into: texture, at: (0, 0), commands: &commands)
              }
            }
          },
          apple: {
            let url = try made.url(file)
            let texture = try apple.texture(width: size.width, height: size.height)
            return {
              let filter = try apple.filter(url)
              try apple.render(filter, scale: 1 / Double(k), settings: RenderPlan.RawDevelopment(whiteBalance: .asShot), region: whole, into: texture)
            }
          }))

      for (label, base) in [("white balance changed", RenderPlan.RawDevelopment(whiteBalance: .asShot)), ("white balance changed, noise reduction 25", reduced)] {
        var support: String?
        benchmark.add(
          Benchmark.Case(
            group: group, name: "\(file.name): \(label), for the full screen", preparationBytes: bytes,
            appleNote: { support },
            ours: {
              let source = try RawSource(data: Data(contentsOf: made.url(file), options: .mappedIfSafe))
              try source.prepare(gpu: gpu)
              let texture = try gpu.texture(width: size.width, height: size.height, format: .rgba16Float, label: "speed test development")
              var run = 0
              return {
                run += 1
                try gpu.run("speed test development") { commands in
                  try source.develop(whole, scale: 1 / Double(k), settings: RawSpeed.balanced(base, run), gpu: gpu, into: texture, at: (0, 0), commands: &commands)
                }
              }
            },
            apple: {
              let filter = try apple.filter(made.url(file))
              support = base.luminanceSmoothing > 0 ? apple.noiseSupport(filter) : nil
              let texture = try apple.texture(width: size.width, height: size.height)
              var run = 0
              return {
                run += 1
                try apple.render(filter, scale: 1 / Double(k), settings: RawSpeed.balanced(base, run), region: whole, into: texture)
              }
            }))
      }

      let tiles = stride(from: 0, to: file.height, by: tile).flatMap { y in
        stride(from: 0, to: file.width, by: tile).map { x in PixelRect(x: x, y: y, width: min(tile, file.width - x), height: min(tile, file.height - y)) }
      }
      // An export as it is, and with noise reduction (a white balance of its own each run, so that
      // nothing either side keeps from the last run's reduction serves).
      for (label, settings) in [("", nil), (", noise reduction 25", reduced)] as [(String, RenderPlan.RawDevelopment?)] {
        var support: String?
        func development(_ run: Int) -> RenderPlan.RawDevelopment { settings.map { RawSpeed.balanced($0, run) } ?? RenderPlan.RawDevelopment(whiteBalance: .asShot) }
        benchmark.add(
          Benchmark.Case(
            group: group, name: "\(file.name): at full size, in \(tile)-pixel tiles\(label) (an export)", preparationBytes: bytes,
            appleNote: { support },
            ours: {
              let source = try RawSource(data: Data(contentsOf: made.url(file), options: .mappedIfSafe))
              try source.prepare(gpu: gpu)
              let texture = try gpu.texture(width: tile, height: tile, format: .rgba16Float, label: "speed test tile")
              var run = 0
              return {
                run += 1
                for region in tiles {
                  try gpu.run("speed test tile") { commands in
                    try source.develop(region, scale: 1, settings: development(run), gpu: gpu, into: texture, at: (0, 0), commands: &commands)
                  }
                }
              }
            },
            apple: {
              let filter = try apple.filter(made.url(file))
              support = settings == nil ? nil : apple.noiseSupport(filter)
              let texture = try apple.texture(width: tile, height: tile)
              var run = 0
              return {
                run += 1
                for region in tiles {
                  try apple.render(filter, scale: 1, settings: development(run), region: region, into: texture)
                }
              }
            }))
      }
    }
  }

  /// `base` with a white balance of its own for each run, as dragging it gives.
  static func balanced(_ base: RenderPlan.RawDevelopment, _ run: Int) -> RenderPlan.RawDevelopment {
    var settings = base
    settings.whiteBalance = .temperature(kelvin: run % 2 == 0 ? 5000 : 5600, tint: Double(run % 7))
    return settings
  }

  // MARK: The made-up files

  /// The file last made, written to a `.dng` file and kept while its cases run (the cases of one
  /// file come one after another); deleted when the next is made, or when this goes.
  final class MadeFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (name: String, url: URL)?

    /// Where `file` is on disk.
    func url(_ file: File) throws -> URL {
      try lock.withLock {
        if let last, last.name == file.name { return last.url }
        forget()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("speed-test-\(UUID().uuidString).dng")
        try RawSpeed.data(file).write(to: url)
        last = (file.name, url)
        return url
      }
    }

    private func forget() {
      if let last { try? FileManager.default.removeItem(at: last.url) }
      last = nil
    }

    deinit { forget() }
  }

  /// The file's bytes: a landscape-like scene (a sky over ground, edges and fine texture, a lamp
  /// that clips), with a sensor's noise. A mosaic is 12-bit samples with a black level; a linear
  /// picture, 16-bit. Stored as the phone stores its raw files: lossless JPEG tiles, eight across
  /// and four down (the phone's are 528 × 756 pixels for its 12 MP sensor), each side a multiple
  /// of 16 as TIFF asks.
  static func data(_ file: File) -> Data {
    let w = file.width, h = file.height
    var writer = DNGWriter(width: w, height: h)
    writer.model = "Made-up camera"
    let neutral = DNGWriter.neutral.map(Float.init)
    let planes = file.linear ? 3 : 1
    let black: Float = file.linear ? 0 : 64
    let white: Float = file.linear ? 65535 : 4095
    writer.planes = planes
    writer.black = Int(black)
    writer.white = Int(white)
    writer.tile = (width: ((w + 7) / 8 + 15) / 16 * 16, height: ((h + 3) / 4 + 15) / 16 * 16)
    var samples = [UInt16](repeating: 0, count: w * h * planes)
    samples.withUnsafeMutableBufferPointer { out in
      let base = out.baseAddress!
      let cfa = writer.cfa
      DispatchQueue.concurrentPerform(iterations: h) { y in
        let v = Float(y) / Float(h)
        for x in 0..<w {
          let u = Float(x) / Float(w)
          let light = RawSpeed.light(u, v, x, y)
          for p in 0..<planes {
            let c = file.linear ? p : Int(cfa[(y & 1) * 2 + (x & 1)])
            let signal = min(max(light[c] * neutral[c], 0), 1)
            // Shot noise and read noise, from a hash of the place.
            var hash = UInt32(truncatingIfNeeded: x &* 73_856_093 ^ y &* 19_349_663 ^ p &* 83_492_791)
            hash ^= hash >> 15
            hash = hash &* 0x2C1B_3C6D
            hash ^= hash >> 12
            let n = (Float(hash & 0xFFFF) / 65535 - 0.5) * 3.46
            let sample = black + signal * (white - black) + n * (2 + 8 * signal.squareRoot())
            base[(y * w + x) * planes + p] = UInt16(min(max(sample.rounded(), 0), white))
          }
        }
      }
    }
    return writer.data(samples: samples)
  }

  /// The scene's light (white-balanced camera light, 1 = a channel's clip) at (u, v) across and
  /// down the frame, pixel (x, y).
  static func light(_ u: Float, _ v: Float, _ x: Int, _ y: Int) -> SIMD3<Float> {
    var light: SIMD3<Float>
    if v < 0.45 {
      // Sky: a gradient, brighter towards the horizon.
      light = SIMD3<Float>(0.25, 0.35, 0.55) * (0.6 + v)
    } else {
      // Ground: fields with edges, and fine texture.
      let field = Float((Int(u * 9) + Int(v * 13)) % 3)
      light = SIMD3<Float>(0.12 + 0.05 * field, 0.16 + 0.03 * field, 0.06) * (1.4 - v)
      light *= 0.8 + 0.4 * Float((x / 3 + y / 5) % 2)
    }
    // A lamp that clips.
    let du = u - 0.7, dv = v - 0.3
    if du * du + dv * dv < 0.002 { light = SIMD3<Float>(1.6, 1.4, 1.1) }
    return light
  }
}

/// Apple's side of stage 1: `CIRAWFilter` developing into a half-float texture, its looks off as
/// the app had them (`PhotoSession.neutralize`), white balance and noise reduction as asked.
final class CoreImageRaw: @unchecked Sendable {
  let device: MTLDevice
  let context: CIContext

  init() throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw EngineError.renderFailed("this device has no Metal") }
    self.device = device
    var options: [CIContextOption: Any] = [
      .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue),
      .cacheIntermediates: false,
    ]
    if let working = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) {
      options[.workingColorSpace] = working
    }
    context = CIContext(mtlDevice: device, options: options)
  }

  /// A raw file's filter, opened by the file's name as the app opened raw files.
  func filter(_ url: URL) throws -> CIRAWFilter {
    guard let filter = CIRAWFilter(imageURL: url) else {
      throw EngineError.renderFailed("Apple's RAW decoder could not open the file")
    }
    PhotoSession.neutralize(filter)
    return filter
  }

  /// The filters available on this particular DNG. A requested amount alone doesn't tell us
  /// which of the two assignments in render will run.
  func noiseSupport(_ filter: CIRAWFilter) -> String {
    let luma = filter.isLuminanceNoiseReductionSupported ? "yes" : "no"
    let colour = filter.isColorNoiseReductionSupported ? "yes" : "no"
    return "noise reduction support, luminance \(luma), colour \(colour)"
  }

  func texture(width: Int, height: Int) throws -> MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
    descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
    descriptor.storageMode = .private
    guard let texture = device.makeTexture(descriptor: descriptor) else { throw EngineError.renderFailed("there is no room for the picture") }
    return texture
  }

  /// `region` (pixels from the top) of the development at `scale` drawn into `texture` at its
  /// origin, waiting until it is done.
  func render(_ filter: CIRAWFilter, scale: Double, settings: RenderPlan.RawDevelopment, region: PixelRect, into texture: MTLTexture) throws {
    filter.scaleFactor = Float(scale)
    if case .temperature(let kelvin, let tint) = settings.whiteBalance {
      filter.neutralTemperature = Float(kelvin)
      filter.neutralTint = Float(tint)
    }
    if filter.isLuminanceNoiseReductionSupported {
      filter.luminanceNoiseReductionAmount = Float(min(1, max(0, settings.luminanceSmoothing / 100)))
    }
    if filter.isColorNoiseReductionSupported {
      filter.colorNoiseReductionAmount = Float(min(1, max(0, settings.colorNoiseReduction / 100)))
    }
    guard let image = filter.outputImage?.atOrigin() else { throw EngineError.renderFailed("Apple's RAW decoder produced no image") }
    // Core Image counts rows from the bottom.
    let from = CGRect(x: region.x, y: Int(image.extent.height) - region.y - region.height, width: region.width, height: region.height)
    let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
    let task = try context.startTask(toRender: image, from: from, to: destination, at: .zero)
    _ = try task.waitUntilCompleted()
  }
}

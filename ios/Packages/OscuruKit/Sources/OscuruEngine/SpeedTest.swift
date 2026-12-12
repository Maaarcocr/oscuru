import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Metal
import OscuruCore
import OscuruGPU

/// The speed test: what the app draws, timed with Oscuru's renderer (`Benchmark.addRenderer`) and,
/// beside each case, with Core Image doing the same work the way the app's engine did before it
/// had a renderer of its own (`CoreImageScenes`); and raw files developed by Oscuru's RAW developer
/// and by Apple's (`RawSpeed`). The app runs it in Settings → Diagnostics, and the CI Macs on
/// every push.
public enum SpeedTest {
  /// The cases for `scenes` and `raws`: by default the app's pictures at the sizes of the phone's
  /// RAW files, and raw files of those sizes.
  public static func benchmark(scenes: [Benchmark.Scene] = Benchmark.scenes(), raws: [RawSpeed.File] = RawSpeed.files()) throws -> Benchmark {
    let gpu = try GPU.shared()
    let benchmark = Benchmark(gpu: gpu)
    let coreImage = try CoreImageScenes(gpu: gpu)
    let coreImageRaw = try CoreImageRaw()
    let renderer = try Renderer(gpu: gpu)
    benchmark.addRoundTrips(apple: { try coreImage.roundTrip(width: $0, height: $1) })
    RawSpeed.add(to: benchmark, files: raws, apple: coreImageRaw)
    benchmark.addRenderer(renderer, scenes: scenes, apple: coreImage.ready)
    // The side that went first lets go of what it keeps, so the other has the memory to itself.
    benchmark.between = { first in
      switch first {
      case .ours: renderer.letGo()
      case .apple:
        coreImage.context.clearCaches()
        coreImageRaw.context.clearCaches()
      }
    }
    return benchmark
  }

  /// Runs every case and returns the report (`Benchmark.report`): each case's time with both
  /// renderers, and where the graphics processor's time went in ours. Takes minutes; `progress`
  /// hears of each case as it starts (its number from 1, how many there are, its name).
  public static func run(
    scenes: [Benchmark.Scene] = Benchmark.scenes(), raws: [RawSpeed.File] = RawSpeed.files(), check: ((Int) throws -> Void)? = nil,
    progress: (Int, Int, String) -> Void = { _, _, _ in }
  ) throws -> String {
    try check?(0)
    let made = try SpeedTest.benchmark(scenes: scenes, raws: raws)
    made.check = check
    let results = made.run { index, name in progress(index + 1, made.cases.count, name) }
    if let interruption = made.interruption { throw interruption }
    return Benchmark.report(results, title: title(gpu: made.gpu))
  }

  /// What a report is titled: the graphics processor it ran on, and its interface.
  public static func title(gpu: GPU) -> String {
    "Oscuru's renderer and Core Image on \(gpu.name) (\(gpu.backend))"
  }
}

/// Core Image drawing the speed test's scenes as the app's engine did before Oscuru had a renderer
/// of its own (its graph of filters as of build 74): the photo developed once and kept, then, for
/// each picture, the development scaled to the size it is worked at, its light and colour, detail
/// and halation, the straightened crop, three local adjustments through their masks (a gradient,
/// the subject snapped to the photo's edges, an ellipse narrowed to the light tones), the vignette
/// and grain, drawn into an 8-bit Display P3 bitmap. What the plan does that that engine never did
/// is done the way Core Image would: the fitted profile as a colour cube, snapping a mask to edges
/// with its guided filter.
///
/// It starts from the same development as Oscuru's side (the made-up photo of `PatternSource`, at
/// the scale the renderer develops it), already on the graphics processor even where Oscuru's side
/// develops it region by region (a 48 MP export), so there it is a little ahead. Each run changes
/// the exposure a little, as an edit would, so Core Image cannot keep the last run's pictures.
final class CoreImageScenes: @unchecked Sendable {
  private let gpu: GPU
  private let device: MTLDevice
  let context: CIContext
  private let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
  private let lock = NSLock()
  private var runs = 0
  private let tables = Tables()
  /// Given each picture drawn (its width, height and pixels, top row first): for tests.
  var deliver: ((Int, Int, Data) -> Void)?

  init(gpu: GPU) throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw EngineError.renderFailed("this device has no Metal") }
    self.gpu = gpu
    self.device = device
    // As the engine's context was.
    var options: [CIContextOption: Any] = [
      .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue),
      .cacheIntermediates: true,
    ]
    if let working = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) {
      options[.workingColorSpace] = working
    }
    context = CIContext(mtlDevice: device, options: options)
  }

  /// Readies a scene, untimed (the photo developed, its subject found), and returns its drawing.
  func ready(_ scene: Benchmark.Scene, _ plan: RenderPlan) throws -> () throws -> Void {
    let frame = plan.renderSize(sourceWidth: scene.width, sourceHeight: scene.height, maxEdge: scene.maxEdge)
    let geometry = plan.geometryStage ?? RenderPlan.Geometry(outputAspect: Double(frame.width) / Double(frame.height), homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])
    let k = ReferenceRenderer.blockSize(geometry, sourceWidth: scene.width, sourceHeight: scene.height, width: frame.width, height: frame.height)
    let developed = try development(width: scene.width, height: scene.height, k: k, settings: plan.raw)
    // The part drawn, in Core Image's terms (rows from the bottom).
    var drawn = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
    if let region = scene.region {
      let size = plan.renderSize(sourceWidth: scene.width, sourceHeight: scene.height, maxEdge: scene.maxEdge, region: region)
      let left = min(frame.width - size.width, max(0, Int((region.x * Double(frame.width)).rounded())))
      let top = min(frame.height - size.height, max(0, Int((region.y * Double(frame.height)).rounded())))
      drawn = CGRect(x: left, y: frame.height - top - size.height, width: size.width, height: size.height)
    }
    // The subject as Vision found it on a small picture, stretched over the frame.
    let long = max(scene.width, scene.height)
    let matte = PatternSource.subject(width: scene.width * 1024 / long, height: scene.height * 1024 / long)
    let subject = CoreImageScenes.opaque(
      CIImage(
        bitmapData: matte.values.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: matte.width * 4,
        size: CGSize(width: matte.width, height: matte.height), format: .Rf, colorSpace: nil)
    )
    .transformed(by: CGAffineTransform(scaleX: CGFloat(frame.width) / CGFloat(matte.width), y: CGFloat(frame.height) / CGFloat(matte.height)))
    let prepared = Prepared(
      scene: scene, development: developed, k: k, frame: CGSize(width: frame.width, height: frame.height), drawn: drawn, subject: subject)
    return { [self] in
      let run = lock.withLock { () -> Int in
        runs += 1
        return runs
      }
      try draw(prepared, exposure: 0.001 * Double(run % 100))
    }
  }

  /// A picture of one colour, `width` × `height`, drawn and read back: what drawing any picture
  /// costs (`Benchmark.addRoundTrips`).
  func roundTrip(width: Int, height: Int) throws -> () throws -> Void {
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    return { [self] in
      let run = lock.withLock { () -> Int in
        runs += 1
        return runs
      }
      // A colour of its own each time, so Core Image cannot keep the last picture.
      let grey = CGFloat(0.3 + 0.001 * Double(run % 100))
      let image = CIImage(color: CIColor(red: grey, green: grey, blue: grey)).cropped(to: bounds)
      _ = try bitmap(image, bounds: bounds, rows: height)
    }
  }

  struct Prepared {
    let scene: Benchmark.Scene
    /// The photo developed at 1 / k, in the working space, its extent at the origin.
    let development: CIImage
    let k: Int
    /// The whole frame drawn at this size, and the part of it drawn.
    let frame: CGSize
    let drawn: CGRect
    let subject: CIImage
  }

  // MARK: Drawing

  /// Builds the scene's graph, as the engine built one for every picture, and draws it: a full-size
  /// export in bands of about 8 MP, as the engine drew one.
  private func draw(_ prepared: Prepared, exposure: Double) throws {
    let image = try graph(prepared, exposure: exposure)
    let width = Int(prepared.drawn.width)
    let height = Int(prepared.drawn.height)
    let rows = prepared.scene.export ? max(1, 8_000_000 / width) : height
    let canvas = try bitmap(image, bounds: prepared.drawn, rows: rows)
    deliver?(width, height, canvas)
  }

  /// As with the RAW comparison, ask Core Image for a task that reports errors. The older
  /// render(toBitmap:) entry point aborted inside Core Image on a phone. Keep the same RGBA8
  /// canvas and wait for every band while its memory is borrowed and the timer is running.
  func bitmap(_ image: CIImage, bounds: CGRect, rows: Int) throws -> Data {
    let width = Int(bounds.width), height = Int(bounds.height)
    guard width > 0, height > 0, rows > 0 else { throw EngineError.renderFailed("there was nothing to draw") }
    let strideBytes = width * 4
    var canvas = Data(count: strideBytes * height)
    try canvas.withUnsafeMutableBytes { (memory: UnsafeMutableRawBufferPointer) -> Void in
      guard let base = memory.baseAddress else { throw EngineError.renderFailed("there is no room for the picture") }
      // Top band first: Core Image counts rows from the bottom.
      for top in stride(from: 0, to: height, by: rows) {
        try autoreleasepool {
          let count = min(rows, height - top)
          let band = CGRect(x: bounds.minX, y: bounds.maxY - CGFloat(top + count), width: bounds.width, height: CGFloat(count))
          let start = base + top * strideBytes
          let destination = CIRenderDestination(bitmapData: start, width: width, height: count, bytesPerRow: strideBytes, format: .RGBA8)
          destination.colorSpace = displayP3
          let task = try context.startTask(toRender: image.settingAlphaOne(in: band), from: band, to: destination, at: .zero)
          _ = try task.waitUntilCompleted()
          // A refused render can leave the zeroed canvas untouched.
          for row in [0, count / 2, count - 1] {
            for column in [0, width / 2, width - 1] {
              guard start.load(fromByteOffset: row * strideBytes + 4 * column + 3, as: UInt8.self) != 0 else {
                throw EngineError.renderFailed("Core Image did not draw the picture")
              }
            }
          }
        }
      }
    }
    return canvas
  }

  /// The engine's graph for the scene over its development.
  private func graph(_ prepared: Prepared, exposure: Double) throws -> CIImage {
    let edited = prepared.scene.edited
    let photo = CGSize(width: prepared.scene.width, height: prepared.scene.height)
    let angle = edited ? 1.5 : 0
    let crop = edited ? CGRect(x: 0.03, y: 0.02, width: 0.94, height: 0.95) : CGRect(x: 0, y: 0, width: 1, height: 1)
    // The scale the frame is drawn at, of the photo at full size.
    let trim = CoreImageScenes.straightenScale(angle: angle, size: photo)
    let scale = prepared.frame.width / (photo.width * trim * crop.width)
    // The kept development, to the size it is worked at.
    var image = CoreImageScenes.lanczos(prepared.development, by: scale * CGFloat(prepared.k))
    let working = image.extent
    let edge = max(working.width, working.height)

    // Exposure and white balance, the profile's base curve and its colours.
    let gain = pow(2, (edited ? 0.35 : 0) + FittedModel.defaultExposure(make: "Apple") + exposure)
    image = CoreImageScenes.gains(image, edited ? [gain * 1.04, gain, gain * 0.95] : [gain, gain, gain])
    image = curves(image, tables.baseCurve, domain: Tables.baseCurveDomain)
    image = cube(image, tables.profile)
    if edited {
      let shadows = CIFilter.highlightShadowAdjust()
      shadows.inputImage = image.clampedToExtent()
      shadows.shadowAmount = 0.28
      shadows.highlightAmount = 0.615
      image = (shadows.outputImage ?? image).cropped(to: working)
      // Clarity and texture.
      image = CoreImageScenes.unsharp(image, radius: 0.02 * edge, intensity: 0.14)
      image = CoreImageScenes.unsharp(image, radius: 0.003 * edge, intensity: 0.072)
      image = curves(image, tables.tone)
      image = cube(image, tables.colour)
      let sharpen = CIFilter.sharpenLuminance()
      sharpen.inputImage = image.clampedToExtent()
      sharpen.sharpness = 0.3
      sharpen.radius = Float(max(1, 0.0008 * edge))
      image = (sharpen.outputImage ?? image).cropped(to: working)
      image = CoreImageScenes.halation(image, strength: 0.2, radius: 0.012 * edge, threshold: 0.63)
    }

    // Straightened and cropped to the frame.
    image = CoreImageScenes.framed(image, angle: angle, trim: trim, crop: crop, frame: prepared.frame)
    guard edited else { return image }
    let frame = image.extent
    let long = max(frame.width, frame.height)

    // The sky, through a gradient: darker, its highlights down, more colourful.
    var current = image
    let sky = CIFilter.linearGradient()
    sky.point0 = CGPoint(x: frame.width / 2, y: frame.height)
    sky.point1 = CGPoint(x: frame.width / 2, y: frame.height * 0.55)
    sky.color0 = CIColor(red: 1, green: 1, blue: 1)
    sky.color1 = CIColor(red: 0, green: 0, blue: 0)
    var adjusted = CoreImageScenes.gains(current, [0.758, 0.758, 0.758])
    adjusted = curves(adjusted, tables.highlightsDown)
    let saturation = CIFilter.colorControls()
    saturation.inputImage = adjusted
    saturation.saturation = 1.15
    saturation.brightness = 0
    saturation.contrast = 1
    adjusted = saturation.outputImage ?? adjusted
    image = CoreImageScenes.blend(adjusted, over: current, mask: CoreImageScenes.opaque(sky.outputImage ?? current).cropped(to: frame))

    // The subject, snapped to the photo's edges: a little brighter and warmer, softer in contrast.
    current = image
    let snapped = try CoreImageScenes.snapped(prepared.subject.cropped(to: frame), guide: current)
    adjusted = CoreImageScenes.gains(current, [1.22, 1.19, 1.15])
    adjusted = CoreImageScenes.unsharp(adjusted, radius: 0.02 * long, intensity: -0.105)
    image = CoreImageScenes.blend(adjusted, over: current, mask: snapped)

    // The light tones in an ellipse: brighter, whiter whites.
    current = image
    let unit: CGFloat = 1000
    let ellipse = CIFilter.radialGradient()
    ellipse.center = CGPoint(x: unit / 2, y: unit / 2)
    ellipse.radius0 = Float(unit / 2 * 0.2)
    ellipse.radius1 = Float(unit / 2)
    ellipse.color0 = CIColor(red: 1, green: 1, blue: 1)
    ellipse.color1 = CIColor(red: 0, green: 0, blue: 0)
    let placed = (ellipse.outputImage ?? current)
      .transformed(
        by: CGAffineTransform(translationX: -unit / 2, y: -unit / 2)
          .concatenating(CGAffineTransform(scaleX: 0.7 * frame.width / unit, y: 0.6 * frame.height / unit))
          .concatenating(CGAffineTransform(translationX: 0.6 * frame.width, y: 0.6 * frame.height))
      )
      .cropped(to: frame)
    let ranges = cube(current, tables.lightTones)
    let weights = CIFilter.linearToSRGBToneCurve()
    weights.inputImage = ranges
    let light = CoreImageScenes.combine(CoreImageScenes.opaque(placed), CoreImageScenes.opaque(weights.outputImage ?? ranges), CIFilter.multiplyCompositing())
    adjusted = CoreImageScenes.gains(current, [1.11, 1.11, 1.11])
    adjusted = curves(adjusted, tables.whitesUp)
    image = CoreImageScenes.blend(adjusted, over: current, mask: light.cropped(to: frame))

    image = CoreImageScenes.vignette(image, amount: 0.18)
    return CoreImageScenes.grain(image, strength: 0.0216, size: 0.000562, roughness: 0.5)
  }

  // MARK: The photo developed

  /// The made-up photo developed at 1 / k, as a Metal texture Core Image reads in place, in the
  /// working space. Only this scene's prepared work retains it. Clearing CIContext's caches
  /// cannot release a development still held here (390 MB at the largest size).
  private func development(width: Int, height: Int, k: Int, settings: RenderPlan.RawDevelopment) throws -> CIImage {
    let size = (width: (width + k - 1) / k, height: (height + k - 1) / k)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size.width, height: size.height, mipmapped: false)
    descriptor.usage = [.shaderRead]
    #if os(macOS)
      descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
    #else
      descriptor.storageMode = .shared
    #endif
    guard let texture = device.makeTexture(descriptor: descriptor) else {
      throw EngineError.renderFailed("there is no room for a development of \(size.width) × \(size.height)")
    }
    // Developed by the graphics processor in strips of about 16 MB, each read back and written in.
    let source = PatternSource(width: width, height: height)
    let rows = max(1, min(size.height, (1 << 24) / (size.width * 8)))
    let strip = try gpu.texture(width: size.width, height: rows, format: .rgba16Float, label: "development for Core Image")
    for top in stride(from: 0, to: size.height, by: rows) {
      let count = min(rows, size.height - top)
      var commands = Commands()
      try source.develop(
        PixelRect(x: 0, y: top, width: size.width, height: count), scale: 1 / Double(k), settings: settings, gpu: gpu, into: strip, at: (0, 0),
        commands: &commands)
      let readback = commands.read(strip, PixelRect(x: 0, y: 0, width: size.width, height: count))
      try gpu.run(commands, label: "development for Core Image")
      readback.data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        guard let base = bytes.baseAddress else { return }
        texture.replace(region: MTLRegionMake2D(0, top, size.width, count), mipmapLevel: 0, withBytes: base, bytesPerRow: size.width * 8)
      }
    }
    guard let image = CIImage(mtlTexture: texture, options: [.colorSpace: NSNull()]) else {
      throw EngineError.renderFailed("Core Image cannot read the development")
    }
    // Metal's rows run from the top, Core Image's from the bottom; linear ProPhoto to the working space.
    return CoreImageSource.apply(RenderPlan.Output.matrix(.sRGB), to: image.oriented(.downMirrored).atOrigin())
  }

  // MARK: Filters, as the engine used them

  private static func lanczos(_ image: CIImage, by factor: CGFloat) -> CIImage {
    guard abs(factor - 1) > 0.001 else { return image }
    let resize = CIFilter.lanczosScaleTransform()
    resize.inputImage = image
    resize.scale = Float(factor)
    resize.aspectRatio = 1
    return (resize.outputImage ?? image).atOrigin()
  }

  private static func gains(_ image: CIImage, _ gains: [Double]) -> CIImage {
    let matrix = CIFilter.colorMatrix()
    matrix.inputImage = image
    matrix.rVector = CIVector(x: CGFloat(gains[0]), y: 0, z: 0, w: 0)
    matrix.gVector = CIVector(x: 0, y: CGFloat(gains[1]), z: 0, w: 0)
    matrix.bVector = CIVector(x: 0, y: 0, z: CGFloat(gains[2]), w: 0)
    return matrix.outputImage ?? image
  }

  private func curves(_ image: CIImage, _ table: Data, domain: Double = 1) -> CIImage {
    let filter = CIFilter.colorCurves()
    filter.inputImage = image
    filter.curvesData = table
    filter.curvesDomain = CIVector(x: 0, y: CGFloat(domain))
    filter.colorSpace = displayP3
    return filter.outputImage ?? image
  }

  private func cube(_ image: CIImage, _ table: Data) -> CIImage {
    let filter = CIFilter.colorCubeWithColorSpace()
    filter.inputImage = image
    filter.cubeDimension = Float(Tables.cubeSize)
    filter.cubeData = table
    filter.colorSpace = displayP3
    return filter.outputImage ?? image
  }

  private static func unsharp(_ image: CIImage, radius: CGFloat, intensity: Double) -> CIImage {
    let extent = image.extent
    let filter = CIFilter.unsharpMask()
    filter.inputImage = image.clampedToExtent()
    filter.radius = Float(radius)
    filter.intensity = Float(intensity)
    return (filter.outputImage ?? image).cropped(to: extent)
  }

  /// A red-orange glow spreading from the bright parts, screened on top.
  private static func halation(_ image: CIImage, strength: CGFloat, radius: CGFloat, threshold: CGFloat) -> CIImage {
    let extent = image.extent
    let span = max(0.02, 1 - threshold)
    let lift = CIFilter.colorMatrix()
    lift.inputImage = image
    let weights = CIVector(x: 0.2126 / span, y: 0.7152 / span, z: 0.0722 / span, w: 0)
    lift.rVector = weights
    lift.gVector = weights
    lift.bVector = weights
    lift.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
    lift.biasVector = CIVector(x: -threshold / span, y: -threshold / span, z: -threshold / span, w: 1)
    let clamp = CIFilter.colorClamp()
    clamp.inputImage = lift.outputImage
    clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1)
    clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
    let tint = CIFilter.colorMatrix()
    tint.inputImage = clamp.outputImage
    tint.rVector = CIVector(x: strength, y: 0, z: 0, w: 0)
    tint.gVector = CIVector(x: 0, y: 0.22 * strength, z: 0, w: 0)
    tint.bVector = CIVector(x: 0, y: 0, z: 0.06 * strength, w: 0)
    tint.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
    guard let bright = tint.outputImage else { return image }
    let blur = CIFilter.gaussianBlur()
    blur.inputImage = bright.clampedToExtent()
    blur.radius = Float(max(1, radius))
    guard let glow = blur.outputImage?.cropped(to: extent) else { return image }
    let screen = CIFilter.screenBlendMode()
    screen.inputImage = glow
    screen.backgroundImage = image
    return (screen.outputImage ?? image).cropped(to: extent)
  }

  /// Turned about its middle and trimmed of the corners that leaves empty, cropped, and brought to
  /// exactly the frame's size.
  private static func framed(_ input: CIImage, angle: Double, trim: CGFloat, crop: CGRect, frame: CGSize) -> CIImage {
    var image = input
    let size = image.extent.size
    if abs(angle) > 0.001 {
      let centre = CGPoint(x: size.width / 2, y: size.height / 2)
      image = image.transformed(
        by: CGAffineTransform(translationX: -centre.x, y: -centre.y)
          .concatenating(CGAffineTransform(rotationAngle: -CGFloat(angle) * .pi / 180))
          .concatenating(CGAffineTransform(translationX: centre.x, y: centre.y)))
    }
    let kept = CGRect(x: size.width * (1 - trim) / 2, y: size.height * (1 - trim) / 2, width: size.width * trim, height: size.height * trim)
    // The crop measures y from the top; Core Image from the bottom.
    let cropped = CGRect(
      x: kept.minX + kept.width * crop.minX, y: kept.minY + kept.height * (1 - crop.minY - crop.height), width: kept.width * crop.width,
      height: kept.height * crop.height)
    image = image.cropped(to: cropped)
      .transformed(by: CGAffineTransform(translationX: -cropped.minX, y: -cropped.minY))
      .transformed(by: CGAffineTransform(scaleX: frame.width / cropped.width, y: frame.height / cropped.height))
    return image.cropped(to: CGRect(origin: .zero, size: frame))
  }

  /// A mask snapped to the photo's edges by Core Image's guided filter, worked out on at most 1024
  /// pixels a side and brought up to the frame along the photo's own edges, as Oscuru snaps its
  /// masks on its coarse tier.
  private static func snapped(_ mask: CIImage, guide: CIImage) throws -> CIImage {
    let frame = guide.extent
    let factor = min(1, 1024 / max(frame.width, frame.height))
    let luminance = CIFilter.colorMatrix()
    luminance.inputImage = guide
    let weights = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
    luminance.rVector = weights
    luminance.gVector = weights
    luminance.bVector = weights
    guard let filter = CIFilter(name: "CIGuidedFilter") else { throw EngineError.renderFailed("Core Image has no guided filter here") }
    filter.setValue(lanczos(mask, by: factor), forKey: kCIInputImageKey)
    filter.setValue(luminance.outputImage ?? guide, forKey: "inputGuideImage")
    filter.setValue(4, forKey: kCIInputRadiusKey)
    filter.setValue(0.001, forKey: "inputEpsilon")
    guard let output = filter.outputImage else { throw EngineError.renderFailed("Core Image's guided filter gave nothing") }
    return opaque(output).cropped(to: frame)
  }

  private static func blend(_ image: CIImage, over background: CIImage, mask: CIImage) -> CIImage {
    let blend = CIFilter.blendWithMask()
    blend.inputImage = image
    blend.backgroundImage = background
    blend.maskImage = mask
    return (blend.outputImage ?? background).cropped(to: background.extent)
  }

  private static func combine(_ base: CIImage, _ other: CIImage, _ filter: CIFilter & CICompositeOperation) -> CIImage {
    filter.inputImage = other
    filter.backgroundImage = base
    return filter.outputImage ?? base
  }

  /// The first channel to every channel, fully opaque: masks are read as greys.
  private static func opaque(_ image: CIImage) -> CIImage {
    let matrix = CIFilter.colorMatrix()
    matrix.inputImage = image
    let first = CIVector(x: 1, y: 0, z: 0, w: 0)
    matrix.rVector = first
    matrix.gVector = first
    matrix.bVector = first
    matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
    matrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
    return matrix.outputImage ?? image
  }

  /// Darker towards the corners.
  private static func vignette(_ image: CIImage, amount: Double) -> CIImage {
    let extent = image.extent
    let adjusted = CIFilter.exposureAdjust()
    adjusted.inputImage = image
    adjusted.ev = Float(-1.6 * amount)
    let unit: CGFloat = 1000
    let gradient = CIFilter.radialGradient()
    gradient.center = CGPoint(x: unit / 2, y: unit / 2)
    gradient.radius0 = Float(unit * 0.3)
    gradient.radius1 = Float(unit * 0.75)
    gradient.color0 = CIColor(red: 0, green: 0, blue: 0)
    gradient.color1 = CIColor(red: 1, green: 1, blue: 1)
    guard let mask = gradient.outputImage, let edges = adjusted.outputImage else { return image }
    let stretched = mask.transformed(by: CGAffineTransform(scaleX: extent.width / unit, y: extent.height / unit))
    return blend(edges, over: image, mask: stretched.cropped(to: extent))
  }

  /// Monochrome grain, strongest in the midtones, its size following the frame.
  private static func grain(_ image: CIImage, strength: CGFloat, size: CGFloat, roughness: CGFloat) -> CIImage {
    let extent = image.extent
    let pixels = size * max(extent.width, extent.height)
    let scale = max(1, pixels)
    let weight = strength * min(1, pixels)
    guard let fine = noise(scale: scale, weight: weight * (1 - 0.6 * roughness), offset: .zero, extent: extent),
      let coarse = noise(scale: scale * 2.5, weight: weight * 0.9 * roughness, offset: CGPoint(x: 517, y: 313), extent: extent)
    else { return image }
    let sum = CIFilter.additionCompositing()
    sum.inputImage = coarse
    sum.backgroundImage = fine
    let grey = CIFilter.colorMatrix()
    grey.inputImage = sum.outputImage
    grey.biasVector = CIVector(x: 0.5, y: 0.5, z: 0.5, w: 1)
    grey.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
    guard let texture = grey.outputImage?.cropped(to: extent) else { return image }
    let encode = CIFilter.linearToSRGBToneCurve()
    encode.inputImage = image
    let overlay = CIFilter.overlayBlendMode()
    overlay.inputImage = texture
    overlay.backgroundImage = encode.outputImage
    let decode = CIFilter.sRGBToneCurveToLinear()
    decode.inputImage = overlay.outputImage
    return (decode.outputImage ?? image).cropped(to: extent)
  }

  private static func noise(scale: CGFloat, weight: CGFloat, offset: CGPoint, extent: CGRect) -> CIImage? {
    guard let random = CIFilter.randomGenerator().outputImage else { return nil }
    let grains = random.transformed(by: CGAffineTransform(translationX: offset.x, y: offset.y).concatenating(CGAffineTransform(scaleX: scale, y: scale)))
      .cropped(to: extent)
      .settingAlphaOne(in: extent)
    let gain = weight / 0.29
    let matrix = CIFilter.colorMatrix()
    matrix.inputImage = grains
    let pick = CIVector(x: 0, y: gain, z: 0, w: 0)
    matrix.rVector = pick
    matrix.gVector = pick
    matrix.bVector = pick
    matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
    matrix.biasVector = CIVector(x: -0.5 * gain, y: -0.5 * gain, z: -0.5 * gain, w: 1)
    return matrix.outputImage
  }

  /// The share of a frame that survives straightening.
  static func straightenScale(angle: Double, size: CGSize) -> CGFloat {
    guard abs(angle) > 0.001, size.width > 0, size.height > 0 else { return 1 }
    let radians = CGFloat(abs(angle)) * .pi / 180
    let long = max(size.width / size.height, size.height / size.width)
    return 1 / (cos(radians) + long * sin(radians))
  }

  /// The edit's tables as the engine's recipe held them, made once: curves of 1024 entries and
  /// cubes of 33. What they hold changes nothing of Core Image's time.
  struct Tables {
    static let curveSize = 1024
    static let cubeSize = 33
    static let baseCurveDomain = 4.0

    /// Highlights rolled off towards white, over [0, 4].
    let baseCurve = Tables.curve { x in
      let v = x * Tables.baseCurveDomain
      return v / (1 + v / 6)
    }
    /// A gentle S.
    let tone = Tables.curve { x in x + 0.08 * sin(2 * .pi * x) * x * (1 - x) * 4 }
    let highlightsDown = Tables.curve { x in x - 0.15 * x * x * (1 - x) }
    let whitesUp = Tables.curve { x in min(1, x * 1.04) }
    /// The fitted profile's colours, and the edit's (a little less saturated).
    let profile = Tables.cube { r, g, b in (r, g, b, 1) }
    let colour = Tables.cube { r, g, b in
      let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
      return (y + (r - y) * 0.96, y + (g - y) * 0.96, y + (b - y) * 0.96, 1)
    }
    /// How light each colour is, as a weight from 0.4 up, encoded.
    let lightTones = Tables.cube { r, g, b in
      let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
      let weight = min(1, max(0, (y - 0.3) / 0.2))
      return (weight, weight, weight, 1)
    }

    static func curve(_ f: (Double) -> Double) -> Data {
      var values: [Float] = []
      values.reserveCapacity(curveSize * 3)
      for index in 0..<curveSize {
        let value = Float(f(Double(index) / Double(curveSize - 1)))
        values += [value, value, value]
      }
      return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func cube(_ f: (Double, Double, Double) -> (Double, Double, Double, Double)) -> Data {
      var values: [Float] = []
      values.reserveCapacity(cubeSize * cubeSize * cubeSize * 4)
      let last = Double(cubeSize - 1)
      // Red changes fastest, then green, then blue.
      for b in 0..<cubeSize {
        for g in 0..<cubeSize {
          for r in 0..<cubeSize {
            let (x, y, z, w) = f(Double(r) / last, Double(g) / last, Double(b) / last)
            values += [Float(x), Float(y), Float(z), Float(w)]
          }
        }
      }
      return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
  }
}

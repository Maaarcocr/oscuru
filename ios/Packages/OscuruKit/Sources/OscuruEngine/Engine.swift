import CoreImage
import Foundation
import ImageIO
import OscuruCore
import OscuruGPU
import UniformTypeIdentifiers
import os

/// Opens photos and renders their editing states with Oscuru's renderer (`OscuruGPU`): each
/// state becomes a `RenderPlan`, run on the graphics processor over the photo as stage 1 develops
/// it (for now Apple's decoders: `CoreImageSource`). Safe to call from any thread: each photo
/// renders one thing at a time, and different photos render at the same time, so one photo's long
/// render does not hold up the others. Full-size work (exports, zooms) runs one at a time across
/// all photos, so two of them never need their memory at once.
///
/// The pipeline and its stages are docs/pipeline.md's.
public final class Engine: @unchecked Sendable {
  /// What the engine is doing for a photo, or waiting to do: for seeing where time goes.
  public struct Activity: Sendable, Identifiable {
    public enum State: String, Sendable {
      /// Waiting for the photo, which is drawing something else.
      case waitingForPhoto
      /// Waiting for other full-size work, which goes one at a time across all photos.
      case waitingForLarge
      /// Waiting for the app to be back on screen.
      case waitingForScreen
      case working
    }

    public let id: UUID
    /// The engine's id of the photo (the app's photo id, then a dash and a suffix).
    public let photo: String
    /// What was asked for: the engine call, such as "image(id:state:defaults:options:)".
    public let what: String
    public let large: Bool
    public internal(set) var state: State
    /// When it was asked for, and when its current state began.
    public let asked: Date
    public internal(set) var since: Date
    /// How long it took, once done; and whether it failed.
    public internal(set) var seconds: Double?
    public internal(set) var failed = false
  }

  /// Apple's decoders draw with this: stage 1 until Oscuru's own RAW developer takes over.
  let context: CIContext
  /// Renders plans; made the first time it is needed, and again after the device was lost.
  private var shared: Renderer?
  private let rendererLock = NSLock()

  /// Guards `sessions` and the activity records; never held while anything renders.
  private let lock = NSLock()
  private var sessions: [String: PhotoSession] = [:]
  /// Holds work while the app is off screen (`isInBackground`).
  private let screen = NSCondition()
  private var background = false
  private var current: [UUID: Activity] = [:]
  private var done: [Activity] = []
  private static let doneKept = 60
  /// Held by full-size work, one at a time (see `using`).
  private let large = NSLock()

  /// The screen's and exports' colour space, and the one pictures for models are in.
  private let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
  private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

  /// Renders up to this long edge are previews; larger ones are full-size work.
  static let previewEdge: Double = 2048

  /// Where the on-device models are (see `DepthEstimator`); nil when this build has none.
  private let models: URL?
  /// Guards loading the models.
  private let modelLock = NSLock()
  private var loadedDepthEstimator: DepthEstimator?
  /// When loading it last failed: tried again a little later, not on every render, and not never.
  private var depthEstimatorFailed: Date?

  /// `models` is the folder holding the model depth ranges need.
  public init(models: URL? = nil) {
    self.models = models
    var options: [CIContextOption: Any] = [
      .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue),
      .cacheIntermediates: true,
    ]
    // Linear Rec. 709, unclipped: what `CoreImageSource` takes on to ProPhoto.
    if let working = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) {
      options[.workingColorSpace] = working
    }
    context = CIContext(options: options)
  }

  /// The renderer, on the device every renderer shares (`GPU.shared`).
  func renderer() throws -> Renderer {
    try rendererLock.withLock {
      if let shared, shared.gpu.lostReason == nil { return shared }
      do {
        let made = try Renderer(gpu: GPU.shared())
        shared = made
        return made
      } catch {
        throw EngineError.renderFailed("the graphics processor could not be used: \(error)")
      }
    }
  }

  /// Set while the app is in the background, where iOS does not let it use the graphics processor
  /// (drawing there fails): work asked for meanwhile waits until the app is back. The textures the
  /// renderer keeps for later renders are let go of meanwhile.
  public var isInBackground: Bool {
    get { screen.withLock { background } }
    set {
      screen.withLock {
        background = newValue
        if !newValue { screen.broadcast() }
      }
      if newValue { rendererLock.withLock { shared }?.letGo() }
    }
  }

  private func waitUntilOnScreen() {
    screen.withLock {
      while background { screen.wait() }
    }
  }

  /// What the engine is doing and waiting to do now, oldest first.
  public var activity: [Activity] { lock.withLock { current.values.sorted { $0.asked < $1.asked } } }
  /// What it did last, newest first, with how long each took.
  public var recentActivity: [Activity] { lock.withLock { done.reversed() } }

  /// Runs `work` on an open photo, holding it: a photo renders one thing at a time, while other
  /// photos render. `large` work (`isLarge`) also waits for other large work, and lets go of what
  /// it left in Core Image's cache when done. Each call is recorded while it waits and works (`activity`).
  private func using<T>(_ id: String, large isLarge: Bool = false, what: String = #function, _ work: (PhotoSession) throws -> T) throws -> T {
    let session = try lock.withLock { () throws -> PhotoSession in
      guard let session = sessions[id] else { throw EngineError.unknownPhoto(id) }
      return session
    }
    let now = Date()
    let token = UUID()
    lock.withLock { current[token] = Activity(id: token, photo: id, what: what, large: isLarge, state: .waitingForPhoto, asked: now, since: now) }
    var failed = true
    defer {
      lock.withLock {
        guard var finished = current.removeValue(forKey: token) else { return }
        finished.seconds = Date().timeIntervalSince(finished.asked)
        finished.failed = failed
        done.append(finished)
        if done.count > Engine.doneKept { done.removeFirst(done.count - Engine.doneKept) }
      }
    }
    func enter(_ state: Activity.State) {
      lock.withLock {
        current[token]?.state = state
        current[token]?.since = Date()
      }
    }
    if isInBackground {
      enter(.waitingForScreen)
      waitUntilOnScreen()
    }
    session.lock.lock()
    defer { session.lock.unlock() }
    guard isLarge else {
      enter(.working)
      let result = try work(session)
      failed = false
      return result
    }
    enter(.waitingForLarge)
    large.lock()
    defer {
      context.clearCaches()
      large.unlock()
    }
    enter(.working)
    let result = try work(session)
    failed = false
    return result
  }

  /// Runs renderer work, its failures told as the engine's.
  @discardableResult
  private func rendering<T>(_ work: () throws -> T) throws -> T {
    do {
      return try work()
    } catch let error as GPUError {
      throw EngineError.renderFailed(error.description)
    }
  }

  /// A render that develops more than a preview's worth: at full size, larger than a preview, or a
  /// part of the frame (developed at whatever size the part needs).
  static func isLarge(_ options: RenderOptions) -> Bool {
    options.maxEdge <= 0 || options.maxEdge > previewEdge || options.region != nil
  }

  private var depthEstimator: DepthEstimator? {
    modelLock.withLock {
      if loadedDepthEstimator == nil, let models, Engine.mayRetry(depthEstimatorFailed) {
        loadedDepthEstimator = try? DepthEstimator(folder: models)
        depthEstimatorFailed = loadedDepthEstimator == nil ? Date() : nil
      }
      return loadedDepthEstimator
    }
  }

  private static func mayRetry(_ failed: Date?) -> Bool {
    guard let failed else { return true }
    return Date().timeIntervalSince(failed) > 30
  }

  /// Whether frames merged onto a finer grid (scale 2) are drawn as such. Off in the app for now:
  /// the phone's RAW decoder gives up on pictures that large, and a photo with one crashed the app
  /// each time it was drawn. Such a photo is drawn from its frames merged at scale 1 instead.
  public var finerGrid = false

  /// Opens a photo under an id of the caller's choosing and reports what it is.
  public func open(id: String, url: URL) throws -> PhotoInfo {
    let session = try PhotoSession(url: url)
    session.finerGrid = finerGrid
    session.makeRoom = { [weak self] bytes, what in try self?.makeRoom(bytes, for: what) }
    lock.withLock { sessions[id] = session }
    return session.info
  }

  /// Lets go of what is kept only to draw faster, all of which is made again when needed: every
  /// photo's developed pictures and merged pictures (a photo drawing now keeps its own), the
  /// textures the renderer keeps for later renders, and Core Image's caches. For when memory runs
  /// short: iOS warning, or work that needs the room.
  public func letGo() {
    let open = lock.withLock { Array(sessions.values) }
    for session in open where session.lock.try() {
      session.letGo()
      session.lock.unlock()
    }
    rendererLock.withLock { shared }?.letGo()
    context.clearCaches()
  }

  /// Runs the speed test (`SpeedTest.run`) and returns its report. It takes minutes, so it runs as
  /// full-size work, one at a time with every photo's, after letting go of what photos keep, and
  /// shows in `activity` as "speed test" while it waits and works. `progress` hears of each case as
  /// it starts: its number from 1, how many there are, and its name.
  public func speedTest(
    scenes: [Benchmark.Scene] = Benchmark.scenes(), raws: [RawSpeed.File] = RawSpeed.files(), progress: (Int, Int, String) -> Void = { _, _, _ in }
  ) throws -> String {
    let token = UUID()
    let now = Date()
    let state: Activity.State = isInBackground ? .waitingForScreen : .waitingForLarge
    lock.withLock { current[token] = Activity(id: token, photo: "Speed test", what: "speed test", large: true, state: state, asked: now, since: now) }
    func enter(_ state: Activity.State) {
      lock.withLock {
        current[token]?.state = state
        current[token]?.since = Date()
      }
    }
    var failed = true
    defer {
      lock.withLock {
        guard var finished = current.removeValue(forKey: token) else { return }
        finished.seconds = Date().timeIntervalSince(finished.asked)
        finished.failed = failed
        done.append(finished)
        if done.count > Engine.doneKept { done.removeFirst(done.count - Engine.doneKept) }
      }
    }
    if state == .waitingForScreen {
      waitUntilOnScreen()
      enter(.waitingForLarge)
    }
    large.lock()
    defer {
      context.clearCaches()
      large.unlock()
    }
    enter(.working)
    letGo()
    // The phone can leave the foreground or run low on memory during the test, including
    // while waiting for the large-work lock. Stop before asking for another GPU submission.
    let report = try SpeedTest.run(scenes: scenes, raws: raws, check: { [self] bytes in
      guard !isInBackground else { throw EngineError.renderFailed("the speed test was interrupted when the app left the screen") }
      try makeRoom(bytes, for: "run the speed test")
    }, progress: progress)
    failed = false
    return report
  }

  /// How much more memory iOS lets the app take, in bytes; nil where the system does not say.
  static var availableMemory: Int? {
    #if os(iOS)
      return Int(os_proc_available_memory())
    #else
      return nil
    #endif
  }

  /// Kept free beside heavy work, for drawing and everything else the app does meanwhile.
  static let headroom = 400_000_000

  /// Makes room for `bytes` more before heavy work (`what`) starts: when memory is short, lets go of
  /// what other photos keep; throws when even that leaves too little, so the work fails with a
  /// reason instead of the app being ended mid-way.
  func makeRoom(_ bytes: Int, for what: String) throws {
    guard let available = Engine.availableMemory, available > 0, available < bytes + Engine.headroom else { return }
    letGo()
    guard let after = Engine.availableMemory, after < bytes + Engine.headroom else { return }
    throw EngineError.notEnoughMemory(what, needed: bytes, available: after)
  }

  /// Closes a photo. A render of it already under way finishes first.
  public func close(id: String) {
    lock.withLock { sessions[id] = nil }
  }

  /// Opens a file for as long as `work` runs, under an id of its own: for a look at a photo that
  /// is not otherwise open.
  public func with<T>(_ url: URL, _ work: (String, PhotoInfo) throws -> T) throws -> T {
    let id = "temporary-\(UUID().uuidString)"
    let info = try open(id: id, url: url)
    defer { close(id: id) }
    return try work(id, info)
  }

  /// The photo for the screen, in Display P3. `defaults` are the photo's as its state was started
  /// from (the photo's own when nil): what tells a white balance left as shot.
  public func image(id: String, state: EditingState, defaults: PhotoDefaults? = nil, options: RenderOptions) throws -> CGImage {
    try using(id, large: Engine.isLarge(options)) { session in
      try picture(session, state, defaults: defaults, options: options, space: .displayP3).image(space: displayP3)
    }
  }

  /// The photo as an sRGB JPEG: what a model is shown. (Models read sRGB; a wide-gamut file would look washed out to them.)
  public func jpeg(id: String, state: EditingState, defaults: PhotoDefaults? = nil, options: RenderOptions, quality: Double = 0.85) throws -> Data {
    try using(id, large: Engine.isLarge(options)) { session in
      try JPEG.data(of: try picture(session, state, defaults: defaults, options: options, space: .sRGB).image(space: sRGB), quality: quality)
    }
  }

  /// A small sRGB RGBA8 bitmap of the photo, top row first, for histograms and statistics: at most
  /// `longEdge` pixels on the long edge of what `options` shows.
  public func bitmap(
    id: String, state: EditingState, defaults: PhotoDefaults? = nil, options: RenderOptions = RenderOptions(maxEdge: 256), longEdge: Int = 192
  ) throws -> (pixels: Data, width: Int, height: Int) {
    var options = options
    options.maxEdge = options.maxEdge > 0 ? min(options.maxEdge, Double(longEdge)) : Double(longEdge)
    return try using(id, large: Engine.isLarge(options)) { session in
      let picture = try self.picture(session, state, defaults: defaults, options: options, space: .sRGB)
      return (picture.pixels, picture.width, picture.height)
    }
  }

  /// The photo with the area a mask covers painted red, as an sRGB JPEG, and the share of the
  /// frame the mask covers (0 to 1).
  public func maskPreview(
    id: String, state: EditingState, defaults: PhotoDefaults? = nil, mask: Mask, options: RenderOptions, quality: Double = 0.85
  ) throws -> (jpeg: Data, coverage: Double) {
    var options = options
    options.mask = mask
    return try using(id, large: Engine.isLarge(options)) { session in
      let picture = try self.picture(session, state, defaults: defaults, options: options, space: .sRGB)
      return (try JPEG.data(of: try picture.image(space: sRGB), quality: quality), picture.coverage ?? 0)
    }
  }

  /// What lining up and merging a shot's frames the way `state` says found of each frame, by its
  /// number, making the merge now if it is not kept already. Nil when the photo has no frames, or
  /// they cannot be merged that way.
  public func frameReports(id: String, state: EditingState) throws -> [Int: FrameReport]? {
    try using(id) { session in try session.frameReports(for: state.frames?.way) }
  }

  /// The edge, in pixels, of the tiles a full-size export is rendered in: no step of a large
  /// photo's render needs more than a tile's worth of graphics memory at once.
  nonisolated(unsafe) static var exportTileEdge = 1024

  /// Develops the photo at full resolution into a JPEG file, in Display P3, carrying the capture details over.
  public func export(id: String, state: EditingState, defaults: PhotoDefaults? = nil, to url: URL, quality: Double = 0.95) throws -> (width: Int, height: Int) {
    try using(id, large: true) { session in
      let renderer = try self.renderer()
      session.use(frames: state.frames?.way)
      let plan = session.plan(state, defaults: defaults ?? session.info.defaults, space: .displayP3)
      let source = session.developer(context: context)
      let size = plan.renderSize(sourceWidth: source.width, sourceHeight: source.height, maxEdge: 0)
      try makeRoom(size.width * size.height * 4, for: "export this photo")
      guard
        let canvas = CGContext(
          data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0, space: displayP3,
          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
        let memory = canvas.data
      else { throw EngineError.renderFailed("there is no room for a picture of \(size.width) × \(size.height)") }
      let rowBytes = canvas.bytesPerRow
      let mattes = session.mattes(
        framing: state, defaults: defaults ?? session.info.defaults, fullFrame: false, renderer: renderer, context: context,
        estimator: { [weak self] in self?.depthEstimator })
      try rendering {
        // Tile by tile, each into its rows of the picture (top row first).
        try renderer.renderTiles(plan, source: source, size: size, mattes: mattes, tile: Engine.exportTileEdge) { rect, pixels in
          pixels.withUnsafeBytes { (tile: UnsafeRawBufferPointer) in
            for row in 0..<rect.height {
              memory.advanced(by: (rect.y + row) * rowBytes + rect.x * 4)
                .copyMemory(from: tile.baseAddress!.advanced(by: row * rect.width * 4), byteCount: rect.width * 4)
            }
          }
        }
      }
      guard let picture = canvas.makeImage() else { throw EngineError.renderFailed("the developed picture could not be kept") }
      let properties = Engine.exportProperties(session.properties, width: size.width, height: size.height, quality: quality)
      guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw EngineError.renderFailed("the JPEG file could not be created")
      }
      CGImageDestinationAddImage(destination, picture, properties as CFDictionary)
      guard CGImageDestinationFinalize(destination) else { throw EngineError.renderFailed("the JPEG could not be written") }
      return (size.width, size.height)
    }
  }

  /// The capture details of the file a photo was opened from, for a JPEG of it: what describes the
  /// original's own pixels (a RAW's sensor layout, its size, bit depth and turn) is left out or
  /// made true of the JPEG.
  static func exportProperties(_ source: [String: Any], width: Int, height: Int, quality: Double) -> [String: Any] {
    var properties = source
    for key in [
      kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth, kCGImagePropertyColorModel, kCGImagePropertyProfileName,
      kCGImagePropertyHasAlpha, kCGImagePropertyIsFloat, kCGImagePropertyIsIndexed, kCGImagePropertyDNGDictionary, kCGImagePropertyRawDictionary,
    ] {
      properties[key as String] = nil
    }
    // The turn is already in the pixels.
    properties[kCGImagePropertyOrientation as String] = 1
    if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
      tiff[kCGImagePropertyTIFFOrientation as String] = 1
      tiff[kCGImagePropertyTIFFCompression as String] = nil
      tiff[kCGImagePropertyTIFFPhotometricInterpretation as String] = nil
      properties[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    if var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
      exif[kCGImagePropertyExifPixelXDimension as String] = width
      exif[kCGImagePropertyExifPixelYDimension as String] = height
      properties[kCGImagePropertyExifDictionary as String] = exif
    }
    properties[kCGImageDestinationLossyCompressionQuality as String] = min(1, max(0.1, quality))
    return properties
  }

  /// The picture `options` asks for of the photo with `state`, encoded in `space`: the frame at
  /// `options.maxEdge` (or full size), all of it or `options.region`, with `options.mask` painted
  /// over it, or the depth estimate instead of the photo.
  func picture(_ session: PhotoSession, _ state: EditingState, defaults: PhotoDefaults?, options: RenderOptions, space: RenderPlan.Output.Space) throws
    -> RenderedPicture
  {
    let renderer = try self.renderer()
    let defaults = defaults ?? session.info.defaults
    session.use(frames: state.frames?.way)
    var plan = session.plan(state, defaults: defaults, space: space, fullFrame: options.fullFrame)
    let source = session.developer(context: context)
    let region = options.region.map { FrameRegion(x: Double($0.minX), y: Double($0.minY), width: Double($0.width), height: Double($0.height)) }
    let estimator = { [weak self] () -> DepthEstimator? in self?.depthEstimator }
    if options.depth {
      // Shown as greys whose encoded value is the distance: black nearest, white farthest.
      guard let map = session.depth(renderer: renderer, context: context, estimator: estimator) else {
        throw EngineError.renderFailed("this build cannot estimate depth")
      }
      let depth = Finding.depth(map)
      let size = plan.renderSize(sourceWidth: source.width, sourceHeight: source.height, maxEdge: options.maxEdge, region: region)
      let frame = plan.frameSize(sourceWidth: source.width, sourceHeight: source.height)
      let framed = Matte.framedSize(of: depth, frame: frame, sourceWidth: source.width, sourceHeight: source.height)
      let matte = depth.framed(
        through: plan.geometryStage, sourceWidth: source.width, sourceHeight: source.height, width: framed.width, height: framed.height)
      return Renderer.depthPicture(matte, width: size.width, height: size.height, region: region)
    }
    var shown: Int?
    if let mask = options.mask {
      plan.masks.append(RenderPlan.MaskPlan(mask: mask))
      shown = plan.masks.count - 1
    }
    let mattes = session.mattes(framing: state, defaults: defaults, fullFrame: options.fullFrame, renderer: renderer, context: context, estimator: estimator)
    return try rendering {
      try renderer.picture(plan, source: source, maxEdge: options.maxEdge, region: region, mattes: mattes, showing: shown)
    }
  }
}

import CoreGraphics
import Foundation
import ImageIO
import OscuruCore
import OscuruGPU
import OscuruRaw
import UniformTypeIdentifiers

/// One opened photo: what it is, the pictures it is developed from (pipeline stage 1: Oscuru's own
/// RAW developer for the raw files it reads, `RawShot`, and `RasterSource` for processed photos,
/// with a fallback for unsupported RAW files), its plans, and what the phone's models
/// found in it. The original file is only ever read.
///
/// Not thread-safe: `Engine` uses each session only while holding its `lock`.
public final class PhotoSession {
  let lock = NSLock()
  public let url: URL
  public let isRaw: Bool
  /// Full-resolution size after the file's own orientation is applied: the developed image's.
  public private(set) var size: CGSize
  public private(set) var info = PhotoInfo(fileName: "", typeIdentifier: "", isRaw: false, width: 0, height: 0)
  /// Image properties (EXIF and friends) to carry into exports.
  public let properties: [String: Any]
  /// The EXIF orientation (1 to 8) the file asks for, which development applies: mask areas
  /// imported from presets sit on the sensor, before it (`RenderPlan.orientation`).
  public let orientation: Int

  /// What the photo is developed from.
  private enum Origin {
    /// A raw file Oscuru's own developer reads (DNG): its picture, on the graphics processor once
    /// developed. Merges of its frames are found by their way (`rawSource(for:)`).
    case raw(OscuruRaw.RawSource)
    /// A raw format it does not read yet, through Apple's decoder with its looks off.
    case appleRaw(CoreImageSource)
    /// A rendered file, including JPEG, HEIC and PNG.
    case picture(ImageFile)
  }
  private let origin: Origin
  /// Whether Oscuru's own RAW developer develops the photo.
  var ownRawDeveloper: Bool {
    if case .raw = origin { return true }
    return false
  }
  private var rawFacts: RawFacts? {
    if case .raw(let file) = origin { return file.facts }
    return nil
  }
  /// The frames of the shot, when the camera kept them beside the file (see `FrameSet`).
  private(set) var frameSet: FrameSet?
  /// RAW pictures the photo is developed from other than its file: one frame alone, or its frames
  /// merged another way than the camera's, by `FrameMerge.Way.key`, the last used last.
  private var sources: [(key: String, source: OscuruRaw.RawSource)] = []
  private static let maxSources = 3
  /// Merges are made one at a time across all photos: one onto a finer grid takes the best part
  /// of a gigabyte while it is made.
  private static let merging = NSLock()
  /// Asks the engine for room before heavy work (bytes, what it is for); set by the engine.
  var makeRoom: ((Int, String) throws -> Void)?
  /// Whether merges onto a finer grid are drawn as such (see `Engine.finerGrid`).
  var finerGrid = false

  /// `way` as it is drawn: at scale 1 unless finer grids are.
  private func drawn(_ way: FrameMerge.Way?) -> FrameMerge.Way? {
    guard var way, way.scale > 1, !finerGrid else { return way }
    way.scale = 1
    return way
  }
  /// How many merges other than the camera's are kept as files: older ones are made again when asked for.
  private static let maxMerges = 5
  /// What the kept merges may take together, in bytes.
  private static let mergesRoom = 1_000_000_000

  /// What the renderer develops the photo from, at its present size, its developments kept.
  private var developerAtSize: KeptDevelopments?
  /// What the models found in the photo ("subject", "people", "sky"), over the developed image,
  /// searched for once each.
  private var foundMattes: [String: Matte?] = [:]
  /// The photo as the models see it: developed as opened, small, uncropped.
  private var analysis: FinderPicture?
  /// The photo as framed (`key`) for selecting objects in, kept for further selections in it.
  private var selectionPicture: (key: String, picture: FinderPicture)?
  /// Objects selected so far, by framing and points: their mattes over the frame.
  private var selections: [String: Matte?] = [:]
  /// How far each part of the photo is, estimated once, on the whole uncropped picture.
  private var depthMap: DepthMap?
  private var estimatedDepth = false
  /// The depth estimate as a matte, made once: the same matte every render, so what the renderer
  /// keeps of it framed (`FramedMattes`) is found again.
  private var depthMatte: Matte?

  private static let rawExtensions: Set<String> = [
    "dng", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2", "pef", "srw", "3fr", "erf", "mos", "mrw", "x3f", "iiq", "gpr", "raw",
  ]

  public init(url: URL) throws {
    self.url = url
    // Image I/O may not recognise a camera container that the shared unpacker can read.
    let source = CGImageSourceCreateWithURL(url as CFURL, nil)
    let typeIdentifier = source.flatMap { CGImageSourceGetType($0) as String? } ?? UTType(filenameExtension: url.pathExtension)?.identifier ?? ""
    let fileProperties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] } ?? [:]
    properties = fileProperties

    let conformsToRaw = UTType(typeIdentifier)?.conforms(to: .rawImage) ?? false
    let looksRaw = conformsToRaw || PhotoSession.rawExtensions.contains(url.pathExtension.lowercased())
    // A shot whose frames the camera kept: the file is its own merge of them, and where their merging starts.
    let manifest = url.deletingLastPathComponent().appendingPathComponent(FrameSet.folder).appendingPathComponent(FrameSet.manifest)
    let kept = looksRaw ? (try? Data(contentsOf: manifest)).flatMap { try? JSONDecoder().decode(FrameSet.self, from: $0) } : nil
    let set = kept.flatMap { $0.frames.isEmpty ? nil : $0 }

    let defaults: PhotoDefaults
    if looksRaw, let data = try? Data(contentsOf: url, options: .mappedIfSafe),
      let file = try? OscuruRaw.RawSource(data: data, exposure: set.map { $0.brightening(of: $0.merge) } ?? 0, codecs: .system)
    {
      isRaw = true
      defaults = file.facts.photoDefaults
      orientation = PhotoSession.exifOrientation(file.facts.orientation)
      size = CGSize(width: file.width, height: file.height)
      origin = .raw(file)
      frameSet = set
    } else if looksRaw, let file = CoreImageSource(url: url) {
      isRaw = true
      defaults = PhotoDefaults(temperature: Double(file.temperature), tint: Double(file.tint))
      orientation = PhotoSession.exifOrientation(file.orientation)
      size = CGSize(width: file.width, height: file.height)
      origin = .appleRaw(file)
    } else {
      isRaw = false
      defaults = PhotoDefaults()
      orientation = PhotoSession.exifOrientation((fileProperties[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1)
      guard let source else { throw EngineError.cannotOpen("the file is not an image") }
      let file = try ImageFile(source)
      size = orientation >= 5 ? CGSize(width: file.height, height: file.width) : CGSize(width: file.width, height: file.height)
      origin = .picture(file)
    }
    guard size.width >= 1, size.height >= 1, size.width.isFinite, size.height.isFinite else {
      throw EngineError.cannotOpen("the image is empty")
    }
    info = PhotoSession.describe(
      url: url, typeIdentifier: typeIdentifier, properties: fileProperties, isRaw: isRaw, size: size, defaults: defaults)
    if let frameSet {
      info.frameSet = frameSet
      info.defaults.frames = FrameMerge(way: frameSet.merge)
    }
  }

  /// An EXIF orientation, 1 (as stored) for one outside 1 to 8, as decoders read it.
  private static func exifOrientation(_ value: Int) -> Int { (1...8).contains(value) ? value : 1 }

  /// Takes the photo's size from the picture its frames are merged into as `way` says (its file's
  /// when nil) before it is rendered: frames merged onto a finer grid make a photo twice as wide
  /// and high. Every other picture of the photo (another way of merging laid in through a mask) is
  /// developed to this size. Does nothing for a photo without frames.
  func use(frames way: FrameMerge.Way?) {
    guard frameSet != nil, let source = rawSource(for: way) else { return }
    let wanted = CGSize(width: source.width, height: source.height)
    guard wanted != size, wanted.width >= 1, wanted.height >= 1 else { return }
    size = wanted
    info.width = source.width
    info.height = source.height
    analysis = nil
    developerAtSize = nil
  }

  // MARK: Developing

  /// What the renderer develops the photo from (pipeline stage 1), at the photo's present size:
  /// each whole development is kept on the graphics processor while it is small enough, so the
  /// renders after an edit (anything but white balance, noise reduction and calibration) only copy
  /// from it; a larger one (a full-size export of a big photo) is developed region by region.
  func developer() -> KeptDevelopments {
    if let developerAtSize { return developerAtSize }
    let width = Int(size.width.rounded()), height = Int(size.height.rounded())
    let source: SceneSource
    switch origin {
    case .raw(let file):
      source = RawShot(width: width, height: height, lens: file.lens) { [weak self] way in
        guard let self, let picture = self.rawSource(for: way) else { throw EngineError.renderFailed("the photo was closed") }
        // Frames merged onto a finer grid make a picture four times the sensor's, which the
        // developer holds whole while it develops.
        if picture.width * picture.height > 2 * file.width * file.height {
          try self.makeRoom?(picture.width * picture.height * 24, "draw the frames merged onto a finer grid")
        }
        return picture
      }
    case .appleRaw(let file):
      source = file
    case .picture(let file):
      source = file.developer(orientation: orientation)
    }
    let made = KeptDevelopments(source)
    developerAtSize = made
    return made
  }

  // MARK: Plans

  /// What a plan is made from, besides what the photo itself says (whether it is RAW, its make).
  private struct PlanKey: Equatable {
    let state: EditingState
    let defaults: PhotoDefaults
    let aspect: Double
  }

  /// Plans made lately, the one used last at the end. Making a plan works out its colour tables on
  /// the processor, which takes long enough to see; the same edit is drawn many times over (the
  /// screen, the conversation's card, what the assistant is shown, a zoom, an export), in different
  /// sizes and colour spaces from one plan.
  private var plans: [(key: PlanKey, plan: RenderPlan)] = []
  private static let plansKept = 8

  /// The plan for `state` over this photo, encoded in `space`. `fullFrame` shows the whole frame
  /// as straightened and turned, without the crop rectangle or the vignette that goes with it.
  func plan(_ state: EditingState, defaults: PhotoDefaults, space: RenderPlan.Output.Space, fullFrame: Bool = false) -> RenderPlan {
    var state = state
    if fullFrame {
      state.crop.x = 0
      state.crop.y = 0
      state.crop.width = 1
      state.crop.height = 1
      try? state.set(["PostCropVignetteAmount": 0])
    }
    let key = PlanKey(state: state, defaults: defaults, aspect: Double(size.width / size.height))
    var plan: RenderPlan
    if let index = plans.firstIndex(where: { $0.key == key }) {
      let kept = plans.remove(at: index)
      plans.append(kept)
      plan = kept.plan
    } else {
      plan = RenderPlan(
        state: state, defaults: defaults, aspect: key.aspect, camera: isRaw ? (info.make ?? "") : nil,
        orientation: orientation, rawFacts: rawFacts, focalLength35mm: info.focalLength35mm)
      plans.append((key, plan))
      if plans.count > PhotoSession.plansKept { plans.removeFirst() }
    }
    // The encoding is the plan's last step only: everything before it is the same in every space.
    plan.output = RenderPlan.Output(space: space)
    return plan
  }

  // MARK: Frames

  /// The raw picture a way of merging the shot's frames gives, as Oscuru's own developer reads it:
  /// the file itself for the camera's own way (or a photo without frames), one frame's file for
  /// that frame alone, otherwise a merge made now unless it is kept from before. A merge that cannot
  /// be made (the frames are gone or cannot be read) leaves the photo as its file has it. Nil for a
  /// photo Oscuru's developer does not develop.
  private func rawSource(for asked: FrameMerge.Way?) -> OscuruRaw.RawSource? {
    guard case .raw(let file) = origin else { return nil }
    let way = drawn(asked)
    guard let way, let set = frameSet, way.key != set.merge.key else { return file }
    if let index = sources.firstIndex(where: { $0.key == way.key }) {
      let found = sources.remove(at: index)
      sources.append(found)
      return found.source
    }
    guard let url = try? rawFile(for: way, set: set), let data = try? Data(contentsOf: url, options: .mappedIfSafe),
      let source = try? OscuruRaw.RawSource(data: data, exposure: set.brightening(of: way), codecs: .system)
    else { return file }
    sources.append((way.key, source))
    if sources.count > PhotoSession.maxSources { sources.removeFirst() }
    return source
  }

  /// Lets go of what is kept only to draw faster, all made again when needed (see `Engine.letGo`).
  func letGo() {
    developerAtSize?.letGo()
    if case .raw(let file) = origin { file.letGo() }
    if case .picture(let file) = origin { file.letGo() }
    sources = []
    analysis = nil
    selectionPicture = nil
    plans = []
  }

  /// The DNG a way of merging gives, made if it is not there.
  private func rawFile(for way: FrameMerge.Way, set: FrameSet) throws -> URL {
    let folder = url.deletingLastPathComponent()
    let frames = folder.appendingPathComponent(FrameSet.folder)
    func frame(_ number: Int) -> URL { frames.appendingPathComponent(FrameSet.fileName(of: number)) }
    if way.isSingle {
      guard FileManager.default.fileExists(atPath: frame(way.base).path) else { throw EngineError.cannotOpen("frame \(way.base) is not kept") }
      return frame(way.base)
    }
    let merges = folder.appendingPathComponent(FrameSet.mergesFolder)
    // A merge onto a finer grid is named apart: before build 48 one was written as a single strip
    // of hundreds of megabytes, which the RAW decoder crashed on each time the photo was drawn.
    // Such a file is let go and the merge made again.
    let file = merges.appendingPathComponent(way.scale > 1 ? "\(way.key)-strips.dng" : "\(way.key).dng")
    if way.scale > 1 {
      let old = merges.appendingPathComponent("\(way.key).dng")
      try? FileManager.default.removeItem(at: old)
      try? FileManager.default.removeItem(at: old.deletingPathExtension().appendingPathExtension("json"))
    }
    if FileManager.default.fileExists(atPath: file.path) {
      // Used now: the last to be made room for.
      try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
      return file
    }
    guard set.kept else { throw EngineError.cannotOpen("the frames are not kept") }
    PhotoSession.merging.lock()
    defer { PhotoSession.merging.unlock() }
    // What it takes while it is made: the frames, the merged picture and its file as it is written.
    var sensor = size
    if case .raw(let file) = origin { sensor = CGSize(width: file.width, height: file.height) }
    let pixels = Int(sensor.width * sensor.height)
    let picture = way.scale > 1 ? pixels * way.scale * way.scale * 3 * 2 : pixels * 2
    letGo()
    try makeRoom?(way.use.count * pixels * 2 + 2 * picture + 150_000_000, way.scale > 1 ? "merge these frames onto a finer grid" : "merge these frames")
    let result = try FrameMerging.merge(way, light: set.light) { try DNG.frame(of: Data(contentsOf: frame($0))) }
    // The base frame's own file, with the merged picture in place of its own.
    let base = try Data(contentsOf: frame(way.base))
    let merged: Data
    switch result.merged {
    case .mosaic(let picture): merged = try DNG.replacingFrame(of: base, with: picture.frame)
    case .rgb(let picture, _): merged = try DNG.replacingFrame(of: base, with: picture)
    }
    try FileManager.default.createDirectory(at: merges, withIntermediateDirectories: true)
    try merged.write(to: file, options: .atomic)
    let reports = Dictionary(uniqueKeysWithValues: result.reports.map { (String($0.key), $0.value) })
    try? JSONEncoder().encode(reports).write(to: file.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
    // Room for it: the merges used longest ago go, past a few of them or past what they may take
    // together (one onto a finer grid takes several times a frame's room). The newest stays.
    let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
    let kept = (try? FileManager.default.contentsOfDirectory(at: merges, includingPropertiesForKeys: keys)) ?? []
    let dated = kept.filter { $0.pathExtension == "dng" }.map { url -> (url: URL, date: Date, size: Int) in
      let values = try? url.resourceValues(forKeys: Set(keys))
      return (url, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
    }
    var room = 0
    for (index, merge) in dated.sorted(by: { $0.date > $1.date }).enumerated() {
      room += merge.size
      guard index > 0, index >= PhotoSession.maxMerges || room > PhotoSession.mergesRoom else { continue }
      try? FileManager.default.removeItem(at: merge.url)
      try? FileManager.default.removeItem(at: merge.url.deletingPathExtension().appendingPathExtension("json"))
    }
    return file
  }

  /// What lining up and merging found of each frame a way uses, by frame number, making the merge
  /// if it is not there. Nil when the photo has no frames or they cannot be merged that way.
  func frameReports(for asked: FrameMerge.Way?) throws -> [Int: FrameReport]? {
    guard let way = drawn(asked), let set = frameSet else { return nil }
    if way.key == set.merge.key {
      return Dictionary(uniqueKeysWithValues: set.frames.enumerated().map { ($0.offset + 1, $0.element.report) }.filter { $0.0 != way.base })
    }
    let file: URL
    do {
      file = try rawFile(for: way, set: set)
    } catch let error as EngineError {
      // No room is said; frames gone or unreadable are no merge.
      if case .notEnoughMemory = error { throw error }
      return nil
    } catch {
      return nil
    }
    guard !way.isSingle, let data = try? Data(contentsOf: file.deletingPathExtension().appendingPathExtension("json")),
      let reports = try? JSONDecoder().decode([String: FrameReport].self, from: data)
    else { return [:] }
    return Dictionary(uniqueKeysWithValues: reports.compactMap { key, value in Int(key).map { ($0, value) } })
  }

  // MARK: What is in the picture

  /// What `finder` finds in the photo, for its masks: the subject, people and sky over the
  /// developed image, a tapped object over the frame `state` (as framed, `fullFrame` or not) shows,
  /// and the depth estimate. Each is looked for when a mask first needs it, then kept.
  func mattes(framing state: EditingState, defaults: PhotoDefaults, fullFrame: Bool, renderer: Renderer, finder: Finder) -> PhotoMattes {
    PhotoMattes(
      found: { [unowned self] kind in self.found(kind, renderer: renderer, finder: finder) },
      object: { [unowned self] area in
        self.selection(area, framing: state.crop, fullFrame: fullFrame, defaults: defaults, renderer: renderer, finder: finder)
      },
      depth: { [unowned self] in self.depthMatte(renderer: renderer, finder: finder) })
  }

  /// The subject, people or sky over the developed image; nil when there is none, or the model
  /// cannot run.
  func found(_ kind: String, renderer: Renderer, finder: Finder) -> Matte? {
    if let known = foundMattes[kind] { return known }
    // Looked for once there is a picture to look in: a picture that could not be drawn is looked
    // in again next time, instead of the photo having no subject from then on.
    guard ["subject", "people", "sky"].contains(kind), let picture = analysisPicture(renderer: renderer) else { return nil }
    let found: ReferenceMatte?
    switch kind {
    case "subject": found = finder.subject(in: picture)
    case "people": found = finder.people(in: picture)
    default: found = finder.sky(in: picture)
    }
    let matte = found.map { Matte(width: $0.width, height: $0.height, values: $0.values) }
    foundMattes[kind] = matte
    return matte
  }

  /// The object at the area's points (without what is at its excluded points) in the photo framed
  /// as `crop` says, as a matte over that frame. The picture is drawn once per framing; each
  /// selection is kept. Nil when nothing is there or the model cannot run.
  func selection(_ area: MaskArea, framing crop: Crop, fullFrame: Bool, defaults: PhotoDefaults, renderer: Renderer, finder: Finder) -> Matte? {
    let framing = "\(crop)|\(fullFrame)"
    let key = "\(framing)|\(area.points)|\(area.exclude)"
    if let known = selections[key] { return known }
    let picture: FinderPicture
    if let saved = selectionPicture, saved.key == framing {
      picture = saved.picture
    } else {
      // The photo as opened, small, framed as it is now.
      var opened = EditingState(defaults: defaults)
      opened.crop = crop
      let plan = self.plan(opened, defaults: defaults, space: .sRGB, fullFrame: fullFrame)
      guard let drawn = try? renderer.picture(plan, source: developer(), maxEdge: 1024) else { return nil }
      picture = PhotoSession.finderPicture(drawn)
      selectionPicture = (framing, picture)
    }
    let matte = finder.object(in: picture, points: area.points, exclude: area.exclude).map { Matte(width: $0.width, height: $0.height, values: $0.values) }
    if selections.count > 32 { selections.removeAll() }
    selections[key] = matte
    return matte
  }

  /// How far each part of the photo is, over the whole picture as opened (before any crop, so a
  /// crop does not change the scale). Nil when the model cannot run.
  func depth(renderer: Renderer, finder: Finder) -> DepthMap? {
    if !estimatedDepth, let picture = analysisPicture(renderer: renderer) {
      estimatedDepth = true
      depthMap = finder.depth(in: picture)
    }
    return depthMap
  }

  /// The depth estimate as a matte, made once.
  func depthMatte(renderer: Renderer, finder: Finder) -> Matte? {
    if let depthMatte { return depthMatte }
    depthMatte = depth(renderer: renderer, finder: finder).map { Matte(width: $0.width, height: $0.height, values: $0.values) }
    return depthMatte
  }

  /// The photo as the models see it: developed as opened, uncropped and unturned, at most 1024
  /// pixels on its long edge, in sRGB.
  func analysisPicture(renderer: Renderer) -> FinderPicture? {
    if let analysis { return analysis }
    var opened = EditingState(defaults: info.defaults)
    opened.crop = Crop()
    var plan = self.plan(opened, defaults: info.defaults, space: .sRGB)
    plan.stages.removeAll {
      if case .geometry = $0 { return true }
      return false
    }
    analysis = (try? renderer.picture(plan, source: developer(), maxEdge: 1024)).map(PhotoSession.finderPicture)
    return analysis
  }

  /// A rendered picture (RGBA, sRGB) as the models take it.
  static func finderPicture(_ picture: RenderedPicture) -> FinderPicture {
    var rgb = [UInt8](repeating: 0, count: picture.width * picture.height * 3)
    picture.pixels.withUnsafeBytes { (rgba: UnsafeRawBufferPointer) in
      for pixel in 0..<(picture.width * picture.height) {
        rgb[pixel * 3] = rgba[pixel * 4]
        rgb[pixel * 3 + 1] = rgba[pixel * 4 + 1]
        rgb[pixel * 3 + 2] = rgba[pixel * 4 + 2]
      }
    }
    return FinderPicture(width: picture.width, height: picture.height, rgb: rgb)
  }

  static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

  private static func describe(
    url: URL, typeIdentifier: String, properties: [String: Any], isRaw: Bool, size: CGSize,
    defaults: PhotoDefaults
  ) -> PhotoInfo {
    let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
    let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
    var info = PhotoInfo(
      fileName: url.lastPathComponent, typeIdentifier: typeIdentifier, isRaw: isRaw, width: Int(size.width.rounded()), height: Int(size.height.rounded()),
      defaults: defaults)
    func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
    info.make = tiff[kCGImagePropertyTIFFMake as String] as? String
    info.model = tiff[kCGImagePropertyTIFFModel as String] as? String
    info.lens = exif[kCGImagePropertyExifLensModel as String] as? String
    info.iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue
    info.exposureTime = number(exif[kCGImagePropertyExifExposureTime as String])
    info.aperture = number(exif[kCGImagePropertyExifFNumber as String])
    info.focalLength = number(exif[kCGImagePropertyExifFocalLength as String])
    info.focalLength35mm = number(exif[kCGImagePropertyExifFocalLenIn35mmFilm as String])
    info.dateTaken = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String
    return info
  }
}

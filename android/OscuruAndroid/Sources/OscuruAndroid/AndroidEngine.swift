import CAndroidHost
import Foundation
import OscuruCore
import OscuruFlow
import OscuruGPU
import OscuruRaw
import OscuruScripting

/// The engine on Android: Oscuru's own RAW developer and renderer (OscuruRaw, OscuruGPU), on the
/// phone's Vulkan through WebGPU. The same stages the iPhone draws with, without Apple's parts:
/// RAW files through Oscuru's own developer, other pictures (JPEG, HEIC, PNG, WebP) decoded by
/// Android (ImageDecoder) as ImageIO decodes them on the iPhone. Masks of the subject, people, sky and
/// tapped objects come from `finder` (SAM 3.1 on LiteRT), as `PhotoFindings` asks for them; no
/// depth or frame merges yet.
public final class AndroidEngine: PhotoEngine, @unchecked Sendable {
    /// A picture as this engine makes it: 8-bit sRGB, RGBA, top row first.
    public final class Bitmap: @unchecked Sendable {
        public let pixels: Data
        public let width: Int
        public let height: Int

        init(pixels: Data, width: Int, height: Int) {
            self.pixels = pixels
            self.width = width
            self.height = height
        }
    }

    public struct CannotOpen: Error, CustomStringConvertible {
        public let description: String
    }

    private final class Photo {
        let info: PhotoInfo
        /// What Oscuru's developer read of a RAW file; nil for a picture.
        let facts: RawFacts?
        let developments: KeptDevelopments
        /// What the finder found in it.
        let findings = PhotoFindings()

        init(info: PhotoInfo, facts: RawFacts?, developments: KeptDevelopments) {
            self.info = info
            self.facts = facts
            self.developments = developments
        }
    }

    private let lock = NSLock()
    private var photos: [String: Photo] = [:]
    /// One render at a time on the graphics processor; a render may draw the pictures its masks
    /// are found in, inside it.
    private let drawing = NSRecursiveLock()
    private var made: Renderer?
    /// What finds the subject, people, sky and tapped objects; nil: no masks found by models.
    private let finder: (any Finder)?

    public init(finder: (any Finder)? = nil) {
        self.finder = finder
    }

    private func renderer() throws -> Renderer {
        // A device the system took away (a reset, a hang) is opened again, with a renderer of its own.
        if let made, made.gpu.lostReason == nil { return made }
        let renderer = try Renderer(gpu: GPU.shared())
        made = renderer
        return renderer
    }

    /// Opens the graphics processor and compiles the renderer's and decoder's kernels, so the first photo doesn't
    /// wait for them. On a thread of its own, at launch; a render meanwhile waits only for the kernel
    /// it needs.
    public func warmUp() {
        let started = Date()
        do {
            let renderer = try drawing.withLock { try self.renderer() }
            try renderer.warmUp()
            // Then a made-up camera file opened and drawn as a photo is, for the decoder's kernels.
            let file = FileManager.default.temporaryDirectory.appending(path: "oscuru-warm-up.dng")
            try RawSource.madeUpFile().write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let id = "warm-up"
            let info = try open(id: id, url: file)
            defer { close(id: id) }
            // As phone photos open: with noise reduction, drawn small (Home) and large (the editor).
            var defaults = info.defaults
            defaults.noiseReduction = max(defaults.noiseReduction, 20)
            for edge in [256.0, 1536] {
                _ = try render(id: id, state: EditingState(defaults: defaults), defaults: defaults, maxEdge: edge)
            }
            oscuru_host_log("Engine: warmed up in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        } catch {
            oscuru_host_log("Engine: could not warm up: \(error)")
        }
    }

    /// `dng` (a shot) with its BaselineExposure set so the engine opens it as bright as the viewfinder
    /// showed it: `shown`, the viewfinder's median luma (0 to 1, as encoded; a median, since a phone's
    /// viewfinder draws a bright screen or sky in the frame its own way). Phones' RAW frames sit stops
    /// below what they show, by a gap no curve of mean light predicts (the engine's tone depends on
    /// the scene), so the engine's own small render is measured and the exposure found by secant steps.
    public func matchingBrightness(of dng: Data, to shown: Double) -> Data {
        guard shown > 0.02, shown < 0.98 else { return dng }
        let started = Date()
        let file = FileManager.default.temporaryDirectory.appending(path: "oscuru-match-\(UUID().uuidString).dng")
        do {
            try dng.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let id = "match-\(UUID().uuidString)"
            let info = try open(id: id, url: file)
            defer { close(id: id) }
            var renders = 0
            func level(_ ev: Double) throws -> Double {
                var state = EditingState(defaults: info.defaults)
                try state.set(["Exposure2012": .number(ev)])
                let bitmap = try render(id: id, state: state, defaults: info.defaults, maxEdge: 256)
                renders += 1
                // The median luma, as the viewfinder's is measured.
                return bitmap.pixels.withUnsafeBytes { raw -> Double in
                    let p = raw.bindMemory(to: UInt8.self)
                    var histogram = [Int](repeating: 0, count: 256)
                    var i = 0
                    while i + 3 < p.count {
                        let luma = 0.299 * Double(p[i]) + 0.587 * Double(p[i + 1]) + 0.114 * Double(p[i + 2])
                        histogram[min(255, Int(luma.rounded()))] += 1
                        i += 4
                    }
                    let count = p.count / 4
                    var below = 0
                    let median = (0..<256).first { below += histogram[$0]; return below * 2 >= count } ?? 0
                    return Double(median) / 255
                }
            }
            let target = log(shown)
            var (e0, f0) = (0.0, log(max(try level(0), 1e-4)) - target)
            var e1 = e0, f1 = f0
            if abs(f0) > 0.03 {
                // An encoded mean moves about 0.45 stops per stop of light in the mid-tones.
                e1 = min(max(-f0 / log(2) / 0.45, -4), 4)
                f1 = log(max(try level(e1), 1e-4)) - target
                while abs(f1) > 0.03, renders < 6, f1 != f0 {
                    let e2 = min(max(e1 - f1 * (e1 - e0) / (f1 - f0), -5), 5)
                    (e0, f0) = (e1, f1)
                    e1 = e2
                    f1 = log(max(try level(e1), 1e-4)) - target
                }
            }
            oscuru_host_log("Camera: matched the viewfinder's \(String(format: "%.3f", shown)) with \(String(format: "%+.2f", e1)) EV more (off by \(String(format: "%.3f", f1)) in log), \(renders) renders in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            guard abs(e1) > 0.02 else { return dng }
            return DNGBaseline.adding(e1, to: dng) ?? dng
        } catch {
            oscuru_host_log("Camera: could not match the viewfinder: \(error)")
            return dng
        }
    }

    private static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2", "pef", "srw", "3fr", "erf", "mos", "mrw", "x3f", "iiq", "gpr", "raw",
    ]

    public func open(id: String, url: URL) throws -> PhotoInfo {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let photo: Photo
        if let source = try? RawSource(data: data) {
            photo = Self.raw(source, url: url)
        } else if !Self.rawExtensions.contains(url.pathExtension.lowercased()), let picture = try Self.picture(url) {
            photo = picture
        } else {
            throw CannotOpen(description: "\(url.lastPathComponent) is not a photo Oscuru reads on Android yet")
        }
        lock.withLock { photos[id] = photo }
        return photo.info
    }

    private static func raw(_ source: RawSource, url: URL) -> Photo {
        let facts = source.facts
        var info = PhotoInfo(
            fileName: url.lastPathComponent, typeIdentifier: "com.adobe.raw-image", isRaw: true, width: source.width, height: source.height,
            defaults: facts.photoDefaults)
        info.make = facts.make
        info.model = facts.model
        info.lens = facts.capture.lensModel
        info.iso = facts.capture.iso
        info.exposureTime = facts.capture.exposureTime
        info.aperture = facts.capture.fNumber
        info.focalLength = facts.capture.focalLength
        info.focalLength35mm = facts.capture.focalLength35mm
        info.dateTaken = facts.capture.dateTimeOriginal
        return Photo(info: info, facts: facts, developments: KeptDevelopments(source))
    }

    /// A picture Android decodes: upright, in extended linear sRGB half floats, kept whole while open.
    private static func picture(_ url: URL) throws -> Photo? {
        var width: Int32 = 0
        var height: Int32 = 0
        guard let decoded = oscuru_host_decode(url.path, &width, &height), width > 0, height > 0 else { return nil }
        let pixels = Data(bytesNoCopy: decoded, count: Int(width) * Int(height) * 8, deallocator: .free)
        let w = Int(width), h = Int(height)
        let source = RasterSource(width: w, height: h, orientation: 1) { _, _ in
            RasterSource.Raster(width: w, height: h) { region, buffer in
                pixels.withUnsafeBytes { all in
                    for row in 0..<region.height {
                        let from = ((region.y + row) * w + region.x) * 8
                        buffer.baseAddress!.advanced(by: row * region.width * 8).copyMemory(from: all.baseAddress!.advanced(by: from), byteCount: region.width * 8)
                    }
                }
            }
        }
        let types = ["heic": "public.heic", "heif": "public.heif", "png": "public.png", "webp": "org.webmproject.webp"]
        let info = PhotoInfo(fileName: url.lastPathComponent, typeIdentifier: types[url.pathExtension.lowercased()] ?? "public.jpeg", isRaw: false, width: w, height: h)
        return Photo(info: info, facts: nil, developments: KeptDevelopments(source))
    }

    public func close(id: String) {
        _ = lock.withLock { photos.removeValue(forKey: id) }
    }

    public func with<T>(_ url: URL, _ work: (String, PhotoInfo) throws -> T) throws -> T {
        let id = "with-\(UUID().uuidString)"
        let started = Date()
        do {
            let info = try open(id: id, url: url)
            defer { close(id: id) }
            let result = try work(id, info)
            oscuru_host_log("Engine: \(url.lastPathComponent) \(info.width)×\(info.height) opened and drawn in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            return result
        } catch {
            // Logcat is all a phone test has to go on.
            oscuru_host_log("Engine: \(url.lastPathComponent) could not be opened: \(error)")
            throw error
        }
    }

    private func photo(_ id: String) throws -> Photo {
        guard let photo = lock.withLock({ photos[id] }) else { throw CannotOpen(description: "photo \(id) is not open") }
        return photo
    }

    private func plan(_ photo: Photo, _ state: EditingState, _ defaults: PhotoDefaults) -> RenderPlan {
        RenderPlan(
            state: state, defaults: defaults, aspect: Double(photo.info.width) / Double(photo.info.height), camera: photo.facts?.make,
            orientation: photo.facts.map { (1...8).contains($0.orientation) ? $0.orientation : 1 } ?? 1, output: RenderPlan.Output(space: .sRGB),
            rawFacts: photo.facts, focalLength35mm: photo.info.focalLength35mm)
    }

    /// What the finder finds in the photo, for the masks of a render of `state`: the subject, people
    /// and sky in the photo as opened (uncropped and unturned, at most 1024 pixels on its long
    /// edge), tapped objects in it as opened and framed as `state` frames it. Called inside `drawing`.
    private func mattes(_ photo: Photo, _ state: EditingState, _ defaults: PhotoDefaults) -> PhotoMattes {
        guard let finder else { return PhotoMattes() }
        return photo.findings.mattes(
            finder: finder, framing: "\(state.crop)",
            analysis: { [unowned self] in
                var opened = EditingState(defaults: photo.info.defaults)
                opened.crop = Crop()
                var plan = self.plan(photo, opened, photo.info.defaults)
                plan.stages.removeAll {
                    if case .geometry = $0 { return true }
                    return false
                }
                return try? self.renderer().picture(plan, source: photo.developments, maxEdge: 1024)
            },
            framed: { [unowned self] in
                var opened = EditingState(defaults: defaults)
                opened.crop = state.crop
                return try? self.renderer().picture(self.plan(photo, opened, defaults), source: photo.developments, maxEdge: 1024)
            })
    }

    /// The photo with `state`, at most `maxEdge` on its long side, `region` of it or all of it.
    public func render(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: ScriptRegion? = nil) throws -> Bitmap {
        let photo = try photo(id)
        let plan = plan(photo, state, defaults)
        let shown = region.map { OscuruGPU.FrameRegion(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
        let picture = try drawing.withLock {
            try renderer().picture(plan, source: photo.developments, maxEdge: maxEdge, region: shown, mattes: mattes(photo, state, defaults))
        }
        return Bitmap(pixels: picture.pixels, width: picture.width, height: picture.height)
    }

    public func picture(id: String, state: EditingState, defaults: PhotoDefaults, edge: Double) throws -> Picture {
        let bitmap = try render(id: id, state: state, defaults: defaults, maxEdge: edge)
        return Picture(width: bitmap.width, height: bitmap.height, image: bitmap)
    }

    public func jpeg(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: ScriptRegion?, quality: Double) throws -> Data {
        try AndroidEngine.jpeg(render(id: id, state: state, defaults: defaults, maxEdge: maxEdge, region: region), quality: quality)
    }

    /// Encodes where the host has no encoder (the Linux check): the bytes only need to be kept.
    nonisolated(unsafe) public static var fallbackEncoder: ((Bitmap) -> Data)?

    /// Android's own JPEG encoder, through the host.
    static func jpeg(_ bitmap: Bitmap, quality: Double) throws -> Data {
        if let fallbackEncoder { return fallbackEncoder(bitmap) }
        var length = 0
        let encoded = bitmap.pixels.withUnsafeBytes { bytes in
            oscuru_host_jpeg(bytes.bindMemory(to: UInt8.self).baseAddress, Int32(bitmap.width), Int32(bitmap.height), Int32(quality * 100), &length)
        }
        guard let encoded else { throw CannotOpen(description: "no JPEG encoder on this host") }
        defer { free(encoded) }
        return Data(bytes: encoded, count: length)
    }

    public func bitmap(id: String, state: EditingState, defaults: PhotoDefaults) throws -> (pixels: Data, width: Int, height: Int) {
        let bitmap = try render(id: id, state: state, defaults: defaults, maxEdge: 256)
        return (bitmap.pixels, bitmap.width, bitmap.height)
    }

    public func maskPreview(id: String, state: EditingState, defaults: PhotoDefaults, mask: Mask, maxEdge: Double, region: ScriptRegion?) throws -> (
        jpeg: Data, coverage: Double
    ) {
        let photo = try photo(id)
        var plan = plan(photo, state, defaults)
        plan.masks.append(RenderPlan.MaskPlan(mask: mask))
        let shown = region.map { OscuruGPU.FrameRegion(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
        let picture = try drawing.withLock {
            try renderer().picture(
                plan, source: photo.developments, maxEdge: maxEdge, region: shown, mattes: mattes(photo, state, defaults), showing: plan.masks.count - 1)
        }
        let jpeg = try AndroidEngine.jpeg(Bitmap(pixels: picture.pixels, width: picture.width, height: picture.height), quality: 0.85)
        return (jpeg, picture.coverage ?? 0)
    }

    public func depth(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: ScriptRegion?) throws -> Data? { nil }

    public func frameReports(id: String, state: EditingState) throws -> [Int: FrameReport]? { nil }

    public func export(id: String, state: EditingState, defaults: PhotoDefaults, to url: URL) throws {
        try jpeg(id: id, state: state, defaults: defaults, maxEdge: 0, region: nil, quality: 0.92).write(to: url)
    }

    public func letGo() {
        drawing.withLock {
            made?.letGo()
            for photo in lock.withLock({ Array(photos.values) }) { photo.findings.forgetPictures() }
        }
        finder?.letGo()
    }
}

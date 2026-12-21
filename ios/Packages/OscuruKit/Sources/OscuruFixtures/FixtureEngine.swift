import Foundation
import OscuruCore
import OscuruFlow

/// An engine that knows photos by their files' names and sizes, and draws nothing: every picture is
/// the same small JPEG, and the settings it was asked for are kept beside it. Journeys test the
/// application's flow with it (what is opened, saved, exported and closed); the real engine is
/// tested on its own, against the reference renderer.
///
/// An empty file, or one named `*.unreadable.*`, cannot be opened.
public final class FixtureEngine: PhotoEngine, @unchecked Sendable {
    /// A picture as this engine makes it: the settings it shows.
    public final class Drawing: @unchecked Sendable {
        public let state: EditingState
        init(state: EditingState) { self.state = state }
    }

    public struct Unreadable: Error, CustomStringConvertible {
        public let file: String
        public var description: String { "\(file) is not a photo" }
    }

    private let lock = NSLock()
    private var photos: [String: PhotoInfo] = [:]
    private var exported: [URL] = []
    private var openCount = 0

    public init() {}

    /// The photos open now, by id.
    public var openIDs: Set<String> { lock.withLock { Set(photos.keys) } }
    /// How many times a file has been opened.
    public var opened: Int { lock.withLock { openCount } }
    /// Every file developed by `export`.
    public var exports: [URL] { lock.withLock { exported } }

    static let rawExtensions: Set<String> = ["dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw", "3fr", "iiq"]

    /// A 1×1 JPEG.
    public static let jpeg = Data(
        base64Encoded:
            "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA="
    )!

    public static func info(of url: URL) throws -> PhotoInfo {
        let name = url.lastPathComponent
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > 0, !name.lowercased().contains(".unreadable") else { throw Unreadable(file: name) }
        let isRaw = rawExtensions.contains(url.pathExtension.lowercased())
        return PhotoInfo(
            fileName: name, typeIdentifier: isRaw ? "com.adobe.raw-image" : "public.jpeg", isRaw: isRaw, width: isRaw ? 4032 : 1200, height: isRaw ? 3024 : 800)
    }

    public func open(id: String, url: URL) throws -> PhotoInfo {
        let info = try Self.info(of: url)
        lock.withLock {
            photos[id] = info
            openCount += 1
        }
        return info
    }

    public func close(id: String) {
        _ = lock.withLock { photos.removeValue(forKey: id) }
    }

    public func with<T>(_ url: URL, _ work: (String, PhotoInfo) throws -> T) throws -> T {
        let id = "with-\(UUID().uuidString)"
        let info = try open(id: id, url: url)
        defer { close(id: id) }
        return try work(id, info)
    }

    private func info(_ id: String) throws -> PhotoInfo {
        guard let info = lock.withLock({ photos[id] }) else { throw Unreadable(file: id) }
        return info
    }

    public func picture(id: String, state: EditingState, defaults: PhotoDefaults, edge: Double) throws -> Picture {
        let info = try info(id)
        let scale = edge / Double(max(info.width, info.height))
        return Picture(width: Int(Double(info.width) * scale), height: Int(Double(info.height) * scale), image: Drawing(state: state))
    }

    public func jpeg(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: FrameRegion?, quality: Double) throws -> Data {
        _ = try info(id)
        return Self.jpeg
    }

    public func bitmap(id: String, state: EditingState, defaults: PhotoDefaults) throws -> (pixels: Data, width: Int, height: Int) {
        _ = try info(id)
        // A grey ramp, brighter with exposure: something for statistics to measure.
        let gain = pow(2, state.develop["Exposure2012"])
        var pixels = Data(count: 16 * 16 * 4)
        for y in 0..<16 {
            for x in 0..<16 {
                let value = UInt8(max(0, min(255, Double(x * 16 + 8) * gain)))
                let index = (y * 16 + x) * 4
                pixels[index] = value
                pixels[index + 1] = value
                pixels[index + 2] = value
                pixels[index + 3] = 255
            }
        }
        return (pixels, 16, 16)
    }

    public func maskPreview(
        id: String, state: EditingState, defaults: PhotoDefaults, mask: Mask, maxEdge: Double, region: FrameRegion?
    ) throws -> (jpeg: Data, coverage: Double) {
        _ = try info(id)
        return (Self.jpeg, 0.25)
    }

    public func depth(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: FrameRegion?) throws -> Data? { nil }

    public func frameReports(id: String, state: EditingState) throws -> [Int: FrameReport]? { nil }

    public func export(id: String, state: EditingState, defaults: PhotoDefaults, to url: URL) throws {
        _ = try info(id)
        try Self.jpeg.write(to: url)
        lock.withLock { exported.append(url) }
    }

    public func letGo() {}
}

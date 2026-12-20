import Foundation
import OscuruCore

/// An engine that keeps the photos opened last open a while after they are closed, so a photo
/// opened again (back on Home and tapped again, the shot just added to the library and then
/// tapped) is not read and developed from scratch: the engine's own photo, with what it developed
/// and found in it, is used again. Any engine, on any phone; what each keeps is its own business.
///
/// A photo is used again only once nothing has it open, so two openings never share one (an
/// engine draws one thing at a time per photo, and a second opening exists to draw meanwhile). A
/// file changed since it was opened (same path, other size or date) is opened afresh. At most
/// `idle` photos are kept closed-but-open; `letGo` closes them all.
public final class KeepingEngine: PhotoEngine, @unchecked Sendable {
    public let engine: any PhotoEngine
    /// How many photos nobody has open are kept.
    public let idle: Int

    /// A photo open in `engine`: the file it is, what it is, and how many openings use it now.
    private struct Kept {
        let file: FileKey
        let info: PhotoInfo
        var users: Int
    }

    /// The file a photo was opened from, as it was then.
    private struct FileKey: Equatable {
        let path: String
        let size: Int
        let modified: Date?

        init(_ url: URL) {
            let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            path = url.standardizedFileURL.path
            size = values?.fileSize ?? -1
            modified = values?.contentModificationDate
        }
    }

    private let lock = NSLock()
    /// The engine's photos, by the engine's id.
    private var kept: [String: Kept] = [:]
    /// Each opening's id, to its photo's id in `engine`.
    private var openings: [String: String] = [:]
    /// Photos nobody has open, the one closed last at the end.
    private var waiting: [String] = []

    public init(_ engine: any PhotoEngine, idle: Int = 2) {
        self.engine = engine
        self.idle = idle
    }

    public func open(id: String, url: URL) throws -> PhotoInfo {
        let file = FileKey(url)
        let (reused, stale) = lock.withLock { () -> ((String, PhotoInfo)?, [String]) in
            // A kept photo of a file that has changed since is of no use any more.
            let stale = waiting.filter { kept[$0]?.file.path == file.path && kept[$0]?.file != file }
            for inner in stale { drop(inner) }
            guard let inner = waiting.last(where: { kept[$0]?.file == file }), let found = kept[inner] else { return (nil, stale) }
            waiting.removeAll { $0 == inner }
            kept[inner]?.users = 1
            openings[id] = inner
            return ((inner, found.info), stale)
        }
        for inner in stale { engine.close(id: inner) }
        if let (_, info) = reused { return info }
        let inner = "kept-\(UUID().uuidString)"
        let info = try engine.open(id: inner, url: url)
        lock.withLock {
            kept[inner] = Kept(file: file, info: info, users: 1)
            openings[id] = inner
        }
        return info
    }

    public func close(id: String) {
        let evicted = lock.withLock { () -> [String] in
            guard let inner = openings.removeValue(forKey: id), var photo = kept[inner] else { return [] }
            photo.users -= 1
            kept[inner] = photo
            guard photo.users <= 0 else { return [] }
            // A file deleted meanwhile is not opened again.
            guard FileManager.default.fileExists(atPath: photo.file.path) else {
                drop(inner)
                return [inner]
            }
            waiting.append(inner)
            let over = max(0, waiting.count - idle)
            let evicted = Array(waiting.prefix(over))
            for inner in evicted { drop(inner) }
            return evicted
        }
        for inner in evicted { engine.close(id: inner) }
    }

    /// Called holding `lock`.
    private func drop(_ inner: String) {
        kept[inner] = nil
        waiting.removeAll { $0 == inner }
    }

    public func with<T>(_ url: URL, _ work: (String, PhotoInfo) throws -> T) throws -> T {
        let id = "with-\(UUID().uuidString)"
        let info = try open(id: id, url: url)
        defer { close(id: id) }
        return try work(id, info)
    }

    /// How many openings are open now (photos kept for later not counted).
    public var inUse: Int { lock.withLock { openings.count } }

    /// Closes what is kept of the file at `url`, once it is deleted.
    public func forget(_ url: URL) {
        let path = url.standardizedFileURL.path
        let closing = lock.withLock { () -> [String] in
            let closing = waiting.filter { kept[$0]?.file.path == path }
            for inner in closing { drop(inner) }
            return closing
        }
        for inner in closing { engine.close(id: inner) }
    }

    private func inner(_ id: String) -> String { lock.withLock { openings[id] } ?? id }

    public func picture(id: String, state: EditingState, defaults: PhotoDefaults, edge: Double) throws -> Picture {
        try engine.picture(id: inner(id), state: state, defaults: defaults, edge: edge)
    }

    public func jpeg(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: FrameRegion?, quality: Double) throws -> Data {
        try engine.jpeg(id: inner(id), state: state, defaults: defaults, maxEdge: maxEdge, region: region, quality: quality)
    }

    public func bitmap(id: String, state: EditingState, defaults: PhotoDefaults) throws -> (pixels: Data, width: Int, height: Int) {
        try engine.bitmap(id: inner(id), state: state, defaults: defaults)
    }

    public func maskPreview(id: String, state: EditingState, defaults: PhotoDefaults, mask: Mask, maxEdge: Double, region: FrameRegion?) throws -> (
        jpeg: Data, coverage: Double
    ) {
        try engine.maskPreview(id: inner(id), state: state, defaults: defaults, mask: mask, maxEdge: maxEdge, region: region)
    }

    public func depth(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: FrameRegion?) throws -> Data? {
        try engine.depth(id: inner(id), state: state, defaults: defaults, maxEdge: maxEdge, region: region)
    }

    public func frameReports(id: String, state: EditingState) throws -> [Int: FrameReport]? {
        try engine.frameReports(id: inner(id), state: state)
    }

    public func export(id: String, state: EditingState, defaults: PhotoDefaults, to url: URL) throws {
        try engine.export(id: inner(id), state: state, defaults: defaults, to: url)
    }

    /// Closes the photos nobody has open, and lets the engine let go of the rest of what it keeps.
    public func letGo() {
        let closing = lock.withLock { () -> [String] in
            let closing = waiting
            for inner in closing { drop(inner) }
            return closing
        }
        for inner in closing { engine.close(id: inner) }
        engine.letGo()
    }
}

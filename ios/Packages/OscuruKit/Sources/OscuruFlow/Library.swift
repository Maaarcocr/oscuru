import Foundation
import Observation
import OscuruCore

/// A photo kept in the app. Its folder in the documents directory holds:
///
///     original.<ext>   a copy of the imported file, never written again
///     doc.json         this record: what the engine reported, and a copy of the photo's settings now
///     thumb.jpg        the library thumbnail
///     conversation/    the thread with the assistant: transcript.jsonl and the pictures it was sent
public struct PhotoDocument: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var addedAt: Date
    public var originalFile: String
    public var info: PhotoInfo
    /// The photo's settings now: a copy of what its conversation last recorded, kept here so the
    /// library can show and export photos without opening their conversations.
    public var state: EditingState
    /// Changes when the thumbnail is redrawn, so views showing it reload.
    public var thumbnailStamp = 0
}

extension PhotoDocument {
    /// The photo's name, usable as a file name (without an extension).
    public var fileName: String {
        let name = (name as NSString).deletingPathExtension
            .replacingOccurrences(of: ":", with: ".")
            .replacingOccurrences(of: "/", with: "-")
        return name.isEmpty ? "Oscuru" : name
    }

    /// When the photo was taken, from its capture details (the camera's local time); when it has
    /// none, when it was added. The library is ordered and split into days by it, as in Photos.
    @MainActor public var takenAt: Date {
        guard let text = info.dateTaken else { return addedAt }
        if let known = PhotoDocument.captureTimes[text] { return known ?? addedAt }
        let parsed = PhotoDocument.captureTime.date(from: text)
        PhotoDocument.captureTimes[text] = parsed
        return parsed ?? addedAt
    }

    /// Newest first: by when taken, then by when added.
    @MainActor public func isBefore(_ other: PhotoDocument) -> Bool {
        (takenAt, addedAt) > (other.takenAt, other.addedAt)
    }

    /// Capture times read so far, so sorting and drawing the grid parse each once.
    @MainActor private static var captureTimes: [String: Date?] = [:]

    /// EXIF's DateTimeOriginal, e.g. "2026:11:24 17:05:31".
    private static let captureTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()
}

@MainActor
@Observable
public final class Library {
    public private(set) var photos: [PhotoDocument] = []
    private let root: URL
    private let engine: any PhotoEngine
    /// Photos just added whose development as they open is still being made (`create`).
    private var developing: [String: Task<Void, Never>] = [:]

    public init(root: URL, engine: any PhotoEngine) {
        self.root = root
        self.engine = engine
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        load()
    }

    public func folder(_ id: String) -> URL { root.appending(path: id, directoryHint: .isDirectory) }
    public func originalURL(_ document: PhotoDocument) -> URL { folder(document.id).appending(path: document.originalFile) }
    public func thumbnailURL(_ id: String) -> URL { folder(id).appending(path: "thumb.jpg") }
    public func document(_ id: String) -> PhotoDocument? { photos.first { $0.id == id } }

    private func load() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        photos = folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appending(path: "doc.json")) else { return nil }
            return try? decoder.decode(PhotoDocument.self, from: data)
        }.sorted { $0.isBefore($1) }
    }

    private func write(_ document: PhotoDocument) {
        guard let data = try? JSONEncoder().encode(document) else { return }
        try? data.store(to: folder(document.id).appending(path: "doc.json"), atomically: true)
        if let index = photos.firstIndex(where: { $0.id == document.id }) {
            photos[index] = document
        } else {
            photos.insert(document, at: photos.firstIndex { document.isBefore($0) } ?? photos.count)
        }
    }

    /// Copies a picked file (or a shot) into the library and opens it once to learn what it is.
    /// `name` is the file's own; without one (a shot, or a photo from Photos, whose files the system
    /// names with a random identifier) the photo is named for when it was taken.
    /// `framing` is the crop a camera zoomed between lenses framed it with; `shot`, the RAW frames
    /// the camera merged into the file, when it took more than one: they are kept beside it
    /// (`FrameSet`), so that the assistant can merge them another way.
    public func add(
        from source: URL, name: String? = nil, framing: Crop? = nil, viewfinder: Double? = nil, shot: (set: FrameSet, frames: [Data])? = nil,
        opening: Bool = false
    ) async throws -> PhotoDocument {
        try await add(fileExtension: source.pathExtension, name: name, framing: framing, viewfinder: viewfinder, shot: shot, opening: opening) {
            try FileManager.default.copyItem(at: source, to: $0)
        }
    }

    /// `add(from:)` for a file in memory (a shot): written once, straight into the photo's folder,
    /// off the main thread.
    public func add(
        _ contents: Data, fileExtension: String, framing: Crop? = nil, viewfinder: Double? = nil, shot: (set: FrameSet, frames: [Data])? = nil,
        opening: Bool = false
    ) async throws -> PhotoDocument {
        try await add(fileExtension: fileExtension, framing: framing, viewfinder: viewfinder, shot: shot, opening: opening) {
            try contents.store(to: $0)
        }
    }

    private func add(
        fileExtension: String, name: String? = nil, framing: Crop?, viewfinder: Double?, shot: (set: FrameSet, frames: [Data])?, opening: Bool,
        put: @escaping @Sendable (URL) throws -> Void
    ) async throws -> PhotoDocument {
        let originalFile = "original.\(fileExtension.isEmpty ? "img" : fileExtension.lowercased())"
        let set = shot?.set
        let frames = shot?.frames ?? []
        return try await create(name: name, framing: framing, viewfinder: viewfinder, frames: set?.frames.count, opening: opening) { folder in
            try put(folder.appending(path: originalFile))
            if let set {
                let kept = folder.appending(path: FrameSet.folder, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
                for (index, frame) in frames.enumerated() { try frame.store(to: kept.appending(path: FrameSet.fileName(of: index + 1))) }
                try JSONEncoder().encode(set).store(to: kept.appending(path: FrameSet.manifest), atomically: true)
            }
            return originalFile
        }
    }

    /// The one way a photo comes into the library: `fill` puts its original (and anything beside it)
    /// into a new folder and returns the original's name; the photo is opened once to learn what it
    /// is and draw its thumbnail, untouched. A camera's `framing` is kept in its record and is where
    /// its settings start; its `frames` too. So is how much brighter than its file the camera's
    /// `viewfinder` showed a RAW shot (`ViewfinderMatch`), found on the photo as opened here.
    /// A photo likely `opening` next (a shot, a single photo added) is then developed as its
    /// conversation shows it, after its thumbnail is drawn (a shot's thumbnail is what says it is
    /// in, and a dark shot's development for the screen takes the Pixel 10 Pro most of a second);
    /// opened, it is drawn at once (`KeepingEngine` keeps it open; an opening waits for it,
    /// `developed`).
    private func create(
        name: String?, framing: Crop? = nil, viewfinder: Double? = nil, frames: Int? = nil, opening: Bool = false,
        fill: @escaping @Sendable (URL) throws -> String
    ) async throws -> PhotoDocument {
        let id = UUID().uuidString
        let folder = folder(id)
        let engine = engine
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let (originalFile, info, start, thumbnail) = try await Rendering.run(for: id) {
                let writing = Date()
                let originalFile = try fill(folder)
                Library.note?("Library: wrote the original in \(Int(Date().timeIntervalSince(writing) * 1000)) ms")
                return try engine.with(folder.appending(path: originalFile)) { session, opened in
                    var info = opened
                    if let framing { info.defaults.framing = framing }
                    info.frames = frames
                    if let viewfinder, info.isRaw {
                        let started = Date()
                        if let (stops, renders) = ViewfinderMatch.stops(engine: engine, id: session, defaults: info.defaults, shown: viewfinder) {
                            if stops != 0 { info.defaults.baselineExposure = stops }
                            Library.note?(
                                "Camera: matched the viewfinder's \(String(format: "%.3f", viewfinder)) with \(String(format: "%+.2f", stops)) EV more, \(renders) renders in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                        }
                    }
                    let start = EditingState(defaults: info.defaults)
                    let jpeg = try engine.jpeg(id: session, state: start, defaults: info.defaults, maxEdge: PhotoRenderer.thumbnailEdge, region: nil, quality: 0.8)
                    return (originalFile, info, start, jpeg)
                }
            }
            try thumbnail.store(to: thumbnailURL(id), atomically: true)
            var document = PhotoDocument(id: id, name: name ?? "", addedAt: Date(), originalFile: originalFile, info: info, state: start)
            if name == nil {
                // Named for when it was taken, as "1 Dec at 12:33"; the extension keeps a time like
                // "15.04" whole in titles.
                let taken = document.takenAt.formatted(.dateTime.day().month(.abbreviated).hour().minute())
                document.name = "\(taken).\((originalFile as NSString).pathExtension)"
            }
            document.info.fileName = document.name
            write(document)
            if opening {
                let url = folder.appending(path: originalFile), defaults = info.defaults
                developing[id] = Task {
                    // The screen draws the new thumbnail first: begun at once, the development's
                    // work on the graphics processor held the thumbnail back 60-100 ms on the Pixel
                    // 10 Pro.
                    try? await Task.sleep(for: Library.thumbnailFirst)
                    _ = try? await Rendering.run(for: id) {
                        try engine.with(url) { session, _ in _ = try engine.picture(id: session, state: start, defaults: defaults, edge: PhotoRenderer.cardEdge) }
                    }
                    self.developing[id] = nil
                }
            }
            return document
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Waits for the development a photo just added is getting for its opening, if any: opened
    /// meanwhile, the photo would be opened and developed a second time beside it.
    public func developed(_ id: String) async {
        await developing[id]?.value
    }

    /// How long a new photo's development for its opening waits for its thumbnail to be drawn.
    nonisolated static let thumbnailFirst = Duration.milliseconds(120)

    /// Where the host keeps notes for the developer (Android: logcat); any thread.
    nonisolated(unsafe) public static var note: (@Sendable (String) -> Void)?

    /// Keeps the photo's settings after a change.
    public func save(id: String, state: EditingState) {
        guard var document = document(id), document.state != state else { return }
        document.state = state
        write(document)
    }

    public func saveThumbnail(id: String, jpeg: Data) {
        guard var document = document(id) else { return }
        try? jpeg.store(to: thumbnailURL(id), atomically: true)
        document.thumbnailStamp += 1
        write(document)
    }

    /// Where the photo's conversation with the assistant is kept (see `Transcript`).
    public func conversationFolder(_ id: String) -> URL { folder(id).appending(path: "conversation", directoryHint: .isDirectory) }

    public func delete(id: String) {
        try? FileManager.default.removeItem(at: folder(id))
        photos.removeAll { $0.id == id }
    }

    // MARK: Kept frames

    /// The frames kept beside the photos (see `FrameSet`): each one's file.
    private nonisolated static func keptFrames(in root: URL) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.flatMap { folder -> [URL] in
            let kept = folder.appending(path: FrameSet.folder, directoryHint: .isDirectory)
            return ((try? FileManager.default.contentsOfDirectory(at: kept, includingPropertiesForKeys: [.fileSizeKey])) ?? []).filter { $0.pathExtension == "dng" }
        }
    }

    /// How much room the kept frames take, in bytes.
    public func keptFramesSize() async -> Int64 {
        let root = root
        return await Task.detached {
            Library.keptFrames(in: root).reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }.value
    }

    /// Lets go of every photo's kept frames. Each photo stays as it is merged now (the merges already
    /// made are kept); its frames can no longer be merged another way.
    public func discardKeptFrames() async {
        let root = root
        await Task.detached {
            for frame in Library.keptFrames(in: root) {
                let manifest = frame.deletingLastPathComponent().appending(path: FrameSet.manifest)
                if let data = try? Data(contentsOf: manifest), var set = try? JSONDecoder().decode(FrameSet.self, from: data), set.kept {
                    set.kept = false
                    try? JSONEncoder().encode(set).store(to: manifest, atomically: true)
                }
                try? FileManager.default.removeItem(at: frame)
            }
        }.value
    }
}

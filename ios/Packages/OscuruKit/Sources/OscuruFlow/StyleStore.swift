import Foundation
import OscuruCore

/// The person's styles on disk, each with the small picture that stands for it in the app.
/// Scripts reach this from their own thread while the screen reads it from the main one, so every
/// access goes through a lock.
public final class StyleStore: @unchecked Sendable {
    private let lock = NSLock()
    private var collection = StyleCollection()
    /// How many times each style has been saved again since the app started.
    private var revisions: [String: Int] = [:]
    /// The list's file; it keeps the name it was first saved under.
    private let file: URL?
    /// Called (on any thread) after the styles change.
    public var onChange: (@Sendable () -> Void)?

    public init(file: URL?) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(StyleCollection.self, from: data) {
            collection = saved
        }
    }

    public var styles: [Style] {
        lock.lock()
        defer { lock.unlock() }
        return collection.styles
    }

    public func named(_ name: String) -> Style? {
        lock.lock()
        defer { lock.unlock() }
        return collection.named(name)
    }

    /// How many changes there have been, and the latest one on disk: writes land in order, and one
    /// overtaken by a later change is not written (the later one holds it).
    private var revision = 0
    private var written = 0
    private let writing = NSLock()

    /// Makes a change and writes the list. When the list cannot be written, the change is undone
    /// (unless a later one has been made since) and `saved` is false: what is shown is what is kept.
    private func change<T>(_ work: (inout StyleCollection) -> T) -> (result: T, saved: Bool) {
        lock.lock()
        let before = collection
        let result = work(&collection)
        revision += 1
        let snapshot = collection
        let number = revision
        lock.unlock()
        var saved = true
        if let file {
            writing.withLock {
                guard number > written else { return }
                do {
                    try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
                    written = number
                } catch {
                    saved = false
                }
            }
        }
        if !saved { lock.withLock { if revision == number { collection = before } } }
        onChange?()
        return (result, saved)
    }

    /// Saves a style under a name, replacing one of the same name, with a picture to show it by.
    /// Nil when the name is empty or the list could not be written.
    @discardableResult
    public func save(name: String, look: Look, picture: Data?) -> Style? {
        let (saved, written) = change { collection -> Style? in
            guard let saved = collection.save(name: name, look: look, id: UUID().uuidString, now: Date()) else { return nil }
            // A style saved again under its name keeps its id: pictures of it are made again.
            revisions[saved.id, default: 0] += 1
            if let picture, let url = pictureURL(saved.id) {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? picture.write(to: url, options: .atomic)
            }
            return saved
        }
        return written ? saved : nil
    }

    /// Changes whenever the style does: for views to know when to draw its pictures again.
    public func version(of id: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        return "\(id) \(revisions[id, default: 0])"
    }

    public func pictureURL(_ id: String) -> URL? {
        file?.deletingLastPathComponent().appending(path: "styles", directoryHint: .isDirectory).appending(path: "\(id).jpg")
    }

    public func rename(id: String, to name: String) -> Bool {
        let (renamed, saved) = change { $0.rename(id: id, to: name) }
        return renamed && saved
    }

    public func delete(id: String) {
        _ = change { $0.delete(id: id) }
        if let url = pictureURL(id) { try? FileManager.default.removeItem(at: url) }
    }
}

import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import Observation
import OscuruCore
import OscuruEngine
import Photos
import UIKit

/// The app's composition root: the library, the account, the styles and the engine, and the one
/// place photos are opened, exported and deleted.
@MainActor
@Observable
final class AppModel {
    let engine: Engine
    let library: Library
    let account: Account
    let styleStore: StyleStore
    /// The prompts the person keeps to send with a tap.
    let prompts: PromptStore
    /// The styles, mirrored here so views update when a script saves or deletes one.
    private(set) var styles: [Style]
    /// Set in UI tests to play back a prepared conversation instead of calling Oscuru's server.
    private let scriptedModel: ModelClient?

    /// Photos open in an editor: on screen, or closed while the assistant still works on them.
    private var editors: [String: PhotoEditor] = [:]
    /// The photos open now, for diagnostics.
    var openEditors: [PhotoEditor] { Array(editors.values) }
    /// How many screens show each photo.
    private var viewers: [String: Int] = [:]
    /// Each photo's conversation, opened once: a transcript has one writer.
    private var transcripts: [String: Task<Transcript, Error>] = [:]

    /// Whether the app ended last time while on screen: it crashed (or iOS stopped it for memory)
    /// rather than being left. Work it was doing then is not taken up again by itself, since it
    /// may be what made it crash; Continue takes it up.
    let endedOnScreen = UserDefaults.standard.bool(forKey: AppModel.onScreenKey)
    private static let onScreenKey = "app.onScreen"

    /// The app is on screen, or has left it (backgrounded, or about to be closed from the switcher).
    func onScreen(_ shown: Bool) {
        UserDefaults.standard.set(shown, forKey: AppModel.onScreenKey)
    }

    init(
        root: URL, identity: Identity, server: String = OscuruServer.base, transport: @escaping HTTPTransport, stream: HTTPStreamTransport? = nil,
        scriptedModel: ModelClient? = nil
    ) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // The tables of creative profiles brought in with Lightroom presets.
        ProfileLibrary.shared.folder = root.appending(path: "profiles", directoryHint: .isDirectory)
        engine = Engine(models: Bundle.main.url(forResource: "Models", withExtension: nil))
        library = Library(root: root.appending(path: "photos", directoryHint: .isDirectory), engine: engine)
        account = Account(identity: identity, folder: root, base: server, transport: transport, stream: stream, defaults: UITesting.isActive ? nil : .standard)
        styleStore = StyleStore(file: root.appending(path: "styles.json"))
        prompts = PromptStore(defaults: UITesting.isActive ? nil : .standard)
        styles = styleStore.styles
        self.scriptedModel = scriptedModel
        styleStore.onChange = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.styles = self.styleStore.styles
            }
        }
        // iOS does not let an app in the background use the graphics processor: work asked of the
        // engine meanwhile waits until the app is back on screen.
        let engine = engine
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in engine.isInBackground = true }
        // Diagnostics watch the connection and log from launch, not from the first time they are looked at.
        _ = Diagnostics.shared
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in engine.isInBackground = false }
        // Short of memory: every photo lets go of what it keeps only to draw faster.
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in engine.letGo() }
    }

    /// Set when something outside the app asks for its camera (see `CameraLaunch`); the library opens
    /// it and sets this back.
    var cameraRequested = false

    /// A Lightroom preset opened from outside the app (Files, Mail, AirDrop): the library makes a
    /// style of it, in the conversation that makes styles, and sets this back.
    var presetRequested: ImportedPreset?
    /// The name of a file opened from outside the app that is not a preset Oscuru can read.
    var unreadablePreset: String?

    /// Reads a file opened from outside the app as a Lightroom preset.
    func openPreset(_ url: URL) {
        guard PresetImport.fileExtensions.contains(url.pathExtension.lowercased()) else { return }
        defer {
            // iOS hands the app a copy in Documents/Inbox; the style is what is kept.
            if url.deletingLastPathComponent().lastPathComponent == "Inbox" { try? FileManager.default.removeItem(at: url) }
        }
        do {
            presetRequested = try PresetImport.read(from: url)
        } catch {
            unreadablePreset = url.lastPathComponent
        }
    }

    // MARK: Photos

    /// Opens a photo for editing, or the editor it already has (the assistant may still be at
    /// work on it). Work the app was closed during carries on, when `resuming`: when the person
    /// opens the photo, not when something is done to it from the library. The engine keeps the
    /// photo open until it is closed and the assistant is done.
    func open(_ document: PhotoDocument, resuming: Bool = true) async throws -> PhotoEditor {
        viewers[document.id, default: 0] += 1
        if let editor = editors[document.id] { return editor }
        do {
            // A fresh name per opening, so closing an earlier opening of the same photo cannot close this one.
            let id = "\(document.id)-\(UUID().uuidString.prefix(8))"
            let url = library.originalURL(document)
            let engine = engine
            var info = try await Rendering.run(for: id) { try engine.open(id: id, url: url) }
            info.fileName = document.name
            // How the camera framed it lives in the photo's record, not in the file.
            info.defaults.framing = document.info.defaults.framing
            info.frames = document.info.frames
            let transcript = try await openTranscript(for: document, original: EditingState(defaults: info.defaults))
            if let editor = editors[document.id] {
                // Opened twice at once: the first one won.
                Rendering.later(for: id) { engine.close(id: id) }
                return editor
            }
            let renderer = PhotoRenderer(engine: engine, id: id, info: info, styles: styleStore)
            let account = account
            let scripted = scriptedModel
            let (entries, updates) = await transcript.observe()
            let editor = PhotoEditor(
                document: library.document(document.id) ?? document, renderer: renderer, transcript: transcript, entries: entries, updates: updates,
                library: library, account: account
            ) {
                scripted ?? account.client()
            }
            editor.onIdle = { [weak self] in self?.releaseIfUnused(document.id) }
            editors[document.id] = editor
            if resuming, !endedOnScreen { editor.resumeIfInterrupted() }
            return editor
        } catch {
            viewers[document.id, default: 1] -= 1
            throw error
        }
    }

    /// A screen stops showing the photo. The assistant keeps working if it is; the photo closes
    /// once nothing shows it and the assistant is done.
    func close(_ editor: PhotoEditor) {
        let id = editor.document.id
        viewers[id] = max(0, viewers[id, default: 1] - 1)
        releaseIfUnused(id)
    }

    private func releaseIfUnused(_ id: String) {
        guard viewers[id, default: 0] == 0, let editor = editors[id], !editor.isWorking else { return }
        editors[id] = nil
        editor.detach()
        let engine = engine
        let session = editor.renderer.id
        Task {
            await editor.saveThumbnail()
            // In its turn, after any picture of it still waiting: never on the main thread, which
            // would wait for whatever the photo is rendering.
            Rendering.later(for: session) { engine.close(id: session) }
        }
    }

    /// Whether the assistant is working on this photo now.
    func isWorking(on id: String) -> Bool { editors[id]?.isWorking ?? false }

    /// The photo's conversation. A new one starts from the original photo; after that the
    /// conversation is the photo's history. Opened once, however many ask at the same time.
    private func openTranscript(for document: PhotoDocument, original: EditingState) async throws -> Transcript {
        if let opening = transcripts[document.id] { return try await opening.value }
        let folder = library.conversationFolder(document.id)
        let opening = Task { () throws -> Transcript in
            let transcript = try Transcript(folder: folder)
            guard await transcript.isEmpty else { return transcript }
            try await transcript.append(.edit(.init(kind: .original, state: original)))
            return transcript
        }
        transcripts[document.id] = opening
        do {
            return try await opening.value
        } catch {
            transcripts[document.id] = nil
            throw error
        }
    }

    /// Deletes photos, stopping the assistant on them first.
    func delete(_ ids: [String]) {
        for id in ids {
            if let editor = editors[id] {
                editor.onIdle = nil
                editor.stop()
                editor.detach()
                let engine = engine
                let session = editor.renderer.id
                Rendering.later(for: session) { engine.close(id: session) }
                editors[id] = nil
            }
            viewers[id] = nil
            transcripts[id] = nil
            library.delete(id: id)
        }
    }

    /// A photo as it is now, or with `look` in place of its own, `edge` pixels on its long side, as a
    /// JPEG: what a photo pressed on Home shows above its menu, and a style being made shows on the
    /// person's photos. Nil when it cannot be rendered.
    func preview(of id: String, edge: Double = 1200, look: Look? = nil) async -> Data? {
        guard let document = library.document(id) else { return nil }
        let state = document.state
        return try? await render(document) { renderer in
            renderer.jpeg(of: look.map { $0.applied(to: state, defaults: renderer.info.defaults) } ?? state, edge: edge)
        }
    }

    /// Runs `work` with a renderer for a photo: its editor's while it is open, otherwise (or for
    /// work of its `own`) one opened for the occasion.
    private func render<T: Sendable>(_ document: PhotoDocument, own: Bool = false, _ work: @escaping @Sendable (PhotoRenderer) throws -> T) async throws -> T {
        let open = own ? nil : editors[document.id]?.renderer
        let engine = engine
        let styles = styleStore
        let url = library.originalURL(document)
        // In the photo's turn, so a photo closing meanwhile closes after this is done.
        return try await Rendering.run(for: open?.id ?? (own ? "own \(document.id)" : document.id)) {
            if let open { return try work(open) }
            return try PhotoRenderer.with(url, engine: engine, styles: styles, work)
        }
    }

    /// Every photo's conversation with the assistant in one JSON file, for the share sheet: what
    /// was said and done, and how long each step took (`TranscriptExport`). Read from the
    /// transcripts as they are on disk; photos without a conversation are left out.
    func exportConversations() async throws -> URL {
        let photos = library.photos.map { (id: $0.id, name: $0.name, folder: library.conversationFolder($0.id)) }
        let bundle = Bundle.main.infoDictionary ?? [:]
        let app = "\(bundle["CFBundleShortVersionString"] as? String ?? "?") (\(bundle["CFBundleVersion"] as? String ?? "?"))"
        let system = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        var name = utsname()
        uname(&name)
        let device = withUnsafeBytes(of: &name.machine) { bytes in String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self) }
        return try await Task.detached(priority: .userInitiated) {
            let read = photos.compactMap { photo -> TranscriptExport.Photo? in
                let entries = Transcript.entries(in: photo.folder)
                return entries.isEmpty ? nil : TranscriptExport.Photo(id: photo.id, name: photo.name, entries: entries)
            }
            let folder = FileManager.default.temporaryDirectory.appending(path: "Export \(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let day = Date.now.formatted(.iso8601.year().month().day())
            let file = folder.appending(path: "Oscuru conversations \(day).json")
            try TranscriptExport.data(photos: read, app: app, device: device, system: system).write(to: file)
            return file
        }.value
    }

    /// Files for the share sheet, one per photo, in the order given: each developed at full
    /// resolution as a JPEG, or, for `original`, the file as it was taken or added (a RAW stays RAW).
    func export(_ ids: [String], original: Bool) async throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Export \(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var used: Set<String> = []
        var urls: [URL] = []
        for document in ids.compactMap({ library.document($0) }) {
            let source = library.originalURL(document)
            let fileExtension = original ? source.pathExtension : "jpg"
            // Two photos with the same name get " 2", " 3", … rather than replacing each other.
            var name = document.fileName
            var number = 2
            while used.contains("\(name).\(fileExtension)".lowercased()) {
                name = "\(document.fileName) \(number)"
                number += 1
            }
            used.insert("\(name).\(fileExtension)".lowercased())
            let url = folder.appending(path: "\(name).\(fileExtension)")
            if original {
                try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: source, to: url) }.value
            } else {
                let state = document.state
                // On a copy of its own, so the photo's pictures keep coming while it is developed at full size.
                try await render(document, own: true) { try $0.export(state, to: url) }
            }
            urls.append(url)
        }
        return urls
    }

    /// Develops photos as `export` does and adds them to the person's photo library, asking only to
    /// add (never to read it). Each keeps its capture details, so Photos files it under when it was taken.
    func saveToPhotos(_ ids: [String]) async throws {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else { throw PhotosAccessDenied() }
        let urls = try await export(ids, original: false)
        defer { if let folder = urls.first?.deletingLastPathComponent() { try? FileManager.default.removeItem(at: folder) } }
        try await PHPhotoLibrary.shared().performChanges {
            for url in urls {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = url.lastPathComponent
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: options)
            }
        }
    }

    // MARK: Styles

    /// Puts a style on photos, one at a time, each as a step in its own conversation: through the
    /// photo's editor, like every other change.
    func apply(_ style: Style, to ids: [String]) async {
        for document in ids.compactMap({ library.document($0) }) {
            guard let editor = try? await open(document, resuming: false) else { continue }
            await editor.apply(style)
            close(editor)
        }
    }

    // MARK: Making a style

    /// A conversation for making a style, on a working copy of the newest RAW photo (which has the
    /// most latitude; else the newest photo). It opens with the assistant saying how it can help,
    /// and which photo that is and why it is there. Nil without photos.
    ///
    /// From a Lightroom `preset`, the style is made at once, from the preset's settings, saved
    /// under its name and shown on the copy; the assistant is there to check it and make up for
    /// what did not carry over, when asked.
    func makeStyle(from preset: ImportedPreset? = nil) async throws -> StyleSession? {
        guard let source = library.photos.first(where: { $0.info.isRaw }) ?? library.photos.first else { return nil }
        let folder = FileManager.default.temporaryDirectory.appending(path: "Style \(UUID().uuidString)", directoryHint: .isDirectory)
        let welcome: String
        if let preset {
            welcome = String(localized: .styleWelcomePreset(preset.name))
        } else {
            welcome = String(localized: source.info.isRaw ? .styleWelcomeRaw : .styleWelcomePhoto)
        }
        let canvas = try await openCanvas(of: source, in: folder, opening: welcome)
        canvas.intent = "[New style]"
        let session = StyleSession(model: self, canvas: canvas, folder: folder)
        if let preset { await put(preset, on: canvas) }
        return session
    }

    /// Makes a style of a Lightroom preset, in the conversation that makes styles: its settings go
    /// on the working copy and are saved as a style under its name, and the assistant's next
    /// instruction says what did not carry over.
    func put(_ preset: ImportedPreset, on canvas: PhotoEditor) async {
        let style = Style(id: UUID().uuidString, name: preset.name, createdAt: Date(), look: preset.look)
        await canvas.apply(style)
        guard !Task.isCancelled else { return }
        let renderer = canvas.renderer
        let shown = canvas.state
        _ = await Rendering.value(for: renderer.id) { renderer.saveStyle(name: preset.name, look: preset.look, shownOn: shown) }
        canvas.intent = Agent.presetIntent(preset)
    }

    /// A working copy of a photo for the assistant to make a style on: the photo's file opened
    /// afresh, with a conversation of its own in `folder` that starts from the photo as it was taken.
    /// Nothing done to it reaches the photo, which is in the library and this is not.
    func openCanvas(of source: PhotoDocument, in folder: URL, opening: String? = nil) async throws -> PhotoEditor {
        var canvas = source
        canvas.id = "style-\(UUID().uuidString)"
        let id = canvas.id
        let url = library.originalURL(source)
        let engine = engine
        var info = try await Rendering.run(for: id) { try engine.open(id: id, url: url) }
        info.fileName = source.name
        info.defaults.framing = source.info.defaults.framing
        info.frames = source.info.frames
        let original = EditingState(defaults: info.defaults)
        canvas.state = original
        let transcript = try Transcript(folder: folder)
        if await transcript.isEmpty {
            try await transcript.append(.edit(.init(kind: .original, state: original)))
            if let opening { try await transcript.append(.assistant(.said(opening))) }
        }
        let renderer = PhotoRenderer(engine: engine, id: id, info: info, styles: styleStore)
        let account = account
        let scripted = scriptedModel
        let (entries, updates) = await transcript.observe()
        return PhotoEditor(
            document: canvas, renderer: renderer, transcript: transcript, entries: entries, updates: updates, library: library, account: account
        ) {
            scripted ?? account.client()
        }
    }

    /// Lets go of a working copy: the assistant stops, and the photo's file closes.
    func closeCanvas(_ canvas: PhotoEditor) {
        canvas.stop()
        canvas.detach()
        let engine = engine
        let session = canvas.renderer.id
        Rendering.later(for: session) { engine.close(id: session) }
    }
}

/// The person has not let Oscuru add to their photo library.
struct PhotosAccessDenied: Error {}

extension PresetImport {
    /// Only the preset picker treats a DNG as a style. Adding a photo still imports the RAW file.
    static let contentTypes: [UTType] = [
        UTType(importedAs: "com.adobe.xmp"), UTType(importedAs: "com.adobe.lightroom.lrtemplate"), UTType(filenameExtension: "dng"),
    ].compactMap { $0 }

    static func read(from url: URL) throws -> ImportedPreset {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try read(Data(contentsOf: url, options: .mappedIfSafe), fileName: url.lastPathComponent)
    }
}

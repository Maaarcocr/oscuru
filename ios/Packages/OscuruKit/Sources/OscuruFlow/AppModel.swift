import Foundation
import Observation
import OscuruCore

/// The application: the library, the account, the styles and the engine, the screens and where
/// the person is among them, and the one place photos are opened, exported and deleted. Every host
/// runs this same object: the iPhone app shows it, the command line drives it.
@MainActor
@Observable
public final class AppModel {
    @ObservationIgnored public let services: Services
    public let engine: KeepingEngine
    public let library: Library
    public let account: Account
    public let styleStore: StyleStore
    /// The prompts the person keeps to send with a tap.
    public let prompts: PromptStore
    /// What the application waits for the platform's own screens to answer.
    public let requests = PlatformRequests()
    /// Photos on their way out of the app: shared or saved.
    public let exports = Exports()
    /// The styles, mirrored here so views update when a script saves or deletes one.
    public private(set) var styles: [Style]

    // MARK: Where the person is

    /// Home, which is always there underneath.
    public private(set) var home: HomeScreen!
    /// Photos opened from Home, in order: the last is on screen.
    public var path: [PhotoScreen] = [] {
        didSet {
            // A photo off the stack lets go of its photo.
            let kept = Set(path.map(ObjectIdentifier.init))
            for screen in oldValue where !kept.contains(ObjectIdentifier(screen)) { screen.close() }
        }
    }
    /// A screen over Home: Settings, or a style being made.
    public private(set) var sheet: HomeSheet?
    /// The camera, over everything.
    public private(set) var camera: Camera?

    /// Photos open in an editor: on screen, or closed while the assistant still works on them.
    @ObservationIgnored private var editors: [String: PhotoEditor] = [:]
    /// The photos open now, for diagnostics.
    public var openEditors: [PhotoEditor] { Array(editors.values) }
    /// How many screens show each photo.
    @ObservationIgnored private var viewers: [String: Int] = [:]
    /// Each photo's conversation, opened once: a transcript has one writer.
    @ObservationIgnored private var transcripts: [String: Task<Transcript, Error>] = [:]
    /// A preset opened from outside the app while a style was already being made: made into a style next.
    @ObservationIgnored private var waitingPreset: ImportedPreset?
    /// The photo the camera took last, opened once the camera has closed.
    @ObservationIgnored private var openAfterCamera: String?

    /// Whether the app ended last time while on screen: it crashed (or iOS stopped it for memory)
    /// rather than being left. Work it was doing then is not taken up again by itself, since it
    /// may be what made it crash; Continue takes it up.
    public let endedOnScreen: Bool
    private static let onScreenKey = "app.onScreen"

    public init(services: Services) {
        self.services = services
        let root = services.root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // The tables of creative profiles brought in with Lightroom presets.
        ProfileLibrary.shared.folder = root.appending(path: "profiles", directoryHint: .isDirectory)
        // Photos closed last stay open in the engine a while, so going back and opening one again
        // (or opening the shot just taken) doesn't read and develop it from scratch.
        let engine = KeepingEngine(services.engine)
        self.engine = engine
        library = Library(root: root.appending(path: "photos", directoryHint: .isDirectory), engine: engine)
        account = Account(identity: services.identity, folder: root, server: services.server, defaults: services.store)
        styleStore = StyleStore(file: root.appending(path: "styles.json"))
        prompts = PromptStore(defaults: services.store, ideas: services.phrasebook.promptIdeas)
        styles = styleStore.styles
        endedOnScreen = services.store.bool(forKey: AppModel.onScreenKey)
        home = HomeScreen(app: self)
        styleStore.onChange = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.styles = self.styleStore.styles
            }
        }
    }

    /// What the application does once it is up: says who the person is and what they have, and
    /// delivers credits bought and not yet on the server, now and as they come (`purchases`
    /// false where the host's store is not to be listened to, as in UI tests).
    public func start(purchases: Bool = true) async {
        if purchases {
            let account = account
            let store = services.purchases
            Task { await account.deliverPurchases(from: store) }
        }
        await account.refresh()
    }

    /// The app is on screen, or has left it (backgrounded, or about to be closed from the switcher).
    public func onScreen(_ shown: Bool) {
        services.store.set(shown, forKey: AppModel.onScreenKey)
    }

    // MARK: Moving between screens

    /// Opens a photo from Home: it is the only one on Home's stack.
    public func show(photo id: String) {
        guard let document = library.document(id) else { return }
        path = [PhotoScreen(app: self, document: document)]
    }

    /// Back from the photo on screen to the one before it, or Home.
    public func back() {
        guard !path.isEmpty else { return }
        path.removeLast()
    }

    /// Opens a screen over Home.
    public func present(_ sheet: HomeSheet) {
        self.sheet = sheet
    }

    /// Closes the screen over Home. A style being made lets go of its working copy; a preset opened
    /// meanwhile is made into a style next.
    public func dismissSheet() {
        guard let sheet else { return }
        self.sheet = nil
        if case .newStyle(let screen) = sheet { screen.close() }
        takeWaitingPreset()
    }

    /// Something outside the app asked for its camera (the Camera Control, the Action button, the
    /// Lock Screen): it opens over Home.
    public func openCamera() {
        path = []
        if sheet != nil { dismissSheet() }
        guard camera == nil else { return }
        let camera = Camera(library: library, device: services.camera(), store: services.store)
        self.camera = camera
        Task { await camera.start() }
    }

    /// Closes the camera, and opens `photo` once it has gone (`cameraDismissed`): the last shot, tapped.
    public func closeCamera(opening photo: String? = nil) {
        guard let camera else { return }
        openAfterCamera = photo
        camera.stop()
        self.camera = nil
    }

    /// The camera has finished going: the photo it took last opens now, so the two transitions don't overlap.
    public func cameraDismissed() {
        guard let id = openAfterCamera else { return }
        openAfterCamera = nil
        show(photo: id)
    }

    // MARK: Presets from outside the app

    /// A Lightroom preset opened in the app from Files, Mail or AirDrop becomes a style, in the
    /// conversation that makes styles: now, or once the style being made is done. A file that is not
    /// a preset Oscuru can read is said to be so.
    public func openPreset(_ data: Data, fileName: String) {
        guard PresetImport.fileExtensions.contains((fileName as NSString).pathExtension.lowercased()) else { return }
        do {
            waitingPreset = try PresetImport.read(data, fileName: fileName)
            takeWaitingPreset()
        } catch {
            home.unreadablePreset = fileName
        }
    }

    private func takeWaitingPreset() {
        guard sheet == nil, camera == nil, let preset = waitingPreset else { return }
        waitingPreset = nil
        path = []
        sheet = .newStyle(StyleScreen(app: self, preset: preset))
    }

    // MARK: Photos

    /// Opens a photo for editing, or the editor it already has (the assistant may still be at
    /// work on it). Work the app was closed during carries on, when `resuming`: when the person
    /// opens the photo, not when something is done to it from the library. The engine keeps the
    /// photo open until it is closed and the assistant is done.
    public func open(_ document: PhotoDocument, resuming: Bool = true) async throws -> PhotoEditor {
        viewers[document.id, default: 0] += 1
        if let editor = editors[document.id] { return editor }
        do {
            // A fresh name per opening, so closing an earlier opening of the same photo cannot close this one.
            let id = "\(document.id)-\(UUID().uuidString.prefix(8))"
            let url = library.originalURL(document)
            let engine = engine
            let started = Date()
            await library.developed(document.id)
            let (opening, ran) = try await Rendering.run(for: id) { () throws -> (PhotoInfo, (Date, Date)) in
                let began = Date()
                return (try engine.open(id: id, url: url), (began, Date()))
            }
            var info = AppModel.recorded(opening, of: document)
            info.fileName = document.name
            let opened = Date()
            let transcript = try await openTranscript(for: document, original: EditingState(defaults: info.defaults))
            let read = Date()
            if let editor = editors[document.id] {
                // Opened twice at once: the first one won.
                Rendering.later(for: id) { engine.close(id: id) }
                return editor
            }
            let renderer = PhotoRenderer(engine: engine, id: id, info: info, styles: styleStore)
            let editor = await makeEditor(document: library.document(document.id) ?? document, renderer: renderer, transcript: transcript)
            editor.onIdle = { [weak self] in self?.releaseIfUnused(document.id) }
            editors[document.id] = editor
            editor.drawAhead()
            if resuming, !endedOnScreen { editor.resumeIfInterrupted() }
            Library.note?(
                "Open: engine \(Self.ms(opened, started)) ms (began after \(Self.ms(ran.0, started)) ms, opened in \(Self.ms(ran.1, ran.0)) ms, back on the main thread after \(Self.ms(opened, ran.1)) ms), conversation \(Self.ms(read, opened)) ms, editor \(Self.ms(Date(), read)) ms")
            return editor
        } catch {
            viewers[document.id, default: 1] -= 1
            throw error
        }
    }

    nonisolated private static func ms(_ end: Date, _ start: Date) -> Int { Int(end.timeIntervalSince(start) * 1000) }

    private func makeEditor(document: PhotoDocument, renderer: PhotoRenderer, transcript: Transcript) async -> PhotoEditor {
        let account = account
        let scripted = services.model
        let (entries, updates) = await transcript.observe()
        return PhotoEditor(
            document: document, renderer: renderer, transcript: transcript, entries: entries, updates: updates, library: library, account: account,
            phrasebook: services.phrasebook, pause: services.server.pause
        ) {
            scripted ?? account.client()
        }
    }

    /// A screen stops showing the photo. The assistant keeps working if it is; the photo closes
    /// once nothing shows it and the assistant is done.
    public func close(_ editor: PhotoEditor) {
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
    public func isWorking(on id: String) -> Bool { editors[id]?.isWorking ?? false }

    /// The photo's conversation. A new one starts from the original photo; after that the
    /// conversation is the photo's history. Opened once, however many ask at the same time.
    private func openTranscript(for document: PhotoDocument, original: EditingState) async throws -> Transcript {
        if let opening = transcripts[document.id] { return try await opening.value }
        let folder = library.conversationFolder(document.id)
        // Off the main thread: reading and writing the file waits on storage, and the main thread may be busy (a camera closing).
        let asked = Date()
        let opening = Task.detached { () throws -> Transcript in
            let started = Date()
            let transcript = try Transcript(folder: folder)
            let read = Date()
            defer {
                Library.note?(
                    "Conversation: started after \(AppModel.ms(started, asked)) ms, read in \(AppModel.ms(read, started)) ms, ready after \(AppModel.ms(Date(), read)) ms more")
            }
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

    /// Deletes photos, stopping the assistant on them first. A photo on screen is closed.
    public func delete(_ ids: [String]) {
        let gone = Set(ids)
        path.removeAll { gone.contains($0.document.id) }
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
            let original = library.document(id).map { library.originalURL($0) }
            library.delete(id: id)
            if let original {
                let engine = engine
                Rendering.later(for: id) { engine.forget(original) }
            }
        }
    }

    /// Copies files into the library, one after another, and deletes the copies. A single photo
    /// opens straight away; several stay in the library to look at. Returns what could not be
    /// added, and why.
    @discardableResult
    public func add(_ files: [PlatformRequests.PickedFile]) async -> [String] {
        var added: [PhotoDocument] = []
        var failures: [String] = []
        for file in files {
            defer { try? FileManager.default.removeItem(at: file.url) }
            do {
                added.append(try await library.add(from: file.url, name: file.name, opening: files.count == 1))
            } catch {
                failures.append(String(describing: error))
            }
        }
        if files.count == 1, let document = added.first { show(photo: document.id) }
        return failures
    }

    /// A photo as it is now, or with `look` in place of its own, `edge` pixels on its long side, as a
    /// JPEG: what a photo pressed on Home shows above its menu, and a style being made shows on the
    /// person's photos. Nil when it cannot be rendered.
    public func preview(of id: String, edge: Double = 1200, look: Look? = nil) async -> Data? {
        guard let document = library.document(id) else { return nil }
        let state = document.state
        return try? await render(document) { renderer in
            renderer.jpeg(of: look.map { $0.applied(to: state, defaults: renderer.info.defaults) } ?? state, edge: edge)
        }
    }

    /// Runs `work` with a renderer for a photo: its editor's while it is open, otherwise one opened
    /// for the occasion (one kept from a recent opening when there is: `KeepingEngine`).
    private func render<T: Sendable>(_ document: PhotoDocument, _ work: @escaping @Sendable (PhotoRenderer) throws -> T) async throws -> T {
        let open = editors[document.id]?.renderer
        let engine = engine
        let styles = styleStore
        let url = library.originalURL(document)
        // In the photo's turn, so a photo closing meanwhile closes after this is done.
        return try await Rendering.run(for: open?.id ?? document.id) {
            if let open { return try work(open) }
            return try PhotoRenderer.with(url, engine: engine, styles: styles, info: { AppModel.recorded($0, of: document) }, work)
        }
    }

    /// What the engine found in a photo's file, with what the photo's record keeps beside it: how
    /// the camera framed it and how bright it showed it, and its kept frames.
    nonisolated static func recorded(_ opened: PhotoInfo, of document: PhotoDocument) -> PhotoInfo {
        var info = opened
        info.defaults.framing = document.info.defaults.framing
        info.defaults.baselineExposure = document.info.defaults.baselineExposure
        info.frames = document.info.frames
        return info
    }

    /// Every photo's conversation with the assistant in one JSON file, for the share sheet: what
    /// was said and done, and how long each step took (`TranscriptExport`). Read from the
    /// transcripts as they are on disk; photos without a conversation are left out.
    public func exportConversations() async throws -> URL {
        let photos = library.photos.map { (id: $0.id, name: $0.name, folder: library.conversationFolder($0.id)) }
        let host = services.host
        let temporary = services.temporary
        return try await Task.detached(priority: .userInitiated) {
            let read = photos.compactMap { photo -> TranscriptExport.Photo? in
                let entries = Transcript.entries(in: photo.folder)
                return entries.isEmpty ? nil : TranscriptExport.Photo(id: photo.id, name: photo.name, entries: entries)
            }
            let folder = temporary.appending(path: "Export \(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let day = Date.now.formatted(.iso8601.year().month().day())
            let file = folder.appending(path: "Oscuru conversations \(day).json")
            try TranscriptExport.data(photos: read, app: host.app, device: host.device, system: host.system).write(to: file)
            return file
        }.value
    }

    /// Files for the share sheet, one per photo, in the order given: each developed at full
    /// resolution as a JPEG, or, for `original`, the file as it was taken or added (a RAW stays RAW).
    public func export(_ ids: [String], original: Bool) async throws -> [URL] {
        let folder = services.temporary.appending(path: "Export \(UUID().uuidString)", directoryHint: .isDirectory)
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
                // From the photo as already open and developed when it is, not read again.
                try await render(document) { try $0.export(state, to: url) }
            }
            urls.append(url)
        }
        return urls
    }

    /// Develops photos as `export` does and adds them to the person's photo library, asking only to
    /// add (never to read it). Each keeps its capture details, so the library files it under when it was taken.
    public func saveToPhotos(_ ids: [String]) async throws {
        guard await services.photoLibrary.requestAddAccess() else { throw PhotosAccessDenied() }
        let urls = try await export(ids, original: false)
        defer { if let folder = urls.first?.deletingLastPathComponent() { try? FileManager.default.removeItem(at: folder) } }
        try await services.photoLibrary.add(urls)
    }

    /// Shares photos from `owner`'s screen: made into files, then the platform's share sheet; the
    /// files are let go once it closes.
    public func share(_ ids: [String], original: Bool, from owner: String) async {
        guard !ids.isEmpty, exports.begin(.share, ids) else { return }
        defer { exports.end(.share, ids) }
        do {
            let urls = try await export(ids, original: original)
            defer { if let folder = urls.first?.deletingLastPathComponent() { try? FileManager.default.removeItem(at: folder) } }
            exports.end(.share, ids)
            _ = await requests.ask(.share(urls), from: owner)
        } catch {
            exports.problem = .shareFailed(String(describing: error))
        }
    }

    /// Saves photos to the person's photo library, saying when they are in.
    public func save(_ ids: [String]) async {
        guard !ids.isEmpty, exports.begin(.save, ids) else { return }
        defer { exports.end(.save, ids) }
        do {
            try await saveToPhotos(ids)
            exports.saved += 1
        } catch is PhotosAccessDenied {
            exports.problem = .saveDenied
        } catch {
            exports.problem = .saveFailed(String(describing: error))
        }
    }

    // MARK: Styles

    /// Puts a style on photos, one at a time, each as a step in its own conversation: through the
    /// photo's editor, like every other change.
    public func apply(_ style: Style, to ids: [String]) async {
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
    public func makeStyle(from preset: ImportedPreset? = nil) async throws -> StyleSession? {
        guard let source = library.photos.first(where: { $0.info.isRaw }) ?? library.photos.first else { return nil }
        let folder = services.temporary.appending(path: "Style \(UUID().uuidString)", directoryHint: .isDirectory)
        let welcome: StyleWelcome = preset.map { .preset($0.name) } ?? (source.info.isRaw ? .raw : .photo)
        let canvas = try await openCanvas(of: source, in: folder, opening: services.phrasebook.styleWelcome(welcome))
        canvas.intent = "[New style]"
        let session = StyleSession(model: self, canvas: canvas, folder: folder)
        if let preset { await put(preset, on: canvas) }
        return session
    }

    /// Makes a style of a Lightroom preset, in the conversation that makes styles: its settings go
    /// on the working copy and are saved as a style under its name, and the assistant's next
    /// instruction says what did not carry over. False when it could not be saved.
    @discardableResult
    public func put(_ preset: ImportedPreset, on canvas: PhotoEditor) async -> Bool {
        let style = Style(id: UUID().uuidString, name: preset.name, createdAt: Date(), look: preset.look)
        await canvas.apply(style)
        guard !Task.isCancelled else { return false }
        let renderer = canvas.renderer
        let shown = canvas.state
        let saved = await Rendering.value(for: renderer.id) { renderer.saveStyle(name: preset.name, look: preset.look, shownOn: shown) } ?? false
        canvas.intent = Agent.presetIntent(preset)
        return saved
    }

    /// A working copy of a photo for the assistant to make a style on: the photo's file opened
    /// afresh, with a conversation of its own in `folder` that starts from the photo as it was taken.
    /// Nothing done to it reaches the photo, which is in the library and this is not.
    public func openCanvas(of source: PhotoDocument, in folder: URL, opening: String? = nil) async throws -> PhotoEditor {
        var canvas = source
        canvas.id = "style-\(UUID().uuidString)"
        let id = canvas.id
        let url = library.originalURL(source)
        let engine = engine
        var info = AppModel.recorded(try await Rendering.run(for: id) { try engine.open(id: id, url: url) }, of: source)
        info.fileName = source.name
        let original = EditingState(defaults: info.defaults)
        canvas.state = original
        let transcript = try Transcript(folder: folder)
        if await transcript.isEmpty {
            try await transcript.append(.edit(.init(kind: .original, state: original)))
            if let opening { try await transcript.append(.assistant(.said(opening))) }
        }
        let renderer = PhotoRenderer(engine: engine, id: id, info: info, styles: styleStore)
        return await makeEditor(document: canvas, renderer: renderer, transcript: transcript)
    }

    /// Lets go of a working copy: the assistant stops, and the photo's file closes.
    public func closeCanvas(_ canvas: PhotoEditor) {
        canvas.stop()
        canvas.detach()
        let engine = engine
        let session = canvas.renderer.id
        Rendering.later(for: session) { engine.close(id: session) }
    }
}

/// The person has not let Oscuru add to their photo library.
public struct PhotosAccessDenied: Error {}

/// A screen over Home.
public enum HomeSheet: Identifiable {
    case settings(SettingsScreen)
    case newStyle(StyleScreen)

    public var id: ObjectIdentifier {
        switch self {
        case .settings(let screen): return ObjectIdentifier(screen)
        case .newStyle(let screen): return ObjectIdentifier(screen)
        }
    }
}

/// Photos being shared or saved, and what went wrong last.
@MainActor
@Observable
public final class Exports {
    public enum Kind: Sendable { case share, save }

    public enum Problem: Equatable, Sendable {
        case shareFailed(String)
        case saveFailed(String)
        /// The person has not let Oscuru add to their photo library.
        case saveDenied
    }

    /// The photos being made into files to share, or being saved.
    public private(set) var sharing: Set<String> = []
    public private(set) var saving: Set<String> = []
    /// Goes up each time photos are in the photo library, to say so.
    public internal(set) var saved = 0
    public var problem: Problem?

    public init() {}

    /// Whether any of these photos is on its way out now.
    public func isBusy(_ ids: [String]) -> Bool { ids.contains { sharing.contains($0) || saving.contains($0) } }

    func begin(_ kind: Kind, _ ids: [String]) -> Bool {
        switch kind {
        case .share:
            guard sharing.isDisjoint(with: ids) else { return false }
            sharing.formUnion(ids)
        case .save:
            guard saving.isDisjoint(with: ids) else { return false }
            saving.formUnion(ids)
        }
        return true
    }

    func end(_ kind: Kind, _ ids: [String]) {
        switch kind {
        case .share: sharing.subtract(ids)
        case .save: saving.subtract(ids)
        }
    }
}

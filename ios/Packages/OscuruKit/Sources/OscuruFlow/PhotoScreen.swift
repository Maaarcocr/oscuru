import Foundation
import Observation
import OscuruCore

/// A photo, as a conversation: the original, what the person asked for, and every version since,
/// with Save and Share. It opens as it is shown and lets go of the photo when it leaves.
@MainActor
@Observable
public final class PhotoScreen: Screen, Hashable {
    public let document: PhotoDocument
    /// The conversation, once the photo is open.
    public private(set) var conversation: EditorScreen?
    /// Why the photo could not be opened.
    public private(set) var problem: String?
    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var closed = false

    init(app: AppModel, document: PhotoDocument) {
        self.app = app
        self.document = document
        opening = Task { [weak self] in await self?.open() }
    }

    public var title: String { (document.name as NSString).deletingPathExtension }

    private func open() async {
        do {
            let editor = try await app.open(document)
            // Left before it opened: let it go again.
            guard !closed else { return app.close(editor) }
            conversation = EditorScreen(app: app, editor: editor, attaching: false)
        } catch {
            problem = String(describing: error)
        }
    }

    /// Off the screen: the photo is let go (the assistant keeps working if it is).
    func close() {
        guard !closed else { return }
        closed = true
        if let conversation { app.close(conversation.editor) }
        conversation = nil
    }

    public nonisolated static func == (lhs: PhotoScreen, rhs: PhotoScreen) -> Bool { lhs === rhs }
    public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    public enum Action: Decodable, Sendable {
        case share(original: Bool)
        case save
        case back
    }

    public func send(_ action: Action) async {
        switch action {
        case .share(let original): await app.share([document.id], original: original, from: screenName)
        case .save: await app.save([document.id])
        case .back: app.back()
        }
    }

    public var screenName: String { "photo" }

    public struct State: Encodable {
        var id: String
        var title: String
        var opened: Bool
        var problem: String?
        var exportProblem: String?
        var saved: Int
        var busy: Bool
    }

    public var state: State {
        State(
            id: document.id, title: title, opened: conversation != nil, problem: problem, exportProblem: app.exports.problem.map { String(describing: $0) },
            saved: app.exports.saved, busy: (conversation == nil && problem == nil) || app.exports.isBusy([document.id])
        )
    }

    public var actions: [ActionInfo] {
        var list = [ActionInfo("back")]
        if conversation != nil { list += [ActionInfo("share", ["original": "bool"]), ActionInfo("save")] }
        return list
    }

    public var front: (any Screen)? { conversation }
}

/// A style being made, as a conversation: the assistant makes the look on a working copy of one
/// of the person's photos (`canvas`, with a conversation of its own, so the photo itself never
/// changes), names it and saves it, and changes it when asked.
@MainActor
@Observable
public final class StyleSession {
    /// The working copy the look is made on, and the assistant at work on it.
    public let canvas: PhotoEditor
    /// The style this made, once the assistant has saved it; saved again as changes are asked for.
    public var style: Style? { styleID.flatMap { id in model.styles.first { $0.id == id } } }

    private unowned let model: AppModel
    private let folder: URL
    private var styleID: String?

    init(model: AppModel, canvas: PhotoEditor, folder: URL) {
        self.model = model
        self.canvas = canvas
        self.folder = folder
        // The style it saves is the one it made; a rename keeps its id.
        canvas.renderer.onSavedStyle = { [weak self] saved in
            Task { @MainActor in self?.styleID = saved.id }
        }
    }

    /// Stops the assistant and lets go of the working copy and its conversation. The style, once
    /// saved, stays.
    public func close() {
        canvas.renderer.onSavedStyle = nil
        model.closeCanvas(canvas)
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Making a style, as a conversation: the assistant says how it can help, and the person answers
/// with words, or pictures with the look they want, or both. From a Lightroom `preset`, the style
/// is made from its settings at once, and the conversation is there to refine it.
@MainActor
@Observable
public final class StyleScreen: Screen {
    public private(set) var session: StyleSession?
    public private(set) var conversation: EditorScreen?
    /// Why no style can be made here: no photos, or the photo could not be opened.
    public private(set) var problem: String?
    /// The style's name, once saved.
    public var name: String? { session?.style?.name }
    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var closed = false

    init(app: AppModel, preset: ImportedPreset?) {
        self.app = app
        Task { [weak self] in await self?.start(preset) }
    }

    private func start(_ preset: ImportedPreset?) async {
        do {
            guard let made = try await app.makeStyle(from: preset) else {
                problem = "needsPhotos"
                return
            }
            guard !closed else { return made.close() }
            session = made
            conversation = EditorScreen(app: app, editor: made.canvas, attaching: true)
        } catch {
            problem = String(describing: error)
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        session?.close()
    }

    public enum Action: Decodable, Sendable {
        case done
    }

    public func send(_ action: Action) async {
        switch action {
        case .done: app.dismissSheet()
        }
    }

    public var screenName: String { "style" }

    public struct State: Encodable {
        var name: String?
        var problem: String?
        var busy: Bool
    }

    public var state: State { State(name: name, problem: problem, busy: conversation == nil && problem == nil) }
    public var actions: [ActionInfo] { [ActionInfo("done")] }
    public var front: (any Screen)? { conversation }
}

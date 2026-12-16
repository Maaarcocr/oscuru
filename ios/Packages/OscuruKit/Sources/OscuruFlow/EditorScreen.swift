import Foundation
import Observation
import OscuruCore

/// A conversation with the assistant about a photo, with the composer below it: a photo's, and
/// the one a style is made in (`attaching`: pictures and a Lightroom preset go with the words).
/// A version tapped opens full screen; the person's consent, credits and prompts open over it.
@MainActor
@Observable
public final class EditorScreen: Screen {
    public let editor: PhotoEditor
    /// Whether pictures and presets can be attached (making a style).
    public let attaching: Bool
    @ObservationIgnored private unowned let app: AppModel

    /// The words being written.
    public var draft = ""
    /// Pictures going with the words, small JPEGs in the order chosen.
    public private(set) var attached: [Data] = []
    /// The styles are open above the composer.
    public var showingStyles = false
    /// A Lightroom preset is being read.
    public private(set) var readingPreset = false
    /// A preset file that could not be read.
    public var unreadablePreset: String?
    /// What is open over the conversation.
    public private(set) var overlay: Overlay?
    /// Words waiting for the person to let the assistant see their photos.
    @ObservationIgnored private var waiting: String?
    @ObservationIgnored private var presetTask: Task<Void, Never>?

    /// The most pictures sent at once (the model's own limit on references worth comparing).
    public static let maxPictures = 5

    public enum Overlay {
        /// Asking, once, before anything goes to the AI model.
        case consent
        case credits(CreditsScreen)
        case prompts(PromptsScreen)
        case viewer(ViewerScreen)
    }

    init(app: AppModel, editor: PhotoEditor, attaching: Bool) {
        self.app = app
        self.editor = editor
        self.attaching = attaching
    }

    /// The version open full screen.
    public var viewer: ViewerScreen? {
        if case .viewer(let screen) = overlay { return screen }
        return nil
    }

    public var credits: CreditsScreen? {
        if case .credits(let screen) = overlay { return screen }
        return nil
    }

    public var promptsScreen: PromptsScreen? {
        if case .prompts(let screen) = overlay { return screen }
        return nil
    }

    /// Asking, once, before anything goes to the AI model.
    public var askingConsent: Bool {
        if case .consent = overlay { return true }
        return false
    }

    /// The App Store has said who the person is and they have credit.
    public var canUse: Bool { app.account.canUseAssistant }
    /// The person's prompts show for a first instruction.
    public var showsPrompts: Bool { canUse && !attaching && !editor.hasInstructions && !editor.isWorking && !showingStyles }

    // MARK: Actions

    public enum Action: Decodable, Sendable {
        case type(text: String)
        case send
        case sendPrompt(id: UUID)
        case stop
        case `continue`
        case toggleStyles
        case applyStyle(id: String)
        case saveStyle(name: String)
        case attachPictures
        case removePicture(index: Int)
        case attachPreset
        case openTurn(id: String)
        case openPrompts
        case openCredits
        case allow
        case notNow
        case dismissOverlay
        case dismissProblem
    }

    public func send(_ action: Action) async {
        switch action {
        case .type(let text): draft = text
        case .send: submit(draft)
        case .sendPrompt(let id):
            guard let prompt = app.prompts.prompts.first(where: { $0.id == id }) else { return }
            submit(prompt.text)
        case .stop: editor.stop()
        case .continue: editor.continueRun()
        case .toggleStyles: showingStyles.toggle()
        case .applyStyle(let id):
            guard let style = app.styles.first(where: { $0.id == id }) else { return }
            await editor.apply(style)
        case .saveStyle(let name):
            let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !wanted.isEmpty else { return }
            _ = await editor.saveStyle(named: wanted)
        case .attachPictures: await attachPictures()
        case .removePicture(let index): if attached.indices.contains(index) { attached.remove(at: index) }
        case .attachPreset: await attachPreset()
        case .openTurn(let id):
            guard let turn = editor.turns.first(where: { $0.id == id }), let state = turn.result else { return }
            overlay = .viewer(ViewerScreen(editor: editor, state: state, before: editor.resultBefore(turn), parent: self))
        case .openPrompts: overlay = .prompts(PromptsScreen(store: app.prompts, parent: self))
        case .openCredits: overlay = .credits(CreditsScreen(app: app, parent: self))
        case .allow:
            app.account.allowAssistant()
            overlay = nil
            if let text = waiting {
                waiting = nil
                submit(text)
            }
        case .notNow:
            waiting = nil
            overlay = nil
        case .dismissOverlay: dismissOverlay()
        case .dismissProblem: unreadablePreset = nil
        }
    }

    /// Closes what is open over the conversation (prompts are kept as they were changed).
    public func dismissOverlay() {
        if case .prompts(let screen) = overlay { screen.close() }
        if case .consent = overlay { waiting = nil }
        overlay = nil
    }

    /// Sends words, and the pictures attached, once the person has let the assistant see their photos.
    private func submit(_ text: String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty || !attached.isEmpty else { return }
        // Nothing goes to the AI model before the person has said it may: asked once, here.
        guard app.account.assistantAllowed else {
            waiting = text
            overlay = .consent
            return
        }
        let pictures = attached
        draft = ""
        showingStyles = false
        attached = []
        let references = pictures.enumerated().map { index, jpeg in
            LabeledImage(label: "Reference \(index + 1) of \(pictures.count), with the look to make:", jpeg: jpeg)
        }
        editor.send(words.isEmpty ? app.services.phrasebook.styleFromPictures : words, references: references)
    }

    private func attachPictures() async {
        let room = Self.maxPictures - attached.count
        guard attaching, room > 0 else { return }
        if case .pictures(let pictures) = await app.requests.ask(.references(max: room), from: screenName) {
            attached += pictures.prefix(room)
        }
    }

    /// A Lightroom preset from the file browser becomes the style at once. Leaving the
    /// conversation cancels the import, even when the file arrives later.
    private func attachPreset() async {
        guard attaching, !readingPreset, !editor.isWorking else { return }
        readingPreset = true
        defer { readingPreset = false }
        guard case .preset(let data, let fileName) = await app.requests.ask(.preset, from: screenName) else { return }
        let preset = await Task.detached { try? PresetImport.read(data, fileName: fileName) }.value
        guard !Task.isCancelled else { return }
        guard let preset else {
            unreadablePreset = fileName
            return
        }
        await app.put(preset, on: editor)
    }

    func closeOverlay(_ screen: AnyObject) {
        guard let open = front, open === screen else { return }
        if case .prompts(let prompts) = overlay { prompts.close() }
        overlay = nil
    }

    // MARK: Inspection

    public var screenName: String { attaching ? "style.conversation" : "conversation" }

    public struct State: Encodable {
        public struct TurnState: Encodable {
            var id: String
            var kind: String
            var text: String?
            var messages: [String]
            var steps: [String]
            var status: String
            var edited: Bool
        }

        var turns: [TurnState]
        var sending: String?
        var queued: [String]
        var working: Bool
        var retrying: String?
        var canContinue: Bool
        var canUse: Bool
        var verified: Bool
        var draft: String
        var attached: Int
        var showingStyles: Bool
        var styles: [StyleSummary]
        var prompts: [String]?
        var storageProblem: String?
        var unreadablePreset: String?
        var overlay: String?
        /// The settings that differ from the photo as it was taken.
        var changes: JSONValue
        var busy: Bool
    }

    public var state: State {
        State(
            turns: editor.turns.map(Self.describe),
            sending: editor.sending,
            queued: editor.queued,
            working: editor.isWorking,
            retrying: editor.retrying,
            canContinue: editor.canContinue,
            canUse: canUse,
            verified: app.account.isVerified,
            draft: draft,
            attached: attached.count,
            showingStyles: showingStyles,
            styles: app.styles.map(StyleSummary.init),
            prompts: showsPrompts ? app.prompts.prompts.map(\.name) : nil,
            storageProblem: editor.storageProblem,
            unreadablePreset: unreadablePreset,
            overlay: overlay.map {
                switch $0 {
                case .consent: "consent"
                case .credits: "credits"
                case .prompts: "prompts"
                case .viewer: "viewer"
                }
            },
            changes: Self.changes(from: editor.original, to: editor.state),
            busy: editor.isWorking || readingPreset
        )
    }

    /// What differs between two states: develop settings by name, and the rest whole.
    static func changes(from original: EditingState, to state: EditingState) -> JSONValue {
        guard case .object(let before) = JSONValue.encoding(original), case .object(let after) = JSONValue.encoding(state) else { return .null }
        var changed: [String: JSONValue] = [:]
        for (key, value) in after where before[key] != value {
            if case .object(let new) = value, case .object(let old)? = before[key] {
                changed[key] = .object(new.filter { old[$0.key] != $0.value })
            } else {
                changed[key] = value
            }
        }
        return .object(changed)
    }

    private static func describe(_ turn: Turn) -> State.TurnState {
        let kind: String
        var text: String?
        switch turn.kind {
        case .original: kind = "original"
        case .instruction(let words):
            kind = "instruction"
            text = words
        case .style(let name):
            kind = "style"
            text = name
        case .restore: kind = "restore"
        }
        let status: String
        switch turn.status {
        case .working: status = "working"
        case .done: status = "done"
        case .stopped: status = "stopped"
        case .failed(let message): status = "failed: \(message)"
        }
        let steps = turn.steps.map { step -> String in
            switch step.outcome {
            case .running: "running"
            case .applied: "applied"
            case .unchanged: "unchanged"
            case .failed(let message): "failed: \(message)"
            case .stopped: "stopped"
            }
        }
        return .init(id: turn.id, kind: kind, text: text, messages: turn.messages, steps: steps, status: status, edited: turn.result != nil)
    }

    public var actions: [ActionInfo] {
        switch overlay {
        case .consent: return [ActionInfo("allow"), ActionInfo("notNow")]
        case .some: return [ActionInfo("dismissOverlay")]
        case nil: break
        }
        if unreadablePreset != nil { return [ActionInfo("dismissProblem")] }
        var list: [ActionInfo] = [ActionInfo("toggleStyles")]
        if canUse {
            list += [ActionInfo("type", ["text": "string"]), ActionInfo("send")]
            if showsPrompts { list.append(ActionInfo("sendPrompt", ["id": "prompt id (uuid)"])) }
            if showsPrompts { list.append(ActionInfo("openPrompts")) }
        } else {
            list.append(ActionInfo("openCredits"))
        }
        if editor.isWorking { list.append(ActionInfo("stop")) }
        if editor.canContinue { list.append(ActionInfo("continue")) }
        if !editor.isWorking {
            list += [ActionInfo("applyStyle", ["id": "style id"]), ActionInfo("saveStyle", ["name": "string"])]
            if attaching {
                list += [ActionInfo("attachPictures"), ActionInfo("attachPreset")]
            }
        }
        if !attached.isEmpty { list.append(ActionInfo("removePicture", ["index": "int"])) }
        list.append(ActionInfo("openTurn", ["id": "turn id"]))
        return list
    }

    public var front: (any Screen)? {
        switch overlay {
        case .credits(let screen): screen
        case .prompts(let screen): screen
        case .viewer(let screen): screen
        case .consent, nil: nil
        }
    }
}

/// A version of the photo, full screen: what it was before that turn, to compare, and Restore,
/// which makes it the photo's current version.
@MainActor
@Observable
public final class ViewerScreen: Screen, Identifiable, Hashable {
    public nonisolated static func == (lhs: ViewerScreen, rhs: ViewerScreen) -> Bool { lhs === rhs }
    public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    public let editor: PhotoEditor
    public let version: EditingState
    public let before: EditingState?
    /// Showing the version before, while the person holds to compare.
    public var comparing = false
    @ObservationIgnored private weak var parent: EditorScreen?

    init(editor: PhotoEditor, state: EditingState, before: EditingState?, parent: EditorScreen) {
        self.editor = editor
        version = state
        self.before = before
        self.parent = parent
    }

    public var isCurrent: Bool { version == editor.state }

    public enum Action: Decodable, Sendable {
        case compare(on: Bool)
        case restore
        case close
    }

    public func send(_ action: Action) async {
        switch action {
        case .compare(let on): comparing = on && before != nil
        case .restore:
            guard !isCurrent, !editor.isWorking else { return }
            editor.restore(version)
            parent?.closeOverlay(self)
        case .close: parent?.closeOverlay(self)
        }
    }

    public var screenName: String { "viewer" }

    public struct State: Encodable {
        var current: Bool
        var comparing: Bool
        var hasBefore: Bool
        var changes: JSONValue
    }

    public var state: State {
        State(current: isCurrent, comparing: comparing, hasBefore: before != nil, changes: EditorScreen.changes(from: editor.original, to: version))
    }

    public var actions: [ActionInfo] {
        var list = [ActionInfo("close")]
        if before != nil { list.append(ActionInfo("compare", ["on": "bool"])) }
        if !isCurrent && !editor.isWorking { list.append(ActionInfo("restore")) }
        return list
    }
}

import Foundation
import Observation
import OscuruCore
import OscuruScripting

/// One photo and its conversation: the thread, the photo's settings now, and the assistant at
/// work on it. The transcript is the photo's history. Everything on screen is read from it, and
/// every change to the photo, the person's or the assistant's, goes through `set` and is written
/// to it, so there is one editing path and nothing is kept beside it.
@MainActor
@Observable
public final class PhotoEditor {
    /// The photo as it was opened: its id, name and file. Its settings now are `state`.
    public nonisolated let document: PhotoDocument
    public nonisolated let renderer: PhotoRenderer
    /// The photo's settings now.
    public private(set) var state: EditingState
    /// Goes up each time the settings change.
    public private(set) var stateVersion = 0
    /// The thread, as the transcript says it is.
    public private(set) var turns: [Turn] = []
    /// Messages sent while the assistant works, read between its steps.
    public private(set) var queued: [String] = []
    /// An instruction on its way into the transcript, shown at once.
    public private(set) var sending: String?
    /// While a failed request waits to be sent again: what went wrong.
    public private(set) var retrying: String?
    /// While older messages are being summarized to make room.
    public private(set) var summarizing = false
    /// For diagnostics: what the assistant is doing now and since when, when its run started, and how many steps it has taken.
    @ObservationIgnored private var doing: (what: String, since: Date)?
    @ObservationIgnored private var runStarted: Date?
    @ObservationIgnored private var runSteps = 0
    /// Whether a run ended without its answer and Continue can pick it up: worked out each time,
    /// so it shows as soon as credits are bought.
    public var canContinue: Bool {
        !isWorking && account.canUseAssistant && account.assistantAllowed && (conversation.canContinue || conversation.wasInterrupted)
    }
    /// Why the thread could not be written, if it could not.
    public private(set) var storageProblem: String?
    /// Goes up each time the assistant answers an instruction.
    public private(set) var completedRuns = 0
    /// Goes up whenever the thread changes, so the screen can follow it.
    public private(set) var threadVersion = 0
    /// Called when the assistant stops working, so a photo closed meanwhile can be let go.
    public var onIdle: (() -> Void)?

    fileprivate nonisolated let runtime: ScriptRuntime
    private let library: Library
    private let account: Account
    private let modelClient: @MainActor () -> ModelClient
    private let phrasebook: any Phrasebook
    private let pause: @Sendable (Double) async throws -> Void
    private let transcript: Transcript
    private var conversation: Conversation
    private var task: Task<Void, Never>?
    private var following: Task<Void, Never>?
    /// Pictures of versions shown in the thread, kept for a while.
    private var pictures: [(state: EditingState, image: Picture)] = []
    /// Styles' tiles, by the version each shows: what a card shows while the version a tapped style
    /// makes is drawn at full size.
    @ObservationIgnored private var stylePictures: [(state: EditingState, image: Picture)] = []
    /// The settings the library's thumbnail shows.
    private var thumbnailState: EditingState

    /// `entries` and `updates` come from one `transcript.observe()`, so nothing falls between them.
    public init(
        document: PhotoDocument, renderer: PhotoRenderer, transcript: Transcript, entries: [TranscriptEntry], updates: AsyncStream<TranscriptEntry>,
        library: Library, account: Account, phrasebook: any Phrasebook, pause: @escaping @Sendable (Double) async throws -> Void,
        modelClient: @escaping @MainActor () -> ModelClient
    ) {
        self.phrasebook = phrasebook
        self.pause = pause
        self.document = document
        self.renderer = renderer
        self.transcript = transcript
        self.library = library
        self.account = account
        self.modelClient = modelClient
        runtime = ScriptRuntime(host: renderer)
        let conversation = Conversation(entries)
        self.conversation = conversation
        // The transcript says what the photo's settings are; the library keeps a copy.
        let state = conversation.state ?? document.state
        self.state = state
        thumbnailState = document.state
        library.save(id: document.id, state: state)
        reproject()
        following = Task { [weak self] in
            for await entry in updates {
                guard let self else { return }
                self.received(entry)
            }
        }
    }

    /// Stops following the transcript, once the editor is no longer needed.
    public func detach() {
        following?.cancel()
        following = nil
    }

    public nonisolated var info: PhotoInfo { renderer.info }
    public var original: EditingState { renderer.original }
    public var isWorking: Bool { task != nil }

    /// The photo before this turn: the result of the latest earlier turn that had one.
    public func resultBefore(_ turn: Turn) -> EditingState? {
        guard let index = turns.firstIndex(where: { $0.id == turn.id }) else { return nil }
        return turns[..<index].last { $0.result != nil }?.result
    }

    public var hasInstructions: Bool {
        turns.contains { if case .instruction = $0.kind { return true } else { return false } }
    }

    // MARK: The thread

    private func received(_ entry: TranscriptEntry) {
        conversation = Conversation(conversation.entries + [entry])
        let run = conversation.runStart ?? entry.id
        switch entry.body {
        case .user(let user) where !user.queued:
            sending = nil
        case .user:
            // Sent just as the assistant finished: it starts the next run.
            if !isWorking { followUp() }
        case .assistant(let assistant):
            if let usage = assistant.usage { account.record(usage, model: assistant.model, run: run, photo: document.id) }
        case .compaction(let compaction):
            if let usage = compaction.usage { account.record(usage, model: compaction.model, run: run, photo: document.id) }
        case .failure(let failure):
            // A refusal is paid for.
            if let usage = failure.usage { account.record(usage, model: failure.model ?? "", run: run, photo: document.id) }
        default:
            break
        }
        reproject()
    }

    private func reproject() {
        // While new words are being written down, the previous turn is not the one at work.
        turns = conversation.turns(working: isWorking && sending == nil, price: { usage, _ in usage.cost ?? 0 }, failure: { self.phrasebook.message(for: $0.error) })
        queued = conversation.queued.compactMap { entry in
            if case .user(let user) = entry.body { return user.text }
            return nil
        }
        threadVersion += 1
    }

    /// Writes a record; it shows once it is on disk.
    private func write(_ body: TranscriptEntry.Body) {
        let transcript = transcript
        Task {
            do {
                try await transcript.append(body)
            } catch {
                self.storageProblem = error.localizedDescription
            }
        }
    }

    // MARK: Changing the photo

    /// The one place the photo's settings change.
    fileprivate func set(_ next: EditingState) {
        guard next != state else { return }
        state = next
        stateVersion += 1
        library.save(id: document.id, state: next)
    }

    /// A change the person makes, as a step of its own in the thread.
    private func change(to next: EditingState, as kind: Turn.Kind) {
        guard !isWorking, next != state else { return }
        set(next)
        write(.edit(.init(kind: kind, state: next)))
    }

    public func apply(_ style: Style) async {
        guard !isWorking else { return }
        let current = state
        let renderer = renderer
        let styled = await Rendering.value(for: renderer.id) { renderer.apply(style, to: current) }
        guard let styled, state == current else { return }
        change(to: styled, as: .style(style.name))
    }

    /// Makes an earlier version the current one again.
    public func restore(_ version: EditingState) {
        change(to: version, as: .restore)
    }

    /// Saves the photo's look as a style. False when the name is unusable.
    public func saveStyle(named name: String) async -> Bool {
        let current = state
        let renderer = renderer
        return await Rendering.value(for: renderer.id) { renderer.saveStyle(name: name, state: current) } ?? false
    }

    // MARK: Pictures

    /// A picture of a version that is already at hand, so a card showing it need not start empty.
    public func keptPicture(of version: EditingState) -> Picture? {
        pictures.first { $0.state == version }?.image
    }

    /// A small picture of a version to show until its own is drawn: the tile of the style that made it.
    public func standIn(for version: EditingState) -> Picture? {
        stylePictures.last { $0.state == version }?.image
    }

    /// The picture of the photo as it is, started as the photo opens (`drawAhead`).
    @ObservationIgnored private var ahead: (state: EditingState, picture: Task<Picture?, Never>)?

    /// Starts drawing the photo as it is now for the thread, before the screen asks for it: the
    /// screen asks once it is laid out (60 to 90 ms later on the Pixel 10 Pro), and a photo
    /// opened for the first time is developed for it meanwhile.
    public func drawAhead() {
        guard ahead == nil, keptPicture(of: state) == nil else { return }
        let version = state
        ahead = (version, Task { await self.drawn(version, filling: false) })
    }

    /// A version of the photo for the screen: sized for the thread, or `filling` the screen to zoom into.
    public func picture(of version: EditingState, filling: Bool = false) async -> Picture? {
        if !filling, let kept = keptPicture(of: version) { return kept }
        if !filling, let ahead, ahead.state == version, let picture = await ahead.picture.value { return picture }
        return await drawn(version, filling: filling)
    }

    private func drawn(_ version: EditingState, filling: Bool) async -> Picture? {
        let renderer = renderer
        let edge = filling ? PhotoRenderer.screenEdge : PhotoRenderer.cardEdge
        guard let image = await Rendering.value(for: renderer.id, { try renderer.picture(of: version, edge: edge) }) else { return nil }
        if !filling, keptPicture(of: version) == nil {
            pictures.append((version, image))
            if pictures.count > 16 { pictures.removeFirst() }
        }
        return image
    }

    /// The photo as it is now with a style tried on, small: what a style's tile shows.
    public func preview(of style: Style) async -> Picture? {
        let current = state
        let renderer = renderer
        let made = await Rendering.value(for: renderer.id, priority: .preview) { () -> (EditingState, Picture)? in
            let styled = renderer.apply(style, to: current)
            return (styled, try renderer.picture(of: styled, edge: PhotoRenderer.styleEdge))
        }
        guard let made else { return nil }
        let (styled, image) = made
        stylePictures.removeAll { $0.state == styled }
        stylePictures.append((styled, image))
        if stylePictures.count > 32 { stylePictures.removeFirst() }
        return image
    }

    /// Redraws the library thumbnail when the photo has changed since it was drawn.
    public func saveThumbnail() async {
        let current = state
        guard current != thumbnailState else { return }
        let renderer = renderer
        guard let jpeg = await Rendering.value(for: renderer.id, priority: .preview, { renderer.jpeg(of: current, edge: PhotoRenderer.thumbnailEdge) }) else {
            return
        }
        library.saveThumbnail(id: document.id, jpeg: jpeg)
        thumbnailState = current
    }

    // MARK: The assistant

    /// What the next instruction says to the model before its words, once: "[New style]" in a
    /// conversation that makes a style, or the Lightroom preset just put on the photo.
    public var intent: String?

    /// Gives the assistant an instruction, with any `references` (pictures the person attached,
    /// such as the ones a style is made from) before the photo. While it works, the words join its
    /// work between two of its steps instead: nothing has to wait for it to finish.
    public func send(_ instruction: String, references: [LabeledImage] = []) {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, account.canUseAssistant, account.assistantAllowed else { return }
        guard !isWorking else {
            write(.user(Agent.steer(text)))
            return
        }
        sending = text
        // Said once, with the next instruction.
        let intent = self.intent
        self.intent = nil
        let transcript = transcript
        start { port in
            // The photo as the person sees it goes with the words, and is kept with them.
            let context = await port.context()
            var pictures: [PictureRef] = []
            for image in references { pictures.append(try await transcript.store(image)) }
            for image in await port.openingImages() { pictures.append(try await transcript.store(image)) }
            try await transcript.append(.user(Agent.instruction(text, context: context, pictures: pictures, attached: references.count, intent: intent)))
        }
    }

    /// A picture the person attached, as it was kept; nil once it has been let go.
    public func attachment(_ picture: PictureRef) -> Data? {
        transcript.picture(picture)
    }

    public func stop() {
        task?.cancel()
    }

    /// Picks up a run that ended without its answer: after Stop, or a request that kept failing.
    public func continueRun() {
        guard canContinue else { return }
        let transcript = transcript
        start { _ in _ = try await transcript.append(.resume(automatic: false)) }
    }

    /// Carries on with work the app was closed during, as soon as the photo is open again. Work
    /// that keeps getting cut off is left for Continue instead of starting again forever.
    public func resumeIfInterrupted() {
        guard !isWorking, account.canUseAssistant, account.assistantAllowed, conversation.wasInterrupted else { return }
        guard conversation.automaticResumes < 3 else {
            write(.stop)
            return
        }
        let transcript = transcript
        start { _ in _ = try await transcript.append(.resume(automatic: true)) }
    }

    /// Runs the assistant's loop on the transcript, once `prepare` has written what starts it.
    /// It works while the app is open; when the app leaves the screen iOS suspends it, and it
    /// carries on from where it was when the app is back.
    private func start(_ prepare: @escaping @Sendable (EditorPort) async throws -> Void) {
        let client = modelClient()
        let model = account.modelName
        let window = account.contextWindow
        let port = EditorPort(editor: self)
        let transcript = transcript
        let pause = pause
        runStarted = Date()
        runSteps = 0
        doing = ("starting", Date())
        EventLog.shared.log("\(document.fileName): assistant started (model \(model))")
        task = Task {
            do {
                try await prepare(port)
                try await Agent.run(
                    transcript: transcript, client: client, model: model, contextWindow: window, port: port, sleep: pause
                ) { event in
                    await self.handle(event)
                }
            } catch {
                self.storageProblem = error.localizedDescription
            }
            self.finish()
        }
        reproject()
    }

    /// Answers messages that were sent while the assistant worked but arrived after its last step:
    /// called when a run ends and when such a message is written with nobody working.
    private func followUp() {
        guard !isWorking, account.canUseAssistant, conversation.halt == nil, !conversation.queued.isEmpty else { return }
        start { _ in }
    }

    private func finish() {
        if let runStarted {
            let outcome = conversation.halt.map(PhotoEditor.describe) ?? "done"
            EventLog.shared.log("\(document.fileName): assistant ended after \(EventLog.elapsed(since: runStarted)) and \(runSteps) steps (\(outcome))")
        }
        doing = nil
        runStarted = nil
        task = nil
        retrying = nil
        summarizing = false
        sending = nil
        reproject()
        followUp()
        guard !isWorking else { return }
        if turns.last?.status == .done { completedRuns += 1 }
        let transcript = transcript
        Task {
            await transcript.prune()
            await account.refresh()
            await saveThumbnail()
        }
        onIdle?()
    }

    private static func describe(_ halt: Conversation.Halt) -> String {
        switch halt {
        case .stopped: return "stopped"
        case .failed(let failure): return "failed: \(failure.message)"
        }
    }

    /// One line for diagnostics: what the assistant is doing and for how long.
    public var diagnosis: String {
        guard isWorking else {
            if let halt = conversation.halt { return "idle (last run \(PhotoEditor.describe(halt)))" }
            return "idle"
        }
        let what = doing.map { "\($0.what) for \(EventLog.elapsed(since: $0.since))" } ?? "working"
        let run = runStarted.map { ", run \(EventLog.elapsed(since: $0)) and \(runSteps) steps so far" } ?? ""
        return what + run + (retrying.map { " — last error: \($0)" } ?? "")
    }

    private func handle(_ event: AgentEvent) {
        // For diagnostics: how long the step before this one took, and what starts now.
        let now = Date()
        let name = document.fileName
        if let doing, doing.what != "starting" {
            EventLog.shared.log("\(name): \(doing.what) took \(EventLog.elapsed(since: doing.since, now: now))")
        }
        switch event {
        case .requesting: doing = ("waiting for the model", now)
        case .running: doing = ("running a script", now)
        case .retrying(let attempt, let delay, let message):
            doing = ("waiting to retry", now)
            EventLog.shared.log("\(name): request failed (\(message)), retry \(attempt) in \(Int(delay))s")
        case .summarizing: doing = ("summarizing the conversation", now)
        }
        runSteps += 1
        switch event {
        case .requesting, .running:
            retrying = nil
            summarizing = false
        case .retrying(_, _, let message):
            retrying = message
        case .summarizing:
            summarizing = true
        }
    }

    // MARK: The assistant's side of the tool

    /// The photo's settings now, and when the person gave the instruction being carried out.
    fileprivate func snapshot() -> (state: EditingState, before: EditingState) {
        (state, conversation.stateBeforeRun ?? state)
    }
}

/// What the agent can learn about the photo and do to it: the phone's side of `execute_edit_script`.
private actor EditorPort: AgentPort {
    let editor: PhotoEditor
    /// One instruction, one starting picture. The transcript still stores a separate
    /// reference with each delivery, and resuming a run rebuilds this on demand.
    private var starting: (state: EditingState, jpeg: Data)?

    init(editor: PhotoEditor) {
        self.editor = editor
    }

    private func picture(_ state: EditingState, _ label: String, startingPoint: Bool = false) async -> [LabeledImage] {
        if startingPoint, let starting, starting.state == state {
            return [LabeledImage(label: label, jpeg: starting.jpeg)]
        }
        let renderer = editor.renderer
        guard let jpeg = await Rendering.value(for: renderer.id, {
            renderer.image(of: state, region: nil, maxEdge: Prompt.defaultImageEdge)
        }) else { return [] }
        if startingPoint { starting = (state, jpeg) }
        return [LabeledImage(label: label, jpeg: jpeg)]
    }

    func context() async -> AgentContext {
        let state = await editor.state
        let renderer = editor.renderer
        let statistics = await Rendering.value(for: renderer.id) { renderer.analysis(of: state)?.statistics }
        return AgentContext(state: state, metadata: renderer.info.json, statistics: statistics, styles: renderer.styleNames())
    }

    /// The pictures that open an instruction: the original when the photo has been edited, and the photo as it is.
    func openingImages() async -> [LabeledImage] {
        let state = await editor.state
        let original = editor.renderer.original(framedLike: state)
        guard state != original else { return await picture(state, "The photo (not edited yet):", startingPoint: true) }
        return await picture(original, "The original photo, with no edits:") + picture(state, "The photo as it is now:", startingPoint: true)
    }

    func execute(arguments: JSONValue) async -> ToolExecution {
        guard let code = arguments["code"]?.stringValue, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ToolExecution(
                payload: ["status": "invalid_request", "applied": false, "error": ["message": "code must be a non-empty string of JavaScript"]], images: [])
        }
        let renderer = editor.renderer
        let (state, before) = await editor.snapshot()
        let request = ScriptRequest(code: code, state: state, info: renderer.info, before: before)
        let outcome = await editor.runtime.run(request)

        guard outcome.error == nil else { return outcome.execution(from: state) }
        let after = outcome.state
        let changed = after != state
        if changed { await editor.set(after) }
        let statistics = await Rendering.value(for: renderer.id) { renderer.analysis(of: after)?.statistics }
        var comparison: [LabeledImage] = []
        if changed {
            // Always both: the photo before this request's edits, and as it is now.
            comparison += await picture(before, "Before your edits for this request:", startingPoint: true)
            comparison += await picture(after, "After, as the photo is now:")
        }
        return outcome.execution(from: state, statistics: statistics, comparison: comparison)
    }
}

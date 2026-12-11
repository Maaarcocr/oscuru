import Foundation

/// A picture sent to the model, with the words that say what it shows.
public struct LabeledImage: Equatable, Sendable {
    public var label: String
    public var jpeg: Data

    public init(label: String, jpeg: Data) {
        self.label = label
        self.jpeg = jpeg
    }

}

/// What one tool call did, for the model: a JSON report and the pictures that go with it.
public struct ToolExecution: Sendable {
    public var payload: JSONValue
    public var images: [LabeledImage]
    /// The photo after the script, when it changed it.
    public var state: EditingState?

    public init(payload: JSONValue, images: [LabeledImage], state: EditingState? = nil) {
        self.payload = payload
        self.images = images
        self.state = state
    }
}

/// What the model is told about the photo when an instruction starts.
public struct AgentContext: Sendable {
    public var state: EditingState
    public var metadata: JSONValue
    public var statistics: JSONValue?
    public var styles: [String]

    public init(state: EditingState, metadata: JSONValue, statistics: JSONValue?, styles: [String]) {
        self.state = state
        self.metadata = metadata
        self.statistics = statistics
        self.styles = styles
    }

    var json: JSONValue {
        ["state": state.json, "metadata": metadata, "statistics": statistics ?? .null, "savedStyles": .array(styles.map { .string($0) })]
    }
}

/// The phone's side of the conversation: what the agent can learn about the photo and do to it.
public protocol AgentPort: Sendable {
    /// Runs one script. The arguments are whatever the model sent; checking them is the port's job.
    func execute(arguments: JSONValue) async -> ToolExecution
}

public enum AgentEvent: Sendable {
    /// A request is on its way to the model.
    case requesting
    /// A script is running.
    case running(call: String)
    /// A request failed in a way that usually passes; it is sent again after `delay` seconds.
    case retrying(attempt: Int, delay: Double, message: String)
    /// Older messages are being summarized to make room.
    case summarizing
}

/// How often and how patiently a failed request is tried again: after 2, 4 and 8 seconds, then
/// given up on. A request that failed because the connection did (the phone offline, the app
/// suspended, the network changing) is never given up on: it is tried again for as long as it
/// takes, every `maxDelay` seconds at most, and the app's `sleep` wakes early when the app is back
/// on screen or the network is back.
public struct RetryPolicy: Sendable {
    public var attempts: Int
    public var baseDelay: Double
    public var maxDelay: Double

    public init(attempts: Int = 3, baseDelay: Double = 2, maxDelay: Double = 30) {
        self.attempts = attempts
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
    }

    public func delay(attempt: Int) -> Double { min(baseDelay * pow(2, Double(min(30, max(0, attempt - 1)))), maxDelay) }

    /// Whether a failure is tried again after `attempt` tries so far.
    public func retries(_ failure: ModelError, after attempt: Int) -> Bool {
        failure.isTransient && (attempt < attempts || failure.kind == .network)
    }
}

/// The assistant's loop. It reads the transcript, does the one thing the conversation asks for
/// next (ask the model, or run the script it asked for), writes down what happened, and goes
/// round again, until the model answers without a script. Every step is on disk before the next
/// begins, so the same loop that runs an instruction also picks up one the app was closed
/// during: it starts from whatever the transcript says.
///
/// Nothing here limits how long that takes or what it costs. It ends when the model answers,
/// when the person stops it (cancelling the task), or when a request fails for good.
public enum Agent {
    /// The record for words that start a run: they go to the model with the photo's context and
    /// its pictures, so it starts from what the person sees. `attached` of the pictures, the first
    /// ones, are the person's own; `intent` goes before the words for the model only (such as
    /// "[New style]", which the prompt explains).
    public static func instruction(_ text: String, context: AgentContext, pictures: [PictureRef], attached: Int = 0, intent: String? = nil) -> TranscriptEntry.User {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let preface = pictures.count <= attached ? "\n\n[No picture could be rendered. Work from the statistics, and say so in your note.]" : ""
        let opening = intent.map { "\($0) " } ?? ""
        return TranscriptEntry.User(
            text: words, prompt: "\(opening)\(words)\n\n[Photo context]\n\(context.json.text())\(preface)", pictures: pictures, attached: attached > 0 ? attached : nil)
    }

    /// The intent of a conversation that makes a style from a Lightroom preset: the preset's
    /// settings are already on the photo and saved as a style under its name, and what did not
    /// carry over is listed, for the assistant to make up for when the person asks.
    public static func presetIntent(_ preset: ImportedPreset) -> String {
        "[New style] [Lightroom preset] The person opened a Lightroom preset. Its settings are already on this photo and saved as the style \"\(preset.name)\"; save it again under that name when you change it. Its masks carried over as the style's local adjustments (localAdjustments counts them). What Oscuru has no setting for did not: the settings and mask parts listed as unsupported, and its profile unless it brought its own tables (Oscuru's own default rendering stands in for it). The preset: \(preset.json.text())"
    }

    /// The record for words sent while the assistant works: they join between two steps.
    public static func steer(_ text: String) -> TranscriptEntry.User {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return TranscriptEntry.User(text: words, prompt: words, queued: true)
    }

    /// Works on the conversation until there is nothing left to do. Cancelling the task stops it,
    /// and the stop is written down. Throws only when the transcript cannot be written.
    public static func run(
        transcript: Transcript, client: ModelClient, model: String, contextWindow: Int?, port: AgentPort,
        retry: RetryPolicy = RetryPolicy(), sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        onEvent: @escaping @Sendable (AgentEvent) async -> Void
    ) async throws {
        var attempt = 0
        var recoveredOverflow = false
        while true {
            let conversation = Conversation(await transcript.entries)
            if Task.isCancelled {
                if conversation.wasInterrupted { try await transcript.append(.stop) }
                return
            }
            guard conversation.halt == nil else { return }
            // Messages sent meanwhile join between steps, never between a script and its report.
            if conversation.pendingCalls.isEmpty, !conversation.queued.isEmpty {
                try await transcript.append(.placed(conversation.queued.map(\.id)))
                continue
            }
            switch conversation.next {
            case .nothing:
                return

            case .tools(let calls):
                let call = calls[0]
                await onEvent(.running(call: call.id))
                let execution = await execute(call, port: port)
                var pictures: [PictureRef] = []
                for image in execution.images { pictures.append(try await transcript.store(image)) }
                try await transcript.append(.toolResult(.init(call: call.id, payload: execution.payload, pictures: pictures, state: execution.state)))

            case .answer:
                if let window = contextWindow, let used = conversation.lastPromptTokens, used > window - Compaction.reserveTokens {
                    await onEvent(.summarizing)
                    // A summary that fails here is not the end: the request may still fit.
                    if (try? await summarize(conversation, transcript: transcript, client: client, model: model)) == true { continue }
                    if Task.isCancelled { continue }
                }
                await onEvent(.requesting)
                let request = ChatRequest(model: model, input: conversation.input(system: Prompt.system, picture: transcript.picture), tools: [Prompt.tool])
                do {
                    let response = try await client.chat(request)
                    attempt = 0
                    // Kept even after a stop: it was paid for, and Continue runs its scripts.
                    try await transcript.append(.assistant(.init(output: response.output, model: response.model, usage: response.usage)))
                } catch {
                    if Task.isCancelled || error is CancellationError { continue }
                    let failure = error as? ModelError ?? ModelError(.network, String(describing: error))
                    if failure.isContextOverflow, !recoveredOverflow {
                        recoveredOverflow = true
                        await onEvent(.summarizing)
                        if (try? await summarize(conversation, transcript: transcript, client: client, model: model)) == true { continue }
                        if Task.isCancelled { continue }
                    }
                    if retry.retries(failure, after: attempt) {
                        attempt += 1
                        let delay = retry.delay(attempt: attempt)
                        try await transcript.append(.failure(.init(kind: failure.kind, message: failure.message, status: failure.status, retrying: true, delay: delay)))
                        await onEvent(.retrying(attempt: attempt, delay: delay, message: failure.message))
                        try? await sleep(delay)
                        continue
                    }
                    // A refusal was paid for: what it cost stays with the failure.
                    try await transcript.append(
                        .failure(
                            .init(kind: failure.kind, message: failure.message, status: failure.status, retrying: false, usage: failure.usage, model: failure.usage == nil ? nil : model)))
                    return
                }
            }
        }
    }

    /// Summarizes the older part of the conversation, if there is one, and adds the summary.
    public static func summarize(_ conversation: Conversation, transcript: Transcript, client: ModelClient, model: String) async throws -> Bool {
        guard let cut = Compaction.cut(conversation) else { return false }
        let response = try await client.chat(Compaction.request(conversation, cut: cut.index, model: model))
        let summary = Responses.words(response.output).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { throw ModelError(.invalidResponse, "The model wrote an empty summary") }
        try await transcript.append(
            .compaction(.init(summary: summary, firstKept: conversation.placed[cut.index].id, tokensBefore: cut.tokensBefore, usage: response.usage, model: response.model)))
        return true
    }

    static func execute(_ call: ToolCall, port: AgentPort) async -> ToolExecution {
        func invalid(_ message: String) -> ToolExecution {
            ToolExecution(payload: ["status": "invalid_request", "applied": false, "error": ["message": .string(message)]], images: [])
        }
        guard call.name == Prompt.toolName else { return invalid("Unknown tool \"\(call.name)\". The only tool is \(Prompt.toolName).") }
        guard let arguments = JSONValue(text: call.arguments), arguments.objectValue != nil else {
            return invalid("The tool arguments were not a valid JSON object.")
        }
        return await port.execute(arguments: arguments)
    }
}

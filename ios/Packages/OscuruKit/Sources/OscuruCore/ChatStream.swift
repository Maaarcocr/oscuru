import Foundation

/// An answer read as Claude streams it through Oscuru's server (Anthropic's server-sent events,
/// one `data:` line each), put back together: every block Claude wrote, in order and whole
/// (thinking with its signature, words, a script), which goes back to it unchanged next time; and
/// the message the rest of the app reads, its words and its script, in the Chat Completions shape
/// the transcript keeps. The server adds one last event of its own, `charge`: what the request
/// cost and the credit left.
struct ChatStream {
    var id = ""
    var model: String
    /// What Claude wrote, by block index.
    var blocks: [Int: [String: JSONValue]] = [:]
    /// A script's arguments as written so far, by block index: they come in pieces of JSON text.
    var inputs: [Int: String] = [:]
    var started = false
    var stopReason: String?
    var inputTokens = 0
    var cacheWriteTokens = 0
    var cacheReadTokens = 0
    var outputTokens = 0
    /// From the server's last event: what the request cost and the credit left, in US dollars.
    var cost: Double?
    var balance: Double?

    init(model: String) {
        self.model = model
    }

    /// Reads one line of the stream. Event names, keep-alive pings and blank lines are skipped; an
    /// error the stream reports is thrown.
    mutating func read(_ line: String) throws {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let payload: Substring
        if trimmed.hasPrefix("data:") {
            payload = trimmed.dropFirst(5).drop { $0 == " " }
        } else if trimmed.hasPrefix("{") {
            // Not an event: an error some servers send as a plain object.
            payload = Substring(trimmed)
        } else {
            return
        }
        guard let event = JSONValue(text: String(payload)), event.objectValue != nil else { return }
        try add(event)
    }

    mutating func add(_ event: JSONValue) throws {
        let index = event["index"]?.doubleValue.map { Int($0) }
        switch event["type"]?.stringValue {
        case "message_start":
            started = true
            let message = event["message"] ?? .null
            if let id = message["id"]?.stringValue { self.id = id }
            if let model = message["model"]?.stringValue, !model.isEmpty { self.model = model }
            count(message["usage"])
        case "content_block_start":
            guard let index, var block = event["content_block"]?.objectValue else { return }
            if block["type"] == "tool_use" {
                inputs[index] = ""
                block["input"] = [:]
            }
            blocks[index] = block
        case "content_block_delta":
            guard let index, var block = blocks[index] else { return }
            let delta = event["delta"] ?? .null
            func append(_ key: String, _ field: String) {
                block[key] = .string((block[key]?.stringValue ?? "") + (delta[field]?.stringValue ?? ""))
            }
            switch delta["type"]?.stringValue {
            case "text_delta": append("text", "text")
            case "thinking_delta": append("thinking", "thinking")
            case "signature_delta": append("signature", "signature")
            case "input_json_delta": inputs[index, default: ""] += delta["partial_json"]?.stringValue ?? ""
            default: break
            }
            blocks[index] = block
        case "content_block_stop":
            // A script is sent back as Claude wrote it; one whose arguments did not parse goes back empty.
            guard let index, let written = inputs[index] else { return }
            blocks[index]?["input"] = JSONValue(text: written).flatMap { $0.objectValue != nil ? $0 : nil } ?? [:]
        case "message_delta":
            if let reason = event["delta"]?["stop_reason"]?.stringValue { stopReason = reason }
            count(event["usage"])
        case "charge":
            cost = event["cost"]?.doubleValue
            balance = event["balance"]?.doubleValue
        case "error":
            let error = event["error"] ?? .null
            throw ModelError(ModelError.kind(forType: error["type"]?.stringValue), error["message"]?.stringValue ?? "The model's answer stopped with an error")
        default:
            // ping, message_stop, and events added later.
            break
        }
    }

    /// Takes the token counts a message reports; counts it leaves out stay as they were.
    mutating func count(_ usage: JSONValue?) {
        func tokens(_ key: String) -> Int? { usage?[key]?.doubleValue.map { Int($0) } }
        inputTokens = tokens("input_tokens") ?? inputTokens
        cacheWriteTokens = tokens("cache_creation_input_tokens") ?? cacheWriteTokens
        cacheReadTokens = tokens("cache_read_input_tokens") ?? cacheReadTokens
        outputTokens = tokens("output_tokens") ?? outputTokens
    }

    /// Whether what came is a whole answer: the stream said why it ended.
    var isComplete: Bool { stopReason != nil }

    var usage: Usage? {
        guard started else { return nil }
        return Usage(promptTokens: inputTokens + cacheWriteTokens + cacheReadTokens, completionTokens: outputTokens, cost: cost)
    }

    /// What Claude wrote, in order, as it goes back to it: empty words are left out.
    var written: [JSONValue] {
        blocks.keys.sorted().compactMap { index in
            guard let block = blocks[index] else { return nil }
            if block["type"] == "text", (block["text"]?.stringValue ?? "").isEmpty { return nil }
            return .object(block)
        }
    }

    /// The answer as the transcript keeps it: its words and its script for the app, and in
    /// `blocks` everything Claude wrote.
    var message: JSONValue {
        let order = blocks.keys.sorted()
        let words = order.compactMap { blocks[$0]?["type"] == "text" ? blocks[$0]?["text"]?.stringValue : nil }.filter { !$0.isEmpty }
        var message: [String: JSONValue] = [
            "role": "assistant", "content": words.isEmpty ? .null : .string(words.joined(separator: "\n\n")), "blocks": .array(written),
        ]
        let calls: [JSONValue] = order.compactMap { index in
            guard let block = blocks[index], block["type"] == "tool_use" else { return nil }
            let arguments = inputs[index].flatMap { $0.isEmpty ? nil : $0 } ?? "{}"
            return ["id": block["id"] ?? "", "type": "function", "function": ["name": block["name"] ?? "", "arguments": .string(arguments)]]
        }
        if !calls.isEmpty { message["tool_calls"] = .array(calls) }
        return .object(message)
    }

    /// The answer, or why there is none. A refusal is a failure the person sees, and it was paid for;
    /// what it wrote before it stopped is left out.
    func response() throws -> ChatResponse {
        if stopReason == "refusal" { throw ModelError(.refused, "The model declined to answer this.", usage: usage) }
        return ChatResponse(id: id, model: model, message: message, usage: usage)
    }
}

extension OscuruServer {
    /// Sends a request with the answer streamed, and puts the answer together as it comes. While
    /// it waits, the watch looks out for a connection that died without saying so.
    func streamed(_ http: HTTPRequest, model: String, _ stream: @escaping HTTPStreamTransport) async throws -> ChatResponse {
        let watch = self.watch
        let activity = StreamWatch.Activity(watch.now())
        do {
            return try await withThrowingTaskGroup(of: ChatStream?.self) { group in
                group.addTask {
                    let response = try await stream(http) { activity.touch(watch.now()) }
                    activity.touch(watch.now())
                    guard (200..<300).contains(response.status) else {
                        var text = ""
                        for try await line in response.lines {
                            activity.touch(watch.now())
                            text += line + "\n"
                        }
                        throw OscuruServer.failure(status: response.status, JSONValue(text: text) ?? .null)
                    }
                    var answer = ChatStream(model: model)
                    for try await line in response.lines {
                        activity.touch(watch.now())
                        try answer.read(line)
                    }
                    return answer
                }
                group.addTask {
                    try await watch.watch(activity)
                    return nil
                }
                defer { group.cancelAll() }
                while let result = try await group.next() {
                    if let answer = result { return try finished(answer) }
                }
                throw ModelError(.invalidResponse, "Oscuru's server returned no message")
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let error = error as? ModelError { throw error }
            throw ModelError(.network, error.localizedDescription)
        }
    }
}

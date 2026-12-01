import Foundation

/// An answer read as Oscuru's server streams it: server-sent events in OpenAI's Responses format, the
/// one Cloudflare's AI Gateway takes and gives for every provider's models. What the model returned
/// comes as items (its reasoning, sealed; a call to the tool; its words), each whole in an event of its
/// own, and the last event carries the token counts. After it the server adds one line of its own: what
/// the request cost and the credit left.
struct ChatStream {
    enum Line: Equatable {
        /// Keep reading.
        case more
        /// The stream said the answer is over (the server's charge may still follow).
        case done
    }

    var id = ""
    var model: String
    /// What the model returned, in order and as it came. It goes back unchanged with the next request:
    /// the reasoning cannot be read here, and the model carries on from it.
    var items: [JSONValue] = []
    var usage: Usage?
    /// How the answer ended, once the stream has said: "completed", or "incomplete".
    var status: String?
    /// Why an answer that is not whole stopped: "content_filter", "max_output_tokens".
    var incompleteReason: String?
    /// From the server's last line: what the request cost and the credit left, in US dollars.
    var cost: Double?
    var balance: Double?

    init(model: String) {
        self.model = model
    }

    /// Reads one line of the stream. Event names, comments (keep-alives) and blank lines are skipped:
    /// each event says what it is in its data. An error the stream reports is thrown.
    mutating func read(_ line: String) throws -> Line {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let payload: Substring
        if trimmed.hasPrefix("data:") {
            payload = trimmed.dropFirst(5).drop { $0 == " " }
        } else if trimmed.hasPrefix("{") {
            // Not an event: an error some servers send as a plain object.
            payload = Substring(trimmed)
        } else {
            return .more
        }
        guard let event = JSONValue(text: String(payload)), event.objectValue != nil else { return .more }
        try add(event)
        return status == nil ? .more : .done
    }

    mutating func add(_ event: JSONValue) throws {
        switch event["type"]?.stringValue {
        case "charge":
            cost = event["cost"]?.doubleValue
            balance = event["balance"]?.doubleValue
        case "response.created", "response.in_progress":
            take(event["response"] ?? .null)
        case "response.output_item.done":
            if let item = event["item"], item.objectValue != nil { items.append(item) }
        case "response.completed", "response.incomplete":
            let response = event["response"] ?? .null
            take(response)
            // The whole answer again, in one piece: it is what counts.
            if let output = response["output"]?.arrayValue, !output.isEmpty { items = output }
            if let reported = response["usage"], reported.objectValue != nil {
                usage = Usage(
                    promptTokens: Int(reported["input_tokens"]?.doubleValue ?? 0),
                    completionTokens: Int(reported["output_tokens"]?.doubleValue ?? 0),
                    cost: nil)
            }
            incompleteReason = response["incomplete_details"]?["reason"]?.stringValue
            status = event["type"] == "response.completed" ? "completed" : "incomplete"
        case "response.failed":
            let error = event["response"]?["error"] ?? .null
            throw ChatStream.failure(code: error["code"], message: error["message"]?.stringValue)
        default:
            // An error: the stream's own event, or the plain object a server answers with.
            if event["type"] == "error" || event["error"] != nil {
                let error = event["error"] ?? .null
                throw ChatStream.failure(code: error["code"] ?? event["code"], message: error["message"]?.stringValue ?? event["message"]?.stringValue ?? error.stringValue)
            }
        }
    }

    private mutating func take(_ response: JSONValue) {
        if let id = response["id"]?.stringValue, !id.isEmpty { self.id = id }
        if let model = response["model"]?.stringValue, !model.isEmpty { self.model = model }
    }

    /// An error the stream reported: a status when it gives one, or the provider's word for what went wrong.
    static func failure(code: JSONValue?, message: String?) -> ModelError {
        let message = message ?? "The model's provider reported an error"
        if let status = code?.doubleValue.map({ Int($0) }) { return ModelError(ModelError.kind(forStatus: status), message, status: status) }
        switch code?.stringValue {
        case "rate_limit_exceeded": return ModelError(.rateLimit, message)
        case "invalid_prompt", "invalid_request_error", "context_length_exceeded": return ModelError(.badRequest, message)
        default: return ModelError(.server, message)
        }
    }

    /// The model's words: every piece of text in what it returned.
    var content: String { parts("output_text").compactMap { $0["text"]?.stringValue }.joined() }

    /// What the model said instead of answering, when it declined.
    var refusal: String { parts("refusal").compactMap { $0["refusal"]?.stringValue }.joined() }

    private func parts(_ type: String) -> [JSONValue] {
        items.filter { $0["type"] == "message" }.flatMap { $0["content"]?.arrayValue ?? [] }.filter { $0["type"]?.stringValue == type }
    }

    /// The calls to the tool, in order: the id its report answers to, and the arguments as JSON text.
    var calls: [(id: String, name: String, arguments: String)] {
        items.filter { $0["type"] == "function_call" }.map {
            (id: $0["call_id"]?.stringValue ?? "", name: $0["name"]?.stringValue ?? "", arguments: $0["arguments"]?.stringValue ?? "")
        }
    }

    /// Whether what came is a whole answer: the stream said how it ended.
    var isComplete: Bool { status != nil }

    /// What the request held and wrote, and what the server charged for it.
    var charged: Usage? {
        guard var usage else { return cost.map { Usage(promptTokens: 0, completionTokens: 0, cost: $0) } }
        usage.cost = cost
        return usage
    }

    /// Whether the model declined: its provider's filters stopped it, or it said so instead of answering.
    var wasRefused: Bool {
        incompleteReason == "content_filter" || (!refusal.isEmpty && content.isEmpty && calls.isEmpty)
    }

    /// The answer as the transcript keeps it (`Conversation`): the words and the calls to the tool in the
    /// places the thread reads them from, and under `output` what the model returned, as it came, which
    /// is what the next request sends back (`ChatRequest.items`).
    var message: JSONValue {
        let words = content
        var message: [String: JSONValue] = ["role": "assistant", "content": words.isEmpty ? .null : .string(words), "output": .array(items)]
        if !refusal.isEmpty { message["refusal"] = .string(refusal) }
        let calls = calls
        if !calls.isEmpty {
            message["tool_calls"] = .array(
                calls.enumerated().map { index, call in
                    [
                        "id": .string(call.id), "type": "function", "index": .number(Double(index)),
                        "function": ["name": .string(call.name), "arguments": .string(call.arguments)],
                    ]
                })
        }
        return .object(message)
    }

    /// The answer, or why there is none. A refusal is a failure the person sees, and it was paid for;
    /// what was written before it is left out.
    func response() throws -> ChatResponse {
        if wasRefused { throw ModelError(.refused, refusal.isEmpty ? "The model declined to answer this." : refusal, usage: charged) }
        return ChatResponse(id: id, model: model, message: message, usage: charged)
    }
}

extension OscuruServer {
    /// Sends a request with the answer streamed, and puts the answer together as it comes. While
    /// it waits, the watch looks out for a connection that died without saying so. The stream is
    /// read to its end, past the answer's last event, for the server's charge.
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
                        _ = try answer.read(line)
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

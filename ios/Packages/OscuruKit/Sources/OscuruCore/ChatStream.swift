import Foundation

/// An answer read as Oscuru's server streams it (server-sent events in the Chat Completions shape,
/// one `data:` line per chunk), put back together into the message a non-streamed answer would have
/// been: its words, its reasoning (which has to go back to the model unchanged), its tool calls, and
/// the usage that comes in a last chunk of its own. After the stream's `[DONE]` the server adds one
/// line of its own: what the request cost and the credit left.
struct ChatStream {
    enum Line: Equatable {
        /// Keep reading.
        case more
        /// The stream said the answer is over (the server's charge may still follow).
        case done
    }

    var id = ""
    var model: String
    var content = ""
    var hasContent = false
    var reasoning = ""
    var refusal = ""
    /// Reasoning details in the order they first came, merged by their index.
    var details: [[String: JSONValue]] = []
    var detailPositions: [Int: Int] = [:]
    /// Tool calls by their index: id, name, and arguments as written so far.
    var calls: [Int: (id: String, name: String, arguments: String)] = [:]
    var usage: Usage?
    var finishReason: String?
    /// Whether the stream said it is over.
    var ended = false
    /// From the server's last line: what the request cost and the credit left, in US dollars.
    var cost: Double?
    var balance: Double?

    init(model: String) {
        self.model = model
    }

    /// Reads one line of the stream. Comments (keep-alives) and blank lines are skipped; an error the
    /// stream reports is thrown.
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
        if payload == "[DONE]" {
            ended = true
            return .done
        }
        guard let chunk = JSONValue(text: String(payload)), chunk.objectValue != nil else { return .more }
        try add(chunk)
        return .more
    }

    mutating func add(_ chunk: JSONValue) throws {
        if chunk["type"] == "charge" {
            cost = chunk["cost"]?.doubleValue
            balance = chunk["balance"]?.doubleValue
            return
        }
        if let error = chunk["error"], error.objectValue != nil || error.stringValue != nil {
            let status = Int(error["code"]?.doubleValue ?? 500)
            let message = error["message"]?.stringValue ?? error.stringValue ?? "The model's provider reported an error"
            throw ModelError(ModelError.kind(forStatus: status), message, status: status)
        }
        if let id = chunk["id"]?.stringValue, !id.isEmpty { self.id = id }
        if let model = chunk["model"]?.stringValue, !model.isEmpty { self.model = model }
        if let reported = chunk["usage"], reported.objectValue != nil {
            usage = Usage(
                promptTokens: Int(reported["prompt_tokens"]?.doubleValue ?? 0),
                completionTokens: Int(reported["completion_tokens"]?.doubleValue ?? 0),
                cost: nil)
        }
        guard let choice = chunk["choices"]?.arrayValue?.first else { return }
        if let reason = choice["finish_reason"]?.stringValue {
            if reason == "error" { throw ModelError(.server, "The model's provider stopped the answer with an error") }
            finishReason = reason
        }
        let delta = choice["delta"] ?? choice["message"] ?? .null
        if let text = delta["content"]?.stringValue {
            content += text
            hasContent = true
        }
        if let text = delta["reasoning"]?.stringValue { reasoning += text }
        if let text = delta["refusal"]?.stringValue { refusal += text }
        for detail in delta["reasoning_details"]?.arrayValue ?? [] {
            guard let members = detail.objectValue else { continue }
            merge(members)
        }
        for call in delta["tool_calls"]?.arrayValue ?? [] {
            let index = Int(call["index"]?.doubleValue ?? Double(calls.count))
            var current = calls[index] ?? (id: "", name: "", arguments: "")
            if let id = call["id"]?.stringValue, !id.isEmpty { current.id = id }
            if let name = call["function"]?["name"]?.stringValue, !name.isEmpty { current.name = current.name.isEmpty ? name : current.name }
            if let arguments = call["function"]?["arguments"]?.stringValue { current.arguments += arguments }
            calls[index] = current
        }
    }

    /// A piece of reasoning: its text and summary come in parts and are joined; everything else
    /// (a signature, encrypted data, its id) comes whole and is kept as it came.
    mutating func merge(_ members: [String: JSONValue]) {
        guard let index = members["index"]?.doubleValue.map({ Int($0) }), let position = detailPositions[index],
            details[position]["type"] == members["type"]
        else {
            if let index = members["index"]?.doubleValue.map({ Int($0) }) { detailPositions[index] = details.count }
            details.append(members)
            return
        }
        var current = details[position]
        for (key, value) in members {
            switch (key, current[key]?.stringValue, value.stringValue) {
            case ("text", let old?, let new?), ("summary", let old?, let new?):
                current[key] = .string(old + new)
            default:
                if value != .null || current[key] == nil { current[key] = value }
            }
        }
        details[position] = current
    }

    /// Whether what came is a whole answer: the stream said it is over, or why the answer finished.
    var isComplete: Bool { ended || finishReason != nil }

    /// What the request held and wrote, and what the server charged for it.
    var charged: Usage? {
        guard var usage else { return cost.map { Usage(promptTokens: 0, completionTokens: 0, cost: $0) } }
        usage.cost = cost
        return usage
    }

    /// Whether the model declined: its provider's filters stopped it, or it said so instead of answering.
    var wasRefused: Bool {
        finishReason == "content_filter" || finishReason == "refusal" || (!refusal.isEmpty && !hasContent && calls.isEmpty)
    }

    /// The answer as a non-streamed response would have carried it.
    var message: JSONValue {
        var message: [String: JSONValue] = ["role": "assistant", "content": hasContent ? .string(content) : .null]
        if !reasoning.isEmpty { message["reasoning"] = .string(reasoning) }
        if !refusal.isEmpty { message["refusal"] = .string(refusal) }
        if !details.isEmpty { message["reasoning_details"] = .array(details.map { .object($0) }) }
        if !calls.isEmpty {
            message["tool_calls"] = .array(
                calls.keys.sorted().compactMap { index in
                    guard let call = calls[index] else { return nil }
                    return [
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
    /// read to its end, past `[DONE]`, for the server's charge.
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

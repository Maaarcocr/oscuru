import Foundation

/// The conversation in the shape of Anthropic's Messages API, which Oscuru's server passes on to
/// Claude. The transcript keeps its records in the Chat Completions shape it always had
/// (`Conversation.messages` writes them); this is the one place they become what Claude reads.
enum MessagesAPI {
    /// The API version requests are written for.
    static let version = "2026-10-21"
    /// The one beta feature requests use: Claude's earlier thinking that no longer matches the
    /// conversation is left out instead of failing the request (see `body`).
    static let betas = "thinking-binding-controls-2026-08-01"

    /// The request body, streamed. The model's longest answer is the only limit on an answer.
    ///
    /// Claude's thinking goes back with every answer it was part of, so it carries on from its own
    /// reasoning. Thinking is tied to the conversation that came before it, and two things here
    /// change earlier parts of a conversation: pictures let go to keep requests small, and a summary
    /// that takes the place of older records. Thinking from before such a change is dropped by the
    /// API (`drop_block`) instead of failing the request.
    static func body(_ request: ChatRequest, maxTokens: Int) -> JSONValue {
        var system: [JSONValue] = []
        var messages: [(role: String, content: [JSONValue])] = []
        // Claude reads turns that alternate: what comes in a row from one side is one turn.
        func add(_ role: String, _ content: [JSONValue]) {
            guard !content.isEmpty else { return }
            if messages.last?.role == role {
                messages[messages.count - 1].content += content
            } else {
                messages.append((role, content))
            }
        }
        for message in request.messages {
            switch message["role"]?.stringValue {
            case "system":
                system += blocks(message["content"])
            case "assistant":
                add("assistant", assistantBlocks(message))
            case "tool":
                add("user", [["type": "tool_result", "tool_use_id": message["tool_call_id"] ?? "", "content": .string(Agent.text(of: message))]])
            default:
                add("user", blocks(message["content"]))
            }
        }
        // The cache: the instructions, the same for every photo, kept for an hour; where the request
        // before this one ended (it cached up to there); and where this one ends, for the next. Claude
        // looks for an earlier cache only a short way back from each mark, so both ends are marked.
        if !system.isEmpty { system[system.count - 1] = marked(system[system.count - 1], ["type": "ephemeral", "ttl": "1h"]) }
        var ends: [Int] = []
        if let last = messages.lastIndex(where: { $0.role == "user" }) { ends.append(last) }
        if let answer = messages.lastIndex(where: { $0.role == "assistant" }), let before = messages[..<answer].lastIndex(where: { $0.role == "user" }),
            !ends.contains(before)
        {
            ends.append(before)
        }
        for index in ends {
            let last = messages[index].content.count - 1
            messages[index].content[last] = marked(messages[index].content[last], ["type": "ephemeral"])
        }

        var body: [String: JSONValue] = [
            "model": .string(request.model),
            "max_tokens": .number(Double(maxTokens)),
            "stream": true,
            "thinking": ["type": "adaptive", "block_binding": ["prefix_mismatch_behavior": "drop_block"]],
            "messages": .array(messages.map { ["role": .string($0.role), "content": .array($0.content)] }),
        ]
        if !system.isEmpty { body["system"] = .array(system) }
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools)
            // One script at a time: each sees what the one before it did.
            body["tool_choice"] = ["type": "auto", "disable_parallel_tool_use": true]
        }
        return .object(body)
    }

    static func marked(_ block: JSONValue, _ cache: JSONValue) -> JSONValue {
        guard var members = block.objectValue else { return block }
        members["cache_control"] = cache
        return .object(members)
    }

    /// Words and pictures: text as it is, and a picture's data URL as the picture itself.
    static func blocks(_ content: JSONValue?) -> [JSONValue] {
        if let text = content?.stringValue { return text.isEmpty ? [] : [["type": "text", "text": .string(text)]] }
        return (content?.arrayValue ?? []).compactMap { part in
            switch part["type"]?.stringValue {
            case "text":
                guard let text = part["text"]?.stringValue, !text.isEmpty else { return nil }
                return ["type": "text", "text": .string(text)]
            case "image_url":
                return image(part["image_url"]?["url"]?.stringValue ?? "")
            default:
                return nil
            }
        }
    }

    /// `data:image/jpeg;base64,…` as an image block.
    static func image(_ url: String) -> JSONValue? {
        let prefix = "data:"
        let marker = ";base64,"
        guard url.hasPrefix(prefix), let range = url.range(of: marker) else { return nil }
        let mediaType = String(url[url.index(url.startIndex, offsetBy: prefix.count)..<range.lowerBound])
        return ["type": "image", "source": ["type": "base64", "media_type": .string(mediaType), "data": .string(String(url[range.upperBound...]))]]
    }

    /// An answer as it goes back to Claude: what it wrote, exactly. One written before the app used
    /// Claude through Oscuru's server has only its words and its script.
    static func assistantBlocks(_ message: JSONValue) -> [JSONValue] {
        if let written = message["blocks"]?.arrayValue {
            return written.filter { $0["type"] != "text" || !($0["text"]?.stringValue ?? "").isEmpty }
        }
        var out = blocks(message["content"])
        for call in message["tool_calls"]?.arrayValue ?? [] {
            let arguments = JSONValue(text: call["function"]?["arguments"]?.stringValue ?? "").flatMap { $0.objectValue != nil ? $0 : nil }
            out.append(["type": "tool_use", "id": call["id"] ?? "", "name": call["function"]?["name"] ?? "", "input": arguments ?? [:]])
        }
        return out
    }
}

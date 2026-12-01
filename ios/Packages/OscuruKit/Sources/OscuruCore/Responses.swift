import Foundation

/// OpenAI's Responses format: the one shape the conversation has. Cloudflare's AI Gateway takes it and
/// gives it back for every provider's models. Requests are written in it (`Conversation.input`), answers
/// come in it (`ChatStream`), and the transcript keeps what the model returned as it came, so the next
/// request sends it back unchanged. Nothing translates between formats.
enum Responses {
    /// A message of the person's, or the app's instructions (`system`): words and pictures.
    static func message(_ role: String, _ parts: [JSONValue]) -> JSONValue {
        ["role": .string(role), "content": .array(parts)]
    }

    static func text(_ words: String) -> JSONValue { ["type": "input_text", "text": .string(words)] }

    static func picture(jpeg: Data) -> JSONValue {
        ["type": "input_image", "image_url": .string("data:image/jpeg;base64,\(jpeg.base64EncodedString())")]
    }

    /// What a script reported, for the call it answers.
    static func report(call: String, _ payload: JSONValue) -> JSONValue {
        ["type": "function_call_output", "call_id": .string(call), "output": .string(payload.text())]
    }

    /// The model's words: every piece of text in what it returned.
    static func words(_ output: [JSONValue]) -> String { parts("output_text", output).compactMap { $0["text"]?.stringValue }.joined() }

    /// What the model said instead of answering, when it declined.
    static func refusal(_ output: [JSONValue]) -> String { parts("refusal", output).compactMap { $0["refusal"]?.stringValue }.joined() }

    /// The calls to the tool, in order: the id its report answers to, and the arguments as JSON text.
    static func calls(_ output: [JSONValue]) -> [ToolCall] {
        output.filter { $0["type"] == "function_call" }.map {
            ToolCall(id: $0["call_id"]?.stringValue ?? "", name: $0["name"]?.stringValue ?? "", arguments: $0["arguments"]?.stringValue ?? "{}")
        }
    }

    private static func parts(_ type: String, _ output: [JSONValue]) -> [JSONValue] {
        output.filter { $0["type"] == "message" }.flatMap { $0["content"]?.arrayValue ?? [] }.filter { $0["type"]?.stringValue == type }
    }
}

import Foundation
import XCTest

@testable import OscuruCore

/// A clock the connection watch reads and moves on with each look: one second a look, or a
/// longer jump where a test has the app suspended.
private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_000_000)
    private var looks = 0
    /// Seconds to jump instead, at a given look.
    private let jumps: [Int: Double]

    init(jumps: [Int: Double] = [:]) {
        self.jumps = jumps
    }

    var now: Date { lock.withLock { time } }
    var count: Int { lock.withLock { looks } }

    func advance(_ seconds: Double) {
        lock.withLock {
            looks += 1
            time = time.addingTimeInterval(jumps[looks] ?? seconds)
        }
    }

    func watch(lastDisruption: @escaping @Sendable () -> Date? = { nil }) -> StreamWatch {
        StreamWatch(
            lastDisruption: lastDisruption, now: { self.now },
            sleep: { seconds in
                self.advance(seconds)
                try await Task.sleep(for: .milliseconds(1))
            })
    }
}

/// A stream transport that answers with lines, optionally only once the clock has looked a
/// number of times (a model taking its time), or never (a dead connection).
private func streaming(status: Int = 200, _ lines: [String], after looks: Int = 0, clock: FakeClock? = nil, never: Bool = false, requests: Requests? = nil)
    -> HTTPStreamTransport
{
    { request, progress in
        requests?.add(request)
        progress()
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                if never {
                    while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                    return
                }
                while let clock, clock.count < looks, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
                for line in lines { continuation.yield(line) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPStreamResponse(status: status, lines: stream)
    }
}

private final class Requests: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [HTTPRequest] = []
    var all: [HTTPRequest] { lock.withLock { list } }
    func add(_ request: HTTPRequest) { lock.withLock { list.append(request) } }
}

private func data(_ chunk: JSONValue) -> String { "data: \(chunk.text())" }

private func noUsualTransport(_ request: HTTPRequest) async throws -> HTTPResponse {
    XCTFail("not streamed")
    return HTTPResponse(status: 500, body: Data())
}

private func client(_ stream: @escaping HTTPStreamTransport, watch: StreamWatch = StreamWatch(), onBalance: (@Sendable (Double) -> Void)? = nil) -> OscuruServer {
    OscuruServer(token: "app-transaction-jws", transport: noUsualTransport, stream: stream, watch: watch, onBalance: onBalance)
}

private final class Balances: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Double] = []
    var all: [Double] { lock.withLock { list } }
    func add(_ value: Double) { lock.withLock { list.append(value) } }
}

private struct TimedOut: Error {}

/// Resumes once, from whichever comes first.
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<T, Error>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
}

/// Runs `body`, throwing instead of hanging when it takes longer than `seconds`: a stream that
/// never ends must fail its test, not stall the whole run.
private func within<T: Sendable>(_ seconds: Double = 20, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let once = Once(continuation)
        Task {
            do { once.resume(with: .success(try await body())) } catch { once.resume(with: .failure(error)) }
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            once.resume(with: .failure(TimedOut()))
        }
    }
}

/// What the model returned for the answer in `request`: its reasoning, sealed; its words; a call.
private let returned: [JSONValue] = [
    ["type": "reasoning", "id": "rs_0", "summary": [], "encrypted_content": "gAAAAAB-sealed-0"],
    ["type": "message", "id": "msg_0", "role": "assistant", "status": "completed", "content": [["type": "output_text", "text": "Looking."]]],
    ["type": "function_call", "id": "fc_0", "call_id": "call-0", "name": "execute_edit_script", "arguments": "{\"code\":\"0\"}", "status": "completed"],
]

/// A conversation as the transcript keeps it: the instructions, the person's words with a picture, the
/// model's answer, and the script's report.
private let request = ChatRequest(
    model: OscuruServer.model,
    messages: [
        ["role": "system", "content": "You are the photo editor."],
        ["role": "user", "content": [["type": "text", "text": "Make it warmer."], ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,AAAA"]]]],
        [
            "role": "assistant", "content": "Looking.", "output": .array(returned),
            "tool_calls": [["id": "call-0", "type": "function", "function": ["name": "execute_edit_script", "arguments": "{\"code\":\"0\"}"]]],
        ],
        ["role": "tool", "tool_call_id": "call-0", "content": "{\"applied\":true}"],
    ], tools: [Prompt.tool])

/// One event of the stream, with the name line that comes before its data.
private func event(_ body: JSONValue) -> [String] { ["event: \(body["type"]?.stringValue ?? "")", data(body), ""] }

final class StreamingTests: XCTestCase {
    private let sealed: JSONValue = ["type": "reasoning", "id": "rs_1", "summary": [], "content": [], "encrypted_content": "gAAAAAB-sealed"]
    private let words: JSONValue = [
        "type": "message", "id": "msg_1", "role": "assistant", "status": "completed", "phase": "commentary",
        "content": [["type": "output_text", "text": "Working on it.", "annotations": [], "logprobs": []]],
    ]
    private let call: JSONValue = [
        "type": "function_call", "id": "fc_1", "call_id": "call-1", "name": "execute_edit_script", "arguments": "{\"code\":\"1\"}", "status": "completed",
    ]

    /// An answer as the server streams it (the events OpenAI's Responses format sends, as Cloudflare's
    /// gateway passes them on): the model's reasoning, sealed; its words and a script, each in pieces
    /// and then whole; the whole answer again with the token counts; and after it, what the server charged.
    private var answer: [String] {
        let started: JSONValue = ["id": "resp_1", "model": "gpt-6.2-sol", "status": "in_progress", "output": []]
        let completed: JSONValue = [
            "id": "resp_1", "model": "gpt-6.2-sol", "status": "completed", "output": [sealed, words, call],
            "usage": ["input_tokens": 12000, "input_tokens_details": ["cached_tokens": 10000, "cache_write_tokens": 2000], "output_tokens": 80, "output_tokens_details": ["reasoning_tokens": 36]],
        ]
        let inWords: JSONValue = ["type": "message", "id": "msg_1", "role": "assistant", "status": "in_progress", "content": []]
        let inCall: JSONValue = ["type": "function_call", "id": "fc_1", "call_id": "call-1", "name": "execute_edit_script", "arguments": "", "status": "in_progress"]
        // An array of pieces, joined: one long sum of them is more than the compiler will type-check.
        let pieces: [[String]] = [
            [": keep-alive", ""],
            event(["type": "response.created", "sequence_number": 0, "response": started]),
            event(["type": "response.in_progress", "sequence_number": 1, "response": started]),
            event(["type": "response.output_item.added", "output_index": 0, "item": sealed]),
            event(["type": "response.output_item.done", "output_index": 0, "item": sealed]),
            event(["type": "response.output_item.added", "output_index": 1, "item": inWords]),
            event(["type": "response.output_text.delta", "item_id": "msg_1", "output_index": 1, "content_index": 0, "delta": "Working "]),
            event(["type": "response.output_text.delta", "item_id": "msg_1", "output_index": 1, "content_index": 0, "delta": "on it."]),
            event(["type": "response.output_text.done", "item_id": "msg_1", "output_index": 1, "content_index": 0, "text": "Working on it."]),
            event(["type": "response.output_item.done", "output_index": 1, "item": words]),
            event(["type": "response.output_item.added", "output_index": 2, "item": inCall]),
            event(["type": "response.function_call_arguments.delta", "item_id": "fc_1", "output_index": 2, "delta": "{\"co", "obfuscation": "knbUWg"]),
            [": keep-alive"],
            event(["type": "response.function_call_arguments.delta", "item_id": "fc_1", "output_index": 2, "delta": "de\":\"1\"}", "obfuscation": "u2IuEx"]),
            event(["type": "response.function_call_arguments.done", "item_id": "fc_1", "output_index": 2, "arguments": "{\"code\":\"1\"}"]),
            event(["type": "response.output_item.done", "output_index": 2, "item": call]),
            event(["type": "response.completed", "sequence_number": 21, "response": completed]),
            [data(["type": "charge", "cost": 0.0123, "balance": 2.4877]), ""],
        ]
        return pieces.flatMap { $0 }
    }

    func testAStreamedAnswerIsPutBackTogetherAsItWouldHaveCome() async throws {
        let requests = Requests()
        let balances = Balances()
        let streamed = client(streaming(answer, requests: requests), onBalance: { balances.add($0) })
        let response = try await within { try await streamed.chat(request) }
        XCTAssertEqual(response.id, "resp_1")
        XCTAssertEqual(response.model, "gpt-6.2-sol", "the model that answered, whichever the server chose")
        XCTAssertEqual(response.usage, Usage(promptTokens: 12000, completionTokens: 80, cost: 0.0123), "what the server charged, read past the end")
        XCTAssertEqual(balances.all, [2.4877])
        let message = response.message
        XCTAssertEqual(message["role"], "assistant")
        XCTAssertEqual(message["content"], "Working on it.")
        XCTAssertEqual(message["output"], [sealed, words, call], "what the model returned, as it came")
        let calls = Conversation(
            [TranscriptEntry(id: "a", date: Date(), body: .assistant(.init(message: message, model: response.model, usage: response.usage)))]
        ).pendingCalls
        XCTAssertEqual(calls, [ToolCall(id: "call-1", name: "execute_edit_script", arguments: "{\"code\":\"1\"}")])
        // What it returned goes back unchanged with the next request, sealed reasoning and all.
        XCTAssertEqual(ChatRequest.items(message), [sealed, words, call])
    }

    func testARequestIsTheConversationInTheResponsesFormatAndNamesNoModel() async throws {
        let requests = Requests()
        let streamed = client(streaming(answer, requests: requests))
        _ = try await within { try await streamed.chat(request) }
        let sent = requests.all[0]
        XCTAssertEqual(sent.url, "https://api.oscuru.com/v1/responses")
        XCTAssertEqual(sent.headers["Authorization"], "Bearer app-transaction-jws")
        let body = try XCTUnwrap(JSONValue(text: String(decoding: sent.body ?? Data(), as: UTF8.self)))
        XCTAssertEqual(Set(body.objectValue?.keys.map { $0 } ?? []), ["input", "stream", "tools", "tool_choice", "parallel_tool_calls"], "the model and how the provider caches and keeps the request are the server's to add")
        XCTAssertEqual(body["stream"], true)
        XCTAssertEqual(body["tools"], [Prompt.tool])
        XCTAssertEqual(body["tool_choice"], "auto")
        XCTAssertEqual(body["parallel_tool_calls"], false)
        var input: [JSONValue] = [
            // The instructions are a message: that is what the provider caches.
            ["role": "system", "content": [["type": "input_text", "text": "You are the photo editor."]]],
            ["role": "user", "content": [["type": "input_text", "text": "Make it warmer."], ["type": "input_image", "image_url": "data:image/jpeg;base64,AAAA"]]],
        ]
        // The answer, as the model returned it.
        input += returned
        input.append(["type": "function_call_output", "call_id": "call-0", "output": "{\"applied\":true}"])
        XCTAssertEqual(body["input"], .array(input))
        // Without tools (a summary), no tool settings.
        XCTAssertEqual(Set(ChatRequest(model: "m", messages: [["role": "user", "content": "hi"]], tools: []).json.objectValue?.keys.map { $0 } ?? []), ["input", "stream"])
    }

    func testWordsAloneComeWithNoCallsAndTheItemsOfTheLastEventCount() async throws {
        let final: JSONValue = ["type": "message", "id": "msg_2", "role": "assistant", "status": "completed", "phase": "final_answer", "content": [["type": "output_text", "text": "Done."]]]
        // Only the last event holds the answer here: it is enough.
        let whole: JSONValue = ["id": "resp_2", "model": "gpt-6.2-sol", "status": "completed", "output": [final]]
        let lines = event(["type": "response.completed", "response": whole])
        let words = client(streaming(lines))
        let response = try await within { try await words.chat(request) }
        XCTAssertEqual(response.message["content"], "Done.")
        XCTAssertEqual(response.message["output"], [final])
        XCTAssertNil(response.message["tool_calls"])
        XCTAssertNil(response.usage)
    }

    func testARefusalIsAFailureThatWasPaidFor() async throws {
        let cut: JSONValue = ["type": "message", "id": "msg_3", "role": "assistant", "status": "incomplete", "content": [["type": "output_text", "text": "Sure, let me"]]]
        let stopped: JSONValue = [
            "id": "resp_3", "status": "incomplete", "incomplete_details": ["reason": "content_filter"], "output": [cut], "usage": ["input_tokens": 900, "output_tokens": 4],
        ]
        let pieces: [[String]] = [
            event(["type": "response.output_item.done", "output_index": 0, "item": cut]),
            event(["type": "response.incomplete", "response": stopped]),
            [data(["type": "charge", "cost": 0.0019, "balance": 1.5])],
        ]
        let lines = pieces.flatMap { $0 }
        let balances = Balances()
        let refusing = client(streaming(lines), onBalance: { balances.add($0) })
        do {
            _ = try await within { try await refusing.chat(request) }
            XCTFail("expected a refusal")
        } catch let error as ModelError {
            XCTAssertEqual(error.kind, .refused)
            XCTAssertEqual(error.usage, Usage(promptTokens: 900, completionTokens: 4, cost: 0.0019))
            XCTAssertFalse(error.isTransient, "the same request would be refused again")
        }
        XCTAssertEqual(balances.all, [1.5])

        // The model saying no in its own words, instead of answering, is one too.
        let declined: JSONValue = ["type": "message", "id": "msg_4", "role": "assistant", "status": "completed", "content": [["type": "refusal", "refusal": "I can't help with that."]]]
        let said: JSONValue = ["id": "resp_4", "status": "completed", "output": [declined]]
        let saying = client(streaming(event(["type": "response.completed", "response": said])))
        do {
            _ = try await within { try await saying.chat(request) }
            XCTFail("expected a refusal")
        } catch let error as ModelError {
            XCTAssertEqual(error.kind, .refused)
            XCTAssertEqual(error.message, "I can't help with that.")
        }
    }

    func testErrorsBeforeAndDuringTheStreamAreClassed() async throws {
        func failure(_ transport: @escaping HTTPStreamTransport) async -> ModelError? {
            do {
                let failing = client(transport)
                _ = try await within { try await failing.chat(request) }
                return nil
            } catch {
                return error as? ModelError
            }
        }
        let broke = await failure(streaming(status: 402, ["{\"type\":\"error\",\"error\":{\"type\":\"billing_error\",\"message\":\"Out of credits.\"}}"]))
        XCTAssertEqual(broke, ModelError(.payment, "Out of credits.", status: 402))
        XCTAssertFalse(broke?.isTransient ?? true)

        let partial: [String] = event(["type": "response.output_text.delta", "item_id": "msg_1", "output_index": 0, "content_index": 0, "delta": "Wor"])
        let broken: JSONValue = ["id": "resp_5", "status": "failed", "error": ["code": "server_error", "message": "The model had an error while answering"]]
        let failed: [String] = event(["type": "response.failed", "response": broken])
        let midway = await failure(streaming(partial + failed))
        XCTAssertEqual(midway?.kind, .server)
        XCTAssertEqual(midway?.message, "The model had an error while answering")
        XCTAssertTrue(midway?.isTransient ?? false)

        let tooMany: JSONValue = ["type": "error", "code": "rate_limit_exceeded", "message": "Too many requests", "param": .null]
        let limited = await failure(streaming(event(tooMany)))
        XCTAssertEqual(limited?.kind, .rateLimit)

        // An error a server sends as a plain object in the middle of the stream, with a status.
        let object: [String] = ["{\"error\":{\"code\":502,\"message\":\"Provider disconnected unexpectedly\"}}"]
        let plain = await failure(streaming(partial + object))
        XCTAssertEqual(plain, ModelError(.server, "Provider disconnected unexpectedly", status: 502))

        let cut = await failure(streaming(partial))
        XCTAssertEqual(cut?.kind, .network, "a stream that ends before the answer does is a dropped connection")
        XCTAssertTrue(cut?.isTransient ?? false)

        let offline = await failure({ _, _ in throw URLError(.notConnectedToInternet) })
        XCTAssertEqual(offline?.kind, .network)
    }

    func testAConnectionThatSaysNothingAfterTheAppWasSuspendedIsGivenUpOnAndSentAgain() async throws {
        // The fifth look comes five minutes after the fourth: the app was suspended in between.
        let clock = FakeClock(jumps: [5: 300])
        let silent = client(streaming([], clock: clock, never: true), watch: clock.watch())
        do {
            _ = try await within { try await silent.chat(request) }
            XCTFail("expected the dead connection to be noticed")
        } catch let error as ModelError {
            XCTAssertEqual(error, ModelError(.network, StreamWatch.quietMessage))
            XCTAssertTrue(error.isTransient)
            // Noticed once the grace after coming back ran out, not before.
            XCTAssertGreaterThan(clock.count, 5 + 20)
            XCTAssertLessThan(clock.count, 5 + 25)
        }
    }

    func testAModelThatThinksForLongIsNeverCutOff() async throws {
        // Ten minutes of nothing, but nothing happened to the app or the network: the answer is waited for.
        let clock = FakeClock()
        let thinking = client(streaming(answer, after: 600, clock: clock), watch: clock.watch())
        let response = try await within { try await thinking.chat(request) }
        XCTAssertEqual(response.message["content"], "Working on it.")
        XCTAssertGreaterThanOrEqual(clock.count, 600)
    }

    func testAfterTheNetworkChangesAConnectionThatKeepsTalkingCarriesOn() async throws {
        // The network changed just after the request went out.
        let start = Date(timeIntervalSince1970: 1_000_000)
        let changed: @Sendable () -> Date? = { start.addingTimeInterval(3) }
        let alive = FakeClock()
        let lines = (0..<40).map { _ in ": keep-alive" } + answer
        let talking = client(streaming(lines, after: 10, clock: alive), watch: alive.watch(lastDisruption: changed))
        let response = try await within { try await talking.chat(request) }
        XCTAssertEqual(response.message["content"], "Working on it.")

        let dead = FakeClock()
        let silent = client(streaming([], clock: dead, never: true), watch: dead.watch(lastDisruption: changed))
        do {
            _ = try await within { try await silent.chat(request) }
            XCTFail("expected the dead connection to be noticed")
        } catch let error as ModelError {
            XCTAssertEqual(error.message, StreamWatch.quietMessage)
            XCTAssertLessThan(dead.count, 30)
        }
    }

    func testStoppingWhileStreamingIsACancellationNotAFailure() async throws {
        let clock = FakeClock()
        let waiting = client(streaming([], clock: clock, never: true), watch: clock.watch())
        let task = Task { [waiting, request] in try await waiting.chat(request) }
        while clock.count < 3 { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        do {
            _ = try await within { try await task.value }
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }
}

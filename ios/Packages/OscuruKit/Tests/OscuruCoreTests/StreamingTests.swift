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

/// One event as Claude streams it: its name, then its data.
private func event(_ type: String, _ members: [String: JSONValue] = [:]) -> [String] {
    var data = members
    data["type"] = .string(type)
    return ["event: \(type)", "data: \(JSONValue.object(data).text())", ""]
}

private func noUsualTransport(_ request: HTTPRequest) async throws -> HTTPResponse {
    XCTFail("not streamed")
    return HTTPResponse(status: 500, body: Data())
}

private func client(_ stream: @escaping HTTPStreamTransport, watch: StreamWatch = StreamWatch(), onBalance: (@Sendable (Double) -> Void)? = nil) -> OscuruServer {
    OscuruServer(
        token: "app-transaction-jws", offered: [ModelInfo(id: "claude-opus-5-5", name: "Claude Opus 5.5", promptPrice: 4, completionPrice: 20, maxOutput: 128_000)],
        transport: noUsualTransport, stream: stream, watch: watch, onBalance: onBalance)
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

private let request = ChatRequest(model: "claude-opus-5-5", messages: [["role": "user", "content": "hi"]], tools: [Prompt.tool])

final class StreamingTests: XCTestCase {

    /// An answer as Claude streams it through Oscuru's server: thinking with its signature, words,
    /// a script in pieces, the token counts at both ends, and the server's charge last.
    private var answer: [String] {
        [
            event("message_start", [
                "message": ["id": "msg_1", "model": "claude-opus-5-5", "role": "assistant", "content": [], "usage": ["input_tokens": 200, "cache_creation_input_tokens": 1800, "cache_read_input_tokens": 10000, "output_tokens": 1]],
            ]),
            event("content_block_start", ["index": 0, "content_block": ["type": "thinking", "thinking": "", "signature": ""]]),
            event("content_block_delta", ["index": 0, "delta": ["type": "thinking_delta", "thinking": "Look "]]),
            event("content_block_delta", ["index": 0, "delta": ["type": "thinking_delta", "thinking": "first."]]),
            event("content_block_delta", ["index": 0, "delta": ["type": "signature_delta", "signature": "sig-1"]]),
            event("content_block_stop", ["index": 0]),
            event("ping"),
            event("content_block_start", ["index": 1, "content_block": ["type": "text", "text": ""]]),
            event("content_block_delta", ["index": 1, "delta": ["type": "text_delta", "text": "Working "]]),
            event("content_block_delta", ["index": 1, "delta": ["type": "text_delta", "text": "on it."]]),
            event("content_block_stop", ["index": 1]),
            event("content_block_start", ["index": 2, "content_block": ["type": "tool_use", "id": "toolu_1", "name": "execute_edit_script", "input": [:]]]),
            event("content_block_delta", ["index": 2, "delta": ["type": "input_json_delta", "partial_json": "{\"co"]]),
            event("content_block_delta", ["index": 2, "delta": ["type": "input_json_delta", "partial_json": "de\":\"1\"}"]]),
            event("content_block_stop", ["index": 2]),
            event("message_delta", ["delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 80]]),
            event("message_stop"),
            event("charge", ["cost": 0.0123, "balance": 2.4877]),
        ].flatMap { $0 }
    }

    func testAStreamedAnswerIsPutBackTogetherAsItWouldHaveCome() async throws {
        let requests = Requests()
        let balances = Balances()
        let streamed = client(streaming(answer, requests: requests), onBalance: { balances.add($0) })
        let response = try await within { try await streamed.chat(request) }
        XCTAssertEqual(response.id, "msg_1")
        XCTAssertEqual(response.model, "claude-opus-5-5")
        XCTAssertEqual(response.usage, Usage(promptTokens: 12000, completionTokens: 80, cost: 0.0123), "every token the request held, and what the server charged")
        XCTAssertEqual(balances.all, [2.4877])
        let message = response.message
        XCTAssertEqual(message["role"], "assistant")
        XCTAssertEqual(message["content"], "Working on it.")
        XCTAssertEqual(
            message["blocks"],
            [
                ["type": "thinking", "thinking": "Look first.", "signature": "sig-1"], ["type": "text", "text": "Working on it."],
                ["type": "tool_use", "id": "toolu_1", "name": "execute_edit_script", "input": ["code": "1"]],
            ], "what Claude wrote, whole, to go back to it unchanged")
        let calls = Conversation(
            [TranscriptEntry(id: "a", date: Date(), body: .assistant(.init(message: Agent.normalized(message), model: response.model, usage: response.usage)))]
        ).pendingCalls
        XCTAssertEqual(calls, [ToolCall(id: "toolu_1", name: "execute_edit_script", arguments: "{\"code\":\"1\"}")])

        let sent = requests.all[0]
        XCTAssertEqual(sent.url, "https://oscuru-server.marcocr.workers.dev/v1/messages")
        XCTAssertEqual(sent.headers["Authorization"], "Bearer app-transaction-jws")
        XCTAssertEqual(sent.headers["anthropic-version"], "2026-10-21")
        XCTAssertEqual(sent.headers["anthropic-beta"], "thinking-binding-controls-2026-08-01")
        let body = try XCTUnwrap(JSONValue(text: String(decoding: sent.body ?? Data(), as: UTF8.self)))
        XCTAssertEqual(body["stream"], true)
        XCTAssertEqual(body["max_tokens"], 128_000, "the model's longest answer: no limit of the app's own")
        XCTAssertEqual(body["thinking"], ["type": "adaptive", "block_binding": ["prefix_mismatch_behavior": "drop_block"]])
        XCTAssertEqual(body["tool_choice"], ["type": "auto", "disable_parallel_tool_use": true])
        XCTAssertEqual(body["tools"], [Prompt.tool])
    }

    func testWordsAloneAndThinkingThatDoesNotShow() async throws {
        let lines = [
            event("message_start", ["message": ["id": "msg_2", "model": "claude-opus-5-5", "usage": ["input_tokens": 10, "output_tokens": 1]]]),
            event("content_block_start", ["index": 0, "content_block": ["type": "thinking", "thinking": "", "signature": ""]]),
            event("content_block_delta", ["index": 0, "delta": ["type": "signature_delta", "signature": "opaque=="]]),
            event("content_block_start", ["index": 1, "content_block": ["type": "text", "text": ""]]),
            event("content_block_start", ["index": 2, "content_block": ["type": "text", "text": ""]]),
            event("content_block_delta", ["index": 2, "delta": ["type": "text_delta", "text": "Done."]]),
            event("message_delta", ["delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 5]]),
            event("message_stop"),
        ].flatMap { $0 }
        let words = client(streaming(lines))
        let response = try await within { try await words.chat(request) }
        XCTAssertEqual(response.message["blocks"], [["type": "thinking", "thinking": "", "signature": "opaque=="], ["type": "text", "text": "Done."]], "empty words are left out")
        XCTAssertEqual(response.message["content"], "Done.")
        XCTAssertNil(response.message["tool_calls"])
        XCTAssertEqual(response.usage, Usage(promptTokens: 10, completionTokens: 5, cost: nil), "no charge event: the server did not say")
    }

    func testARefusalIsAFailureThatWasPaidFor() async throws {
        let lines = [
            event("message_start", ["message": ["id": "msg_3", "model": "claude-opus-5-5", "usage": ["input_tokens": 900, "output_tokens": 1]]]),
            event("content_block_start", ["index": 0, "content_block": ["type": "text", "text": ""]]),
            event("content_block_delta", ["index": 0, "delta": ["type": "text_delta", "text": "Sure, let me"]]),
            event("message_delta", ["delta": ["stop_reason": "refusal"], "usage": ["output_tokens": 4]]),
            event("message_stop"),
            event("charge", ["cost": 0.0019, "balance": 1.5]),
        ].flatMap { $0 }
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
    }

    func testErrorsBeforeAndDuringTheStreamAreClassed() async throws {
        func failure(_ transport: @escaping HTTPStreamTransport) async -> ModelError? {
            do {
                _ = try await within { try await client(transport).chat(request) }
                return nil
            } catch {
                return error as? ModelError
            }
        }
        let broke = await failure(streaming(status: 402, ["{\"type\":\"error\",\"error\":{\"type\":\"billing_error\",\"message\":\"Out of credits.\"}}"]))
        XCTAssertEqual(broke, ModelError(.payment, "Out of credits.", status: 402))
        XCTAssertFalse(broke?.isTransient ?? true)

        let started = event("message_start", ["message": ["id": "m", "usage": ["input_tokens": 1]]])
        let midway = await failure(streaming(started + event("error", ["error": ["type": "overloaded_error", "message": "Overloaded"]])))
        XCTAssertEqual(midway?.kind, .server)
        XCTAssertEqual(midway?.message, "Overloaded")
        XCTAssertTrue(midway?.isTransient ?? false)

        let cut = await failure(streaming(started + event("content_block_delta", ["index": 0, "delta": ["type": "text_delta", "text": "Wor"]])))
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
        let lines = (0..<40).flatMap { _ in event("ping") } + answer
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

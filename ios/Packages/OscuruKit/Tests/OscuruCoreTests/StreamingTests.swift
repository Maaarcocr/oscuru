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

private let request = ChatRequest(model: "openai/gpt-6.2-sol", messages: [["role": "user", "content": "hi"]], tools: [Prompt.tool])

final class StreamingTests: XCTestCase {

    /// An answer as the server streams it: reasoning with its signature, words, a script in pieces,
    /// the usage in a chunk of its own, and after the end, what the server charged.
    private var answer: [String] {
        [
            ": keep-alive",
            "",
            data(["id": "gen-1", "model": "gpt-6.2-sol", "choices": [["delta": ["role": "assistant", "content": ""]]]]),
            data(["choices": [["delta": ["reasoning": "Look ", "reasoning_details": [["type": "reasoning.text", "text": "Look ", "index": 0, "format": "anthropic-claude-v1"]]]]]]),
            data(["choices": [["delta": ["reasoning": "first.", "reasoning_details": [["type": "reasoning.text", "text": "first.", "index": 0]]]]]]),
            data(["choices": [["delta": ["reasoning_details": [["type": "reasoning.text", "signature": "sig-1", "index": 0]]]]]]),
            data(["choices": [["delta": ["content": "Working "]]]]),
            data(["choices": [["delta": ["content": "on it."]]]]),
            data(["choices": [["delta": ["tool_calls": [["index": 0, "id": "call-1", "type": "function", "function": ["name": "execute_edit_script", "arguments": "{\"co"]]]]]]]),
            data(["choices": [["delta": ["tool_calls": [["index": 0, "function": ["arguments": "de\":\"1\"}"]]]]]]]),
            ": keep-alive",
            data(["choices": [["delta": [:], "finish_reason": "tool_calls"]]]),
            data(["choices": [], "usage": ["prompt_tokens": 12000, "completion_tokens": 80, "prompt_tokens_details": ["cached_tokens": 10000]]]),
            "data: [DONE]",
            "",
            data(["type": "charge", "cost": 0.0123, "balance": 2.4877]),
        ]
    }

    func testAStreamedAnswerIsPutBackTogetherAsItWouldHaveCome() async throws {
        let requests = Requests()
        let balances = Balances()
        let streamed = client(streaming(answer, requests: requests), onBalance: { balances.add($0) })
        let response = try await within { try await streamed.chat(request) }
        XCTAssertEqual(response.id, "gen-1")
        XCTAssertEqual(response.model, "gpt-6.2-sol", "the model that answered, whichever the server chose")
        XCTAssertEqual(response.usage, Usage(promptTokens: 12000, completionTokens: 80, cost: 0.0123), "what the server charged, read past the end")
        XCTAssertEqual(balances.all, [2.4877])
        let message = response.message
        XCTAssertEqual(message["role"], "assistant")
        XCTAssertEqual(message["content"], "Working on it.")
        XCTAssertEqual(message["reasoning"], "Look first.")
        XCTAssertEqual(message["reasoning_details"], [["type": "reasoning.text", "text": "Look first.", "signature": "sig-1", "index": 0, "format": "anthropic-claude-v1"]])
        let calls = Conversation(
            [TranscriptEntry(id: "a", date: Date(), body: .assistant(.init(message: Agent.normalized(message), model: response.model, usage: response.usage)))]
        ).pendingCalls
        XCTAssertEqual(calls, [ToolCall(id: "call-1", name: "execute_edit_script", arguments: "{\"code\":\"1\"}")])
        let sent = requests.all[0]
        XCTAssertEqual(sent.url, "https://api.oscuru.com/v1/chat/completions")
        XCTAssertEqual(sent.headers["Authorization"], "Bearer app-transaction-jws")
        let body = try XCTUnwrap(JSONValue(text: String(decoding: sent.body ?? Data(), as: UTF8.self)))
        XCTAssertEqual(body["stream"], true)
        XCTAssertEqual(body["model"], "openai/gpt-6.2-sol", "the model the server named, sent as it is")
        XCTAssertEqual(body["stream_options"], ["include_usage": true])
        XCTAssertNil(body["max_tokens"], "no limit of the app's own")
        XCTAssertEqual(body["tools"], [Prompt.tool])
        XCTAssertEqual(body["tool_choice"], "auto")
        XCTAssertEqual(body["parallel_tool_calls"], false)
    }

    func testEncryptedReasoningComesBackWholeAndWordsAlone() async throws {
        let lines = [
            data(["choices": [["delta": ["reasoning_details": [["type": "reasoning.encrypted", "data": "opaque==", "id": "r1", "index": 0]]]]]]),
            data(["choices": [["delta": ["content": "Done."], "finish_reason": "stop"]]]),
            "data: [DONE]",
        ]
        let words = client(streaming(lines))
        let response = try await within { try await words.chat(request) }
        XCTAssertEqual(response.message["reasoning_details"], [["type": "reasoning.encrypted", "data": "opaque==", "id": "r1", "index": 0]])
        XCTAssertEqual(response.message["content"], "Done.")
        XCTAssertNil(response.message["tool_calls"])
        XCTAssertNil(response.usage)
    }

    func testARefusalIsAFailureThatWasPaidFor() async throws {
        let lines = [
            data(["choices": [["delta": ["content": "Sure, let me"]]]]),
            data(["choices": [["delta": [:], "finish_reason": "content_filter"]]]),
            data(["choices": [], "usage": ["prompt_tokens": 900, "completion_tokens": 4]]),
            "data: [DONE]",
            data(["type": "charge", "cost": 0.0019, "balance": 1.5]),
        ]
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

        let midway = await failure(
            streaming([
                data(["choices": [["delta": ["content": "Wor"]]]]),
                data(["error": ["code": 502, "message": "Provider disconnected unexpectedly"], "choices": [["delta": ["content": ""], "finish_reason": "error"]]]),
            ]))
        XCTAssertEqual(midway?.kind, .server)
        XCTAssertEqual(midway?.message, "Provider disconnected unexpectedly")
        XCTAssertTrue(midway?.isTransient ?? false)

        let cut = await failure(streaming([data(["choices": [["delta": ["content": "Wor"]]]])]))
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

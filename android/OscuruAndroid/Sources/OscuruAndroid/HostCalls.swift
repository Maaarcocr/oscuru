import CAndroidHost
import Foundation
import OscuruCore

/// What Swift asks of the Kotlin host and waits for: an HTTP request, Google's sign-in, a Google
/// Play purchase. Each call is a JSON object with a `call` name (and bytes beside it, a request's
/// body), sent to Kotlin's `Oscuru.call`; Kotlin answers with one or more replies to the same id
/// (`Oscuru.reply`), the last marked `"last": true`, or one with `"error"`.
public final class HostCalls: @unchecked Sendable {
    public static let shared = HostCalls()

    public struct Reply: Sendable {
        public var json: [String: JSONValue]
        public var body: Data?
    }

    /// What the host said went wrong; `cancelled` when the person backed out of a sheet.
    public struct Failure: LocalizedError {
        public var message: String
        public var cancelled: Bool
        public var errorDescription: String? { message }
    }

    private let lock = NSLock()
    private var next: Int32 = 1
    /// What to do with each reply of a call: an error, a reply, and whether it is the last.
    private var waiting: [Int32: (Result<Reply, Error>, Bool) -> Void] = [:]

    /// Sends a call, and hands back its replies as they come.
    public func stream(_ call: [String: JSONValue], body: Data? = nil) -> AsyncThrowingStream<Reply, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Reply.self)
        let id = send(call, body: body) { result, last in
            switch result {
            case .success(let reply):
                continuation.yield(reply)
                if last { continuation.finish() }
            case .failure(let error):
                continuation.finish(throwing: error)
            }
        }
        // A call given up on (a request stopped) is given up on by Kotlin too.
        continuation.onTermination = { [weak self] reason in
            guard case .cancelled = reason, let self else { return }
            self.lock.withLock { _ = self.waiting.removeValue(forKey: id) }
            let cancel = Data(#"{"call":"cancel","id":\#(id)}"#.utf8)
            cancel.withUnsafeBytes { oscuru_host_call(0, $0.bindMemory(to: CChar.self).baseAddress, $0.count, nil, 0) }
        }
        return stream
    }

    /// Sends a call and waits for its one reply.
    public func once(_ call: [String: JSONValue], body: Data? = nil) async throws -> Reply {
        for try await reply in stream(call, body: body) { return reply }
        throw Failure(message: "The host did not answer", cancelled: false)
    }

    /// Sends a call and blocks this thread until its one reply: for work that must answer where it
    /// is asked (a model run inside a render). The call goes out from this thread and Kotlin answers
    /// it from one of its own, so nothing it waits for needs a thread of Swift's concurrency pool;
    /// never call it from the main thread, which Kotlin may need.
    public func wait(_ call: [String: JSONValue], body: Data? = nil) throws -> Reply {
        guard !Thread.isMainThread else { throw Failure(message: "a host call waited on from the main thread", cancelled: false) }
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        send(call, body: body) { result, _ in
            guard answer.result == nil else { return }
            answer.result = result
            done.signal()
        }
        done.wait()
        return try answer.result!.get()
    }

    private final class Answer: @unchecked Sendable {
        var result: Result<Reply, Error>?
    }

    /// Sends a call from this thread; `handle` gets each reply, on the thread Kotlin answers from.
    @discardableResult
    private func send(_ call: [String: JSONValue], body: Data?, _ handle: @escaping (Result<Reply, Error>, Bool) -> Void) -> Int32 {
        let id = lock.withLock {
            let id = next
            next = next == Int32.max ? 1 : next + 1
            waiting[id] = handle
            return id
        }
        let json = (try? JSONEncoder().encode(JSONValue.object(call))) ?? Data("{}".utf8)
        json.withUnsafeBytes { text in
            let text = text.bindMemory(to: CChar.self)
            if let body {
                body.withUnsafeBytes { bytes in
                    oscuru_host_call(id, text.baseAddress, text.count, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
                }
            } else {
                oscuru_host_call(id, text.baseAddress, text.count, nil, 0)
            }
        }
        #if !os(Android)
        reply(id, json: Data(#"{"error":"no Android host here","last":true}"#.utf8), body: nil)
        #endif
        return id
    }

    /// A reply from Kotlin.
    func reply(_ id: Int32, json: Data, body: Data?) {
        let object = (try? JSONDecoder().decode(JSONValue.self, from: json))?.objectValue ?? [:]
        let last = object["last"] == .bool(true) || object["error"] != nil
        let handle = lock.withLock { last ? waiting.removeValue(forKey: id) : waiting[id] }
        guard let handle else { return }
        if let message = object["error"]?.stringValue {
            handle(.failure(Failure(message: message, cancelled: object["cancelled"] == .bool(true))), true)
            return
        }
        handle(.success(Reply(json: object, body: body)), last)
    }
}

@_cdecl("oscuru_swift_reply")
public func oscuruReply(_ id: Int32, _ json: UnsafePointer<UInt8>, _ length: Int, _ body: UnsafePointer<UInt8>?, _ bodyLength: Int) {
    let text = Data(bytes: json, count: length)
    let bytes = body.map { Data(bytes: $0, count: bodyLength) }
    HostCalls.shared.reply(id, json: text, body: bytes)
}

// MARK: HTTP through Android's own stack

/// Oscuru's server reached through Android's HTTP client (the system's certificates, proxy and
/// network), whole or line by line.
public enum AndroidHTTP {
    private static func call(_ request: HTTPRequest, stream: Bool) -> [String: JSONValue] {
        [
            "call": .string("http"), "method": .string(request.method), "url": .string(request.url),
            "headers": .object(request.headers.mapValues { .string($0) }), "stream": .bool(stream),
        ]
    }

    public static let transport: HTTPTransport = { request in
        let reply = try await HostCalls.shared.once(call(request, stream: false), body: request.body)
        guard let status = reply.json["status"]?.doubleValue else { throw ModelError(.network, "No answer from Oscuru's server") }
        return HTTPResponse(status: Int(status), body: reply.body ?? Data())
    }

    public static let stream: HTTPStreamTransport = { request, progress in
        let replies = HostCalls.shared.stream(call(request, stream: true), body: request.body)
        var iterator = replies.makeAsyncIterator()
        // The first reply is the status, once the request is sent; then the body's lines.
        guard let first = try await iterator.next(), let status = first.json["status"]?.doubleValue else {
            throw ModelError(.network, "No answer from Oscuru's server")
        }
        progress()
        let lines = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    while let reply = try await iterator.next() {
                        if let line = reply.json["line"]?.stringValue { continuation.yield(line) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: ModelError(.network, error.localizedDescription))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return HTTPStreamResponse(status: Int(status), lines: lines)
    }
}

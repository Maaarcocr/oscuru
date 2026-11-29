import Foundation

/// A plain HTTP exchange. The app supplies one backed by URLSession; tests supply their own.
public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    public var url: String
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, url: String, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

public typealias HTTPTransport = @Sendable (HTTPRequest) async throws -> HTTPResponse

/// A response whose body is read as it arrives: its status, and its lines one by one.
public struct HTTPStreamResponse: Sendable {
    public var status: Int
    public var lines: AsyncThrowingStream<String, Error>

    public init(status: Int, lines: AsyncThrowingStream<String, Error>) {
        self.status = status
        self.lines = lines
    }
}

/// Sends a request and hands back its body line by line. `progress` is called while the request
/// itself is being uploaded (a request with pictures takes a while), so the upload counts as the
/// connection being alive.
public typealias HTTPStreamTransport = @Sendable (HTTPRequest, _ progress: @escaping @Sendable () -> Void) async throws -> HTTPStreamResponse

/// How a streamed request notices that its connection died without saying so. iOS suspends the
/// app when it leaves the screen without a background task, and the network can change under
/// it (Wi-Fi to cellular); a connection cut that way often never reports an error, and the
/// request would wait for ever. So after either (the app suspended, which shows as a long gap
/// between two looks of the watch, or the network changing, which the app reports), the
/// connection has `grace` seconds to show it is alive (any byte: the answer, or the keep-alive
/// pings Claude's stream sends); if it does not, the request fails as a network failure and is sent again.
///
/// Nothing else ends a request: there is no limit on how long the model may think or write.
public struct StreamWatch: Sendable {
    /// How often the watch looks, in seconds.
    public var tick: Double
    /// A gap between two looks longer than this means the app was suspended in between.
    public var suspendedAfter: Double
    /// How long a connection has to show it is alive after the app was suspended or the network changed.
    public var grace: Double
    /// When the network last changed, as the app saw it.
    public var lastDisruption: @Sendable () -> Date?
    public var now: @Sendable () -> Date
    public var sleep: @Sendable (Double) async throws -> Void

    public init(
        tick: Double = 1, suspendedAfter: Double = 15, grace: Double = 20, lastDisruption: @escaping @Sendable () -> Date? = { nil },
        now: @escaping @Sendable () -> Date = { Date() }, sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.tick = tick
        self.suspendedAfter = suspendedAfter
        self.grace = grace
        self.lastDisruption = lastDisruption
        self.now = now
        self.sleep = sleep
    }

    static let quietMessage = "The connection went quiet after the app was away or the network changed; sending again"

    /// When the connection last showed it was alive.
    final class Activity: @unchecked Sendable {
        private let lock = NSLock()
        private var latest: Date

        init(_ date: Date) { latest = date }

        func touch(_ date: Date) {
            lock.lock()
            latest = max(latest, date)
            lock.unlock()
        }

        var last: Date {
            lock.lock()
            defer { lock.unlock() }
            return latest
        }
    }

    /// Returns only by throwing: a network failure once the connection is found dead, or the
    /// cancellation that ends it when the request is over.
    func watch(_ activity: Activity) async throws {
        var previous = now()
        var disruption: Date?
        while true {
            try await sleep(tick)
            try Task.checkCancellation()
            let current = now()
            if current.timeIntervalSince(previous) > suspendedAfter { disruption = current }
            previous = current
            if let reported = lastDisruption(), reported > (disruption ?? .distantPast), reported > activity.last { disruption = reported }
            guard let since = disruption else { continue }
            if activity.last >= since {
                disruption = nil
            } else if current.timeIntervalSince(since) > grace {
                throw ModelError(.network, StreamWatch.quietMessage)
            }
        }
    }
}

public struct ModelError: Error, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case unauthorized, payment, rateLimit, badRequest, server, network, invalidResponse
        /// The model declined to answer: Claude's safeguards, or the model itself.
        case refused
    }

    public let kind: Kind
    public let message: String
    public let status: Int?
    /// What the failed request cost, when it was charged anyway (a refusal is).
    public let usage: Usage?

    public init(_ kind: Kind, _ message: String, status: Int? = nil, usage: Usage? = nil) {
        self.kind = kind
        self.message = message
        self.status = status
        self.usage = usage
    }

    static func kind(forStatus status: Int) -> Kind {
        switch status {
        case 401, 403: return .unauthorized
        case 402: return .payment
        case 429: return .rateLimit
        case 500...: return .server
        default: return .badRequest
        }
    }

    /// The kind of an error Claude's stream reports, by Anthropic's name for it.
    static func kind(forType type: String?) -> Kind {
        switch type {
        case "authentication_error", "permission_error": return .unauthorized
        case "billing_error": return .payment
        case "rate_limit_error": return .rateLimit
        case "invalid_request_error", "request_too_large", "not_found_error": return .badRequest
        default: return .server
        }
    }
}

extension ModelError {
    /// Whether the request was too long for the model: the conversation needs a summary.
    public var isContextOverflow: Bool { ModelError.matches(message, ModelError.overflowPatterns) }

    /// Whether the failure usually passes by itself, so the same request is worth sending again:
    /// a dropped connection, a busy or failing server, a rate limit. Not being verified, no
    /// credit, or a request the model refuses are not.
    public var isTransient: Bool {
        guard !isContextOverflow else { return false }
        switch kind {
        case .network, .server, .rateLimit, .invalidResponse: return true
        case .unauthorized, .payment, .badRequest: return ModelError.matches(message, ModelError.transientPatterns)
        case .refused: return false
        }
    }

    static func matches(_ text: String, _ patterns: [String]) -> Bool {
        patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    // After pi's lists of provider wording (packages/ai/src/utils/retry.ts and overflow.ts).
    static let transientPatterns = [
        "overloaded", "server_busy", "currently experiencing high demand", "at capacity", "rate.?limit", "too many requests",
        "(^|[^a-z0-9])(429|500|502|503|504|520|524|525|529)([^a-z0-9]|$)", "temporarily unavailable", "service.?unavailable",
        "provider returned error", "upstream", "internal.?error", "server.?error", "connection", "network", "timed? ?out", "socket",
        "stream was interrupted",
    ]

    static let overflowPatterns = [
        "prompt (is )?too long", "request_too_large", "exceeds the context window", "maximum context length", "context window exceeded",
        "input token count.*exceeds the maximum", "context[_ ]length[_ ]exceeded", "too many tokens", "token limit exceeded",
        "longer than the model'?s context length", "reduce the length of the messages",
    ]
}

public struct Usage: Codable, Equatable, Sendable {
    /// Every token the request held: read fresh, written to the prompt cache, or read from it.
    public var promptTokens: Int
    public var completionTokens: Int
    /// What the request was charged, in US dollars of credit, as Oscuru's server reported it.
    public var cost: Double?

    public init(promptTokens: Int, completionTokens: Int, cost: Double?) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cost = cost
    }
}

/// What the assistant asks the model: the conversation in the Chat Completions shape the
/// transcript keeps (`Conversation.messages`), and the tools in Anthropic's (`Prompt.tool`).
/// `MessagesAPI` turns it into what Claude reads.
public struct ChatRequest: Sendable {
    public var model: String
    public var messages: [JSONValue]
    public var tools: [JSONValue]

    public init(model: String, messages: [JSONValue], tools: [JSONValue]) {
        self.model = model
        self.messages = messages
        self.tools = tools
    }
}

public struct ChatResponse: Sendable {
    public var id: String
    public var model: String
    /// The assistant message: its words and its script for the app, and in `blocks` everything
    /// Claude wrote exactly as it wrote it, which goes back to it unchanged.
    public var message: JSONValue
    public var usage: Usage?

    public init(id: String, model: String, message: JSONValue, usage: Usage?) {
        self.id = id
        self.model = model
        self.message = message
        self.usage = usage
    }
}

/// The only thing the agent needs from a model provider. Swapping the provider is a new conformance.
public protocol ModelClient: Sendable {
    func chat(_ request: ChatRequest) async throws -> ChatResponse
}

public struct ModelInfo: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// US dollars per million tokens.
    public var promptPrice: Double
    public var completionPrice: Double
    /// How many tokens a request can hold.
    public var contextLength: Int?
    /// How many tokens one answer can hold: the only limit on an answer.
    public var maxOutput: Int?

    public init(id: String, name: String, promptPrice: Double, completionPrice: Double, contextLength: Int? = nil, maxOutput: Int? = nil) {
        self.id = id
        self.name = name
        self.promptPrice = promptPrice
        self.completionPrice = completionPrice
        self.contextLength = contextLength
        self.maxOutput = maxOutput
    }
}

/// Oscuru's server (`server/` in this repository): the only place the app talks to a model, and
/// where its credits are kept. Every request carries the app transaction StoreKit gives the app,
/// signed by Apple, which says whose credits it is: the person's Apple ID, on any device.
public struct OscuruServer: ModelClient {
    public static let base = "https://oscuru-server.marcocr.workers.dev"
    /// An answer's length when the server's model list has not said: Claude streams far longer ones.
    static let fallbackMaxOutput = 64_000

    let base: String
    /// The app transaction's signed form (JWS), or nil before StoreKit has given one.
    let token: String?
    /// The models on offer, for the longest answer each can write.
    let offered: [ModelInfo]
    let transport: HTTPTransport
    /// When given, answers are streamed: read as they are written, so a dead connection can be
    /// told from a model that is still thinking. Without it the answer is read whole.
    let stream: HTTPStreamTransport?
    let watch: StreamWatch
    /// Told the credit left after every request that was charged.
    let onBalance: (@Sendable (Double) -> Void)?

    public init(
        base: String = OscuruServer.base, token: String?, offered: [ModelInfo] = [], transport: @escaping HTTPTransport, stream: HTTPStreamTransport? = nil,
        watch: StreamWatch = StreamWatch(), onBalance: (@Sendable (Double) -> Void)? = nil
    ) {
        self.base = base
        self.token = token
        self.offered = offered
        self.transport = transport
        self.stream = stream
        self.watch = watch
        self.onBalance = onBalance
    }

    var headers: [String: String] {
        var headers = ["Content-Type": "application/json", "anthropic-version": MessagesAPI.version, "anthropic-beta": MessagesAPI.betas]
        if let token { headers["Authorization"] = "Bearer \(token)" }
        return headers
    }

    /// The longest answer `model` can write.
    func maxOutput(of model: String) -> Int { offered.first { $0.id == model }?.maxOutput ?? OscuruServer.fallbackMaxOutput }

    func request(_ method: String, _ path: String, body: JSONValue? = nil) -> HTTPRequest {
        HTTPRequest(method: method, url: base + path, headers: headers, body: body.map { Data($0.text().utf8) })
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        do {
            return try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ModelError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw ModelError(.network, error.localizedDescription)
        }
    }

    /// A JSON answer, or the error the server (in Anthropic's shape) reported.
    func json(_ method: String, _ path: String, body: JSONValue? = nil) async throws -> JSONValue {
        let response = try await send(request(method, path, body: body))
        let json = (try? JSONDecoder().decode(JSONValue.self, from: response.body)) ?? .null
        guard (200..<300).contains(response.status) else { throw OscuruServer.failure(status: response.status, json) }
        return json
    }

    static func failure(status: Int, _ json: JSONValue) -> ModelError {
        ModelError(ModelError.kind(forStatus: status), json["error"]?["message"]?.stringValue ?? "Oscuru's server answered \(status)", status: status)
    }

    public func chat(_ request: ChatRequest) async throws -> ChatResponse {
        // Failures are not retried here: the agent's loop tries again, and says so on screen.
        let http = self.request("POST", "/v1/messages", body: MessagesAPI.body(request, maxTokens: maxOutput(of: request.model)))
        if let stream { return try await streamed(http, model: request.model, stream) }
        let response = try await send(http)
        guard (200..<300).contains(response.status) else {
            throw OscuruServer.failure(status: response.status, (try? JSONDecoder().decode(JSONValue.self, from: response.body)) ?? .null)
        }
        var answer = ChatStream(model: request.model)
        for line in String(decoding: response.body, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) { try answer.read(String(line)) }
        return try finished(answer)
    }

    /// The answer once the stream has ended: complete, or a dropped connection to send again.
    func finished(_ answer: ChatStream) throws -> ChatResponse {
        if let balance = answer.balance { onBalance?(balance) }
        guard answer.isComplete else { throw ModelError(.network, "The stream was interrupted before the answer was complete") }
        return try answer.response()
    }

    /// The models on offer, the default first.
    public func models() async throws -> [ModelInfo] {
        (try await json("GET", "/v1/models")["data"]?.arrayValue ?? []).compactMap { entry in
            guard let id = entry["id"]?.stringValue else { return nil }
            return ModelInfo(
                id: id, name: entry["name"]?.stringValue ?? id, promptPrice: entry["price"]?["input"]?.doubleValue ?? 0,
                completionPrice: entry["price"]?["output"]?.doubleValue ?? 0, contextLength: entry["context_window"]?.doubleValue.map { Int($0) },
                maxOutput: entry["max_output"]?.doubleValue.map { Int($0) })
        }
    }

    /// The credit left, in US dollars.
    public func balance() async throws -> Double {
        guard let balance = try await json("GET", "/v1/balance")["balance"]?.doubleValue else { throw ModelError(.invalidResponse, "Oscuru's server sent no balance") }
        return balance
    }

    /// Hands a purchase StoreKit made (its signed form) to the server, which adds its credit once
    /// however often it is sent. Returns the credit left.
    public func redeem(transaction: String) async throws -> Double {
        guard let balance = try await json("POST", "/v1/purchases", body: ["transaction": .string(transaction)])["balance"]?.doubleValue else {
            throw ModelError(.invalidResponse, "Oscuru's server sent no balance")
        }
        return balance
    }

    /// What a request cost: what the server charged, or, when it did not say, its tokens at the model's prices.
    public static func cost(of usage: Usage, model: ModelInfo?) -> Double {
        if let cost = usage.cost, cost.isFinite { return cost }
        guard let model else { return 0 }
        return (Double(usage.promptTokens) * model.promptPrice + Double(usage.completionTokens) * model.completionPrice) / 1e6
    }
}

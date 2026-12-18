import Foundation
import OscuruCore
import OscuruFlow

/// Who the person is on Android: their Google account. They sign in with Google once (the host's
/// Credential Manager); the ID token Google gives is traded at Oscuru's server for a session token of
/// its own (server/README.md, Android), kept in the app's folder and sent with every request from
/// then on. The same Google account on a new phone has the same credits.
public final class GoogleIdentity: Identity, @unchecked Sendable {
    private struct Session: Codable {
        var token: String
        var account: String
    }

    private let file: URL
    private let server: ServerAccess
    private let lock = NSLock()

    public init(folder: URL, server: ServerAccess) {
        file = folder.appending(path: "google-session.json")
        self.server = server
    }

    private var saved: Session? {
        get { lock.withLock { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Session.self, from: $0) } } }
        set {
            lock.withLock {
                if let newValue, let data = try? JSONEncoder().encode(newValue) {
                    try? data.write(to: file, options: .atomic)
                } else {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    /// The account signed in, as the server names it (`google:<sub>`); nil before signing in.
    public var account: String? { saved?.account }

    /// The session kept, or one from Google without asking: an account the person already let Oscuru
    /// use signs in by itself.
    public func current() async throws -> Known {
        if let session = saved { return Known(token: session.token, user: session.account) }
        return try await signIn(interactive: false)
    }

    /// Google's sheet: the person picks their account (and agrees, the first time).
    public func verify() async throws -> Known {
        try await signIn(interactive: true)
    }

    private func signIn(interactive: Bool) async throws -> Known {
        let reply = try await HostCalls.shared.once(["call": .string("signIn"), "interactive": .bool(interactive)])
        guard let idToken = reply.json["idToken"]?.stringValue else { throw HostCalls.Failure(message: "Google did not sign you in", cancelled: false) }
        let body = try JSONEncoder().encode(["idToken": idToken])
        let response = try await server.transport(
            HTTPRequest(method: "POST", url: server.base + "/v1/google/session", headers: ["content-type": "application/json"], body: body))
        let answer = (try? JSONDecoder().decode(JSONValue.self, from: response.body))?.objectValue ?? [:]
        guard response.status == 200, let token = answer["token"]?.stringValue, let account = answer["account"]?.stringValue else {
            let message = answer["error"]?.objectValue?["message"]?.stringValue ?? "Oscuru's server could not sign you in (\(response.status))"
            throw ModelError(.invalidResponse, message)
        }
        saved = Session(token: token, account: account)
        return Known(token: token, user: account)
    }
}

/// Credit packs through Google Play (the host's Play Billing). Each purchase names its buyer to Play
/// as the hash of their account, so the server can tell it is theirs; it is consumed once the server
/// has counted it, and one left unconsumed is handed over again at the next launch.
public final class PlayPurchases: PurchaseService, @unchecked Sendable {
    private let identity: GoogleIdentity

    public init(identity: GoogleIdentity) {
        self.identity = identity
    }

    private static func pending(_ reply: HostCalls.Reply) -> PendingPurchase? {
        guard let product = reply.json["product"]?.stringValue, let token = reply.json["token"]?.stringValue else { return nil }
        return PendingPurchase(productID: product, signed: token) {
            _ = try? await HostCalls.shared.once(["call": .string("consume"), "token": .string(token)])
        }
    }

    public func purchase(_ productID: String) async throws -> PurchaseOutcome {
        guard let account = identity.account else { throw HostCalls.Failure(message: "Sign in with Google to buy credits", cancelled: false) }
        let reply: HostCalls.Reply
        do {
            reply = try await HostCalls.shared.once(["call": .string("buy"), "product": .string(productID), "account": .string(account)])
        } catch let failure as HostCalls.Failure where failure.cancelled {
            return .cancelled
        }
        switch reply.json["outcome"]?.stringValue {
        case "purchased":
            guard let purchase = Self.pending(reply) else { throw HostCalls.Failure(message: "Google Play sent no purchase", cancelled: false) }
            return .purchased(purchase)
        case "pending": return .pending
        default: return .cancelled
        }
    }

    public func updates() -> AsyncStream<PendingPurchase> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    for try await reply in HostCalls.shared.stream(["call": .string("purchases")]) {
                        if let purchase = Self.pending(reply) { continuation.yield(purchase) }
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

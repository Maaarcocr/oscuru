import Foundation
import Observation
import OscuruCore
import Security
import StoreKit

/// Who pays for the assistant and with what: the person's Apple ID, its credits on Oscuru's server,
/// and the record of what it has cost. The model is the server's choice, never the person's.
///
/// There is no sign-up. StoreKit gives the app an app transaction signed by Apple, the same for one
/// Apple ID on every device and after reinstalling; every request carries it, and the server keeps
/// the credits that Apple ID bought (server/README.md). A request starts while there is credit;
/// nothing here limits what one costs.
@MainActor
@Observable
final class Account {
    /// The app transaction's signed form, once StoreKit has given it.
    private(set) var token: String?
    /// The Apple ID's identifier for this app: whose usage is recorded.
    private(set) var user: String?
    /// The credit left, in US dollars, as the server last said; nil until it has.
    private(set) var balance: Double?
    /// The model the server uses, as it last said: its name for the records, and when to summarize.
    private(set) var model: ModelInfo?
    private(set) var ledger = UsageLedger()

    /// Whether the person has allowed what the assistant needs: their words and pictures of the
    /// photo going to the AI model (Apple asks apps to have this before sharing personal data with
    /// an AI made by someone else). Asked once, before the first instruction; kept on this iPhone.
    private(set) var assistantAllowed: Bool
    private static let assistantAllowedKey = "assistant.allowed"
    /// Where that is kept; nil keeps it in memory only (UI tests ask every launch).
    private let defaults: UserDefaults?

    private let identity: Identity
    private let folder: URL?
    private let base: String
    private let transport: HTTPTransport
    /// Streams the model's answers; nil where answers come whole (the UI tests' scripted model).
    private let stream: HTTPStreamTransport?

    init(
        identity: Identity, folder: URL?, base: String = OscuruServer.base, transport: @escaping HTTPTransport, stream: HTTPStreamTransport? = nil,
        defaults: UserDefaults? = nil
    ) {
        self.identity = identity
        self.folder = folder
        self.defaults = defaults
        assistantAllowed = defaults?.bool(forKey: Account.assistantAllowedKey) ?? false
        self.base = base
        self.transport = transport
        self.stream = stream
        if let folder, let data = try? Data(contentsOf: folder.appending(path: "usage.json")), let saved = try? JSONDecoder().decode(UsageLedger.self, from: data) {
            ledger = saved
        }
    }

    /// Whether the App Store has said who the person is.
    var isVerified: Bool { token != nil }

    /// The person said yes to what the assistant sends.
    func allowAssistant() {
        assistantAllowed = true
        defaults?.set(true, forKey: Account.assistantAllowedKey)
    }

    /// Whether the assistant can be asked now: the person is known and has credit (or the balance
    /// has not come yet). Without credit the server would answer 402.
    var canUseAssistant: Bool { isVerified && (balance ?? 1) > 0 }

    /// The model the server names (its route on AI Gateway), sent with every request; its usual one
    /// until the server has said.
    var modelName: String { model?.id ?? OscuruServer.model }

    /// How many tokens a request may hold before older messages are summarized, as the server says.
    var contextWindow: Int? { model?.contextLength }

    func client() -> OscuruServer {
        OscuruServer(base: base, token: token, transport: transport, stream: stream, watch: Connection.watch, onBalance: { balance in Task { @MainActor in self.balance = balance } })
    }

    /// Asks StoreKit who the person is (once it has said, that holds), then the server for its
    /// model and the balance. Failures are left for the next request to report.
    func refresh() async {
        if token == nil, let known = try? await identity.current() {
            token = known.token
            user = known.user
        }
        let client = client()
        if let named = try? await client.model() { model = named }
        if isVerified, let left = try? await client.balance() { balance = left }
    }

    /// Asks the App Store again who the person is: it may ask them to sign in.
    func verify() async throws {
        let known = try await identity.verify()
        token = known.token
        user = known.user
        await refresh()
    }

    // MARK: Credits

    /// Hands a purchase to the server and, once it is recorded there, finishes it with StoreKit.
    /// One that does not get through stays unfinished, and StoreKit hands it over again.
    func deliver(_ purchase: VerificationResult<StoreKit.Transaction>) async throws {
        // Apple's signature is checked by the server, so what StoreKit could not check here goes too.
        let transaction = purchase.unsafePayloadValue
        guard CreditPack.ids.contains(transaction.productID) else { return }
        if token == nil { await refresh() }
        balance = try await client().redeem(transaction: purchase.jwsRepresentation)
        await transaction.finish()
    }

    /// Purchases the server may not have yet: those left unfinished (the app closed, or the server
    /// was out of reach), then each one as it comes (approved by a parent, bought on another device).
    func deliverPurchases() async {
        for await purchase in StoreKit.Transaction.unfinished { try? await deliver(purchase) }
        for await purchase in StoreKit.Transaction.updates { try? await deliver(purchase) }
    }

    /// Removes the OpenRouter key an earlier version kept in the keychain, which outlives the app.
    static func forgetOpenRouterKey() {
        for name in ["openrouter-key", "openrouter-user"] {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.rudilosso.oscuru", kSecAttrAccount as String: name]
            SecItemDelete(query as CFDictionary)
        }
    }

    // MARK: Usage

    /// Records what a request cost, as the server charged it. Returns the cost.
    @discardableResult
    func record(_ usage: Usage, model: String, run: String, photo: String) -> Double {
        guard let user else { return 0 }
        let cost = usage.cost ?? 0
        ledger.add(.init(date: Date(), user: user, model: model, cost: cost, promptTokens: usage.promptTokens, completionTokens: usage.completionTokens, run: run, photo: photo))
        if let folder, let data = try? JSONEncoder().encode(ledger) { try? data.write(to: folder.appending(path: "usage.json"), options: .atomic) }
        return cost
    }

    func spent(onRun run: String) -> Double { user.map { ledger.spent(by: $0, onRun: run) } ?? 0 }

    var spentToday: Double { user.map { ledger.spent(by: $0, since: Calendar.current.startOfDay(for: Date())) } ?? 0 }

    var spentThisMonth: Double {
        guard let user, let start = Calendar.current.dateInterval(of: .month, for: Date())?.start else { return 0 }
        return ledger.spent(by: user, since: start)
    }

    var spentInTotal: Double { user.map { ledger.total(for: $0) } ?? 0 }
}

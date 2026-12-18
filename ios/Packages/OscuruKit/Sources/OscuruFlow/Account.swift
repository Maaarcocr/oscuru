import Foundation
import Observation
import OscuruCore

/// Who pays for the assistant and with what: the person's Apple ID, its credits on Oscuru's server,
/// and the record of what it has cost. The model is the server's choice, never the person's.
///
/// There is no sign-up. StoreKit gives the app an app transaction signed by Apple, the same for one
/// Apple ID on every device and after reinstalling; every request carries it, and the server keeps
/// the credits that Apple ID bought (server/README.md). A request starts while there is credit;
/// nothing here limits what one costs.
@MainActor
@Observable
public final class Account {
    /// The app transaction's signed form, once StoreKit has given it.
    public private(set) var token: String?
    /// The Apple ID's identifier for this app: whose usage is recorded.
    public private(set) var user: String?
    /// The credit left, in US dollars, as the server last said; nil until it has.
    public private(set) var balance: Double?
    public private(set) var ledger = UsageLedger()

    /// Whether the person has allowed what the assistant needs: their words and pictures of the
    /// photo going to the AI model (Apple asks apps to have this before sharing personal data with
    /// an AI made by someone else). Asked once, before the first instruction; kept on this iPhone.
    public private(set) var assistantAllowed: Bool
    private static let assistantAllowedKey = "assistant.allowed"
    /// Where that is kept; nil keeps it in memory only (UI tests ask every launch).
    private let defaults: (any KeyValueStore)?

    private let identity: any Identity
    private let folder: URL?
    private let server: ServerAccess

    public init(identity: any Identity, folder: URL?, server: ServerAccess, defaults: (any KeyValueStore)? = nil) {
        self.identity = identity
        self.folder = folder
        self.defaults = defaults
        assistantAllowed = defaults?.bool(forKey: Account.assistantAllowedKey) ?? false
        self.server = server
        if let folder, let data = try? Data(contentsOf: folder.appending(path: "usage.json")), let saved = try? JSONDecoder().decode(UsageLedger.self, from: data) {
            ledger = saved
        }
    }

    /// Whether the App Store has said who the person is.
    public var isVerified: Bool { token != nil }

    /// The person said yes to what the assistant sends.
    public func allowAssistant() {
        assistantAllowed = true
        defaults?.set(true, forKey: Account.assistantAllowedKey)
    }

    /// Whether the assistant can be asked now: the person is known and has credit (or the balance
    /// has not come yet). Without credit the server would answer 402.
    public var canUseAssistant: Bool { isVerified && (balance ?? 1) > 0 }

    /// The assistant's name in the records until an answer says which model gave it.
    public var modelName: String { OscuruServer.model }

    /// How many tokens a request may hold before older messages are summarized.
    public var contextWindow: Int? { OscuruServer.contextWindow }

    public func client() -> OscuruServer {
        OscuruServer(
            base: server.base, token: token, transport: server.transport, stream: server.stream, watch: server.watch(),
            onBalance: { balance in Task { @MainActor in self.balance = balance } })
    }

    /// Asks StoreKit who the person is (once it has said, that holds), then the server for the
    /// balance. Failures are left for the next request to report.
    public func refresh() async {
        if token == nil, let known = try? await identity.current() {
            token = known.token
            user = known.user
        }
        if isVerified, let left = try? await client().balance() { balance = left }
    }

    /// Asks the App Store again who the person is: it may ask them to sign in.
    public func verify() async throws {
        let known = try await identity.verify()
        token = known.token
        user = known.user
        await refresh()
    }

    // MARK: Credits

    /// Hands a purchase to the server and, once it is recorded there, tells the store it is
    /// delivered. One that does not get through stays undelivered, and the store hands it over again.
    public func deliver(_ purchase: PendingPurchase) async throws {
        guard CreditPack.ids.contains(purchase.productID) else { return }
        if token == nil { await refresh() }
        balance = try await client().redeem(transaction: purchase.signed)
        await purchase.finish()
    }

    /// Purchases the server may not have yet, from the store, for as long as the app runs.
    public func deliverPurchases(from store: any PurchaseService) async {
        for await purchase in store.updates() { try? await deliver(purchase) }
    }

    // MARK: Usage

    /// Records what a request cost, as the server charged it. Returns the cost.
    @discardableResult
    public func record(_ usage: Usage, model: String, run: String, photo: String) -> Double {
        guard let user else { return 0 }
        let cost = usage.cost ?? 0
        ledger.add(.init(date: Date(), user: user, model: model, cost: cost, promptTokens: usage.promptTokens, completionTokens: usage.completionTokens, run: run, photo: photo))
        if let folder, let data = try? JSONEncoder().encode(ledger) { try? data.write(to: folder.appending(path: "usage.json"), options: .atomic) }
        return cost
    }

    public func spent(onRun run: String) -> Double { user.map { ledger.spent(by: $0, onRun: run) } ?? 0 }

    public var spentToday: Double { user.map { ledger.spent(by: $0, since: Calendar.current.startOfDay(for: Date())) } ?? 0 }

    public var spentThisMonth: Double {
        guard let user, let start = Calendar.current.dateInterval(of: .month, for: Date())?.start else { return 0 }
        return ledger.spent(by: user, since: start)
    }

    public var spentInTotal: Double { user.map { ledger.total(for: $0) } ?? 0 }
}

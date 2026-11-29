import Foundation
import Observation
import OscuruCore
import Security
import StoreKit

/// Who pays for the assistant and with what: the person's Apple ID, its credits on Oscuru's server,
/// the model they chose, and the record of what it has cost.
///
/// There is no sign-up. StoreKit gives the app an app transaction signed by Apple, the same for one
/// Apple ID on every device and after reinstalling; every request carries it, and the server keeps
/// the credits that Apple ID bought (server/README.md). A request starts while there is credit;
/// nothing here limits what one costs.
@MainActor
@Observable
final class Account {
    /// The app's default until the server's list says otherwise.
    static let defaultModel = "claude-sonnet-5-5"

    /// The app transaction's signed form, once StoreKit has given it.
    private(set) var token: String?
    /// The Apple ID's identifier for this app: whose usage is recorded.
    private(set) var user: String?
    /// The credit left, in US dollars, as the server last said; nil until it has.
    private(set) var balance: Double?
    private(set) var models: [ModelInfo] = []
    private(set) var ledger = UsageLedger()
    var chosenModel: String? {
        didSet { saveSettings() }
    }

    private let identity: Identity
    private let folder: URL?
    private let base: String
    private let transport: HTTPTransport
    /// Streams the model's answers; nil where answers come whole (the UI tests' scripted model).
    private let stream: HTTPStreamTransport?

    private struct Settings: Codable {
        var model: String?
    }

    init(identity: Identity, folder: URL?, base: String = OscuruServer.base, transport: @escaping HTTPTransport, stream: HTTPStreamTransport? = nil) {
        self.identity = identity
        self.folder = folder
        self.base = base
        self.transport = transport
        self.stream = stream
        if let folder {
            if let data = try? Data(contentsOf: folder.appending(path: "settings.json")), let settings = try? JSONDecoder().decode(Settings.self, from: data) {
                // A model chosen on OpenRouter ("anthropic/…") is not one the server offers.
                chosenModel = settings.model.flatMap { $0.contains("/") ? nil : $0 }
            }
            if let data = try? Data(contentsOf: folder.appending(path: "usage.json")), let saved = try? JSONDecoder().decode(UsageLedger.self, from: data) {
                ledger = saved
            }
        }
    }

    /// Whether the App Store has said who the person is.
    var isVerified: Bool { token != nil }

    /// Whether the assistant can be asked now: the person is known and has credit (or the balance
    /// has not come yet). Without credit the server would answer 402.
    var canUseAssistant: Bool { isVerified && (balance ?? 1) > 0 }

    /// The model requests go to: the person's choice while it is on offer, else the server's default.
    var activeModel: String {
        if let chosenModel, models.isEmpty || models.contains(where: { $0.id == chosenModel }) { return chosenModel }
        return models.first?.id ?? Account.defaultModel
    }

    func client() -> OscuruServer {
        OscuruServer(
            base: base, token: token, offered: models, transport: transport, stream: stream, watch: Connection.watch,
            onBalance: { balance in Task { @MainActor in self.balance = balance } })
    }

    private func saveSettings() {
        guard let folder, let data = try? JSONEncoder().encode(Settings(model: chosenModel)) else { return }
        try? data.write(to: folder.appending(path: "settings.json"), options: .atomic)
    }

    /// Asks StoreKit who the person is (once it has said, that holds), then the server for its
    /// models and the balance. Failures are left for the next request to report.
    func refresh() async {
        if token == nil, let known = try? await identity.current() {
            token = known.token
            user = known.user
        }
        let client = client()
        if let list = try? await client.models(), !list.isEmpty { models = list }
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

    /// Records what a request cost. Returns the cost.
    @discardableResult
    func record(_ usage: Usage, model: String, run: String, photo: String) -> Double {
        guard let user else { return 0 }
        let cost = price(usage, model: model)
        ledger.add(.init(date: Date(), user: user, model: model, cost: cost, promptTokens: usage.promptTokens, completionTokens: usage.completionTokens, run: run, photo: photo))
        if let folder, let data = try? JSONEncoder().encode(ledger) { try? data.write(to: folder.appending(path: "usage.json"), options: .atomic) }
        return cost
    }

    /// What a request cost: what the server charged, or its tokens at the model's prices.
    func price(_ usage: Usage, model: String) -> Double {
        OscuruServer.cost(of: usage, model: models.first { $0.id == model })
    }

    /// How many tokens the model takes in one request, when the server says.
    func contextLength(of model: String) -> Int? {
        models.first { $0.id == model }?.contextLength
    }

    func spent(onRun run: String) -> Double { user.map { ledger.spent(by: $0, onRun: run) } ?? 0 }

    var spentToday: Double { user.map { ledger.spent(by: $0, since: Calendar.current.startOfDay(for: Date())) } ?? 0 }

    var spentThisMonth: Double {
        guard let user, let start = Calendar.current.dateInterval(of: .month, for: Date())?.start else { return 0 }
        return ledger.spent(by: user, since: start)
    }

    var spentInTotal: Double { user.map { ledger.total(for: $0) } ?? 0 }
}

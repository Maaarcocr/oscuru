import Foundation
import Observation
import OscuruCore

/// Settings: credits and what was spent, the camera's frames and their room, the conversations
/// exported, privacy and acknowledgements.
@MainActor
@Observable
public final class SettingsScreen: Screen {
    @ObservationIgnored private unowned let app: AppModel
    /// Whether the camera takes several frames of a shot, when raised on its dial.
    public private(set) var frames: Bool
    /// The room taken by the frames kept beside photos; nil until measured.
    public private(set) var keptFrames: Int64?
    public private(set) var confirmingDiscard = false
    public private(set) var exporting = false
    public var exportProblem: String?
    /// The credits screen, opened from here.
    public private(set) var credits: CreditsScreen?

    init(app: AppModel) {
        self.app = app
        frames = app.services.store.bool(forKey: Camera.framesKey)
        Task { [weak self] in
            await self?.measure()
            await app.account.refresh()
        }
    }

    public var account: Account { app.account }

    /// Back from the credits screen.
    public func closeCredits() {
        credits = nil
    }

    private func measure() async {
        keptFrames = await app.library.keptFramesSize()
    }

    public enum Action: Decodable, Sendable {
        case setFrames(on: Bool)
        case discardFrames
        case confirmDiscard
        case cancelDiscard
        case exportConversations
        case openCredits
        case dismissProblem
        case done
    }

    public func send(_ action: Action) async {
        switch action {
        case .setFrames(let on):
            frames = on
            app.services.store.set(on, forKey: Camera.framesKey)
        case .discardFrames: confirmingDiscard = true
        case .confirmDiscard:
            confirmingDiscard = false
            await app.library.discardKeptFrames()
            await measure()
        case .cancelDiscard: confirmingDiscard = false
        case .exportConversations: await exportConversations()
        case .openCredits: credits = CreditsScreen(app: app) { [weak self] in self?.closeCredits() }
        case .dismissProblem: exportProblem = nil
        case .done: app.dismissSheet()
        }
    }

    /// Every conversation in one file, to the share sheet.
    private func exportConversations() async {
        guard !exporting else { return }
        exporting = true
        do {
            let file = try await app.exportConversations()
            exporting = false
            _ = await app.requests.ask(.share([file]), from: screenName)
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        } catch {
            exporting = false
            exportProblem = String(describing: error)
        }
    }

    public var screenName: String { "settings" }

    public struct State: Encodable {
        var frames: Bool
        var keptFrames: Int64?
        var confirmingDiscard: Bool
        var exporting: Bool
        var exportProblem: String?
        var verified: Bool
        var balance: Double?
        var spentToday: Double?
        var spentThisMonth: Double?
        var spentInTotal: Double?
        var busy: Bool
    }

    public var state: State {
        let verified = account.isVerified
        return State(
            frames: frames, keptFrames: keptFrames, confirmingDiscard: confirmingDiscard, exporting: exporting, exportProblem: exportProblem,
            verified: verified, balance: verified ? account.balance : nil,
            spentToday: verified ? account.spentToday : nil, spentThisMonth: verified ? account.spentThisMonth : nil,
            spentInTotal: verified ? account.spentInTotal : nil, busy: exporting || keptFrames == nil
        )
    }

    public var actions: [ActionInfo] {
        if confirmingDiscard { return [ActionInfo("confirmDiscard"), ActionInfo("cancelDiscard")] }
        if exportProblem != nil { return [ActionInfo("dismissProblem")] }
        var list = [ActionInfo("setFrames", ["on": "bool"]), ActionInfo("openCredits"), ActionInfo("done")]
        if (keptFrames ?? 0) > 0 { list.append(ActionInfo("discardFrames")) }
        if !exporting { list.append(ActionInfo("exportConversations")) }
        return list
    }

    public var front: (any Screen)? { credits }
}

/// Credits: the balance, and the packs that add to it. The App Store says who the person is
/// (Verify) before any pack is shown; a pack bought goes to the server, which adds its credit.
@MainActor
@Observable
public final class CreditsScreen: Screen, Identifiable, Hashable {
    public nonisolated static func == (lhs: CreditsScreen, rhs: CreditsScreen) -> Bool { lhs === rhs }
    public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private let dismiss: () -> Void
    /// The pack being bought.
    public private(set) var buying: String?
    public private(set) var verifying = false
    /// A pack waits for someone's approval (Ask to Buy).
    public private(set) var waitingForApproval = false
    public var problem: String?

    init(app: AppModel, dismiss: @escaping () -> Void) {
        self.app = app
        self.dismiss = dismiss
        Task { await app.account.refresh() }
    }

    convenience init(app: AppModel, parent: EditorScreen) {
        self.init(app: app) { [weak parent] in parent?.dismissOverlay() }
    }

    public var account: Account { app.account }

    public enum Action: Decodable, Sendable {
        case verify
        case buy(pack: String)
        case dismissProblem
        case done
    }

    public func send(_ action: Action) async {
        switch action {
        case .verify:
            guard !verifying else { return }
            verifying = true
            defer { verifying = false }
            do {
                try await account.verify()
            } catch {
                problem = describe(error)
            }
        case .buy(let pack):
            guard buying == nil, CreditPack.ids.contains(pack) else { return }
            buying = pack
            defer { buying = nil }
            do {
                switch try await app.services.purchases.purchase(pack) {
                case .purchased(let purchase): try await account.deliver(purchase)
                case .pending: waitingForApproval = true
                case .cancelled: break
                }
            } catch {
                problem = describe(error)
            }
        case .dismissProblem: problem = nil
        case .done: dismiss()
        }
    }

    private func describe(_ error: Error) -> String {
        if let error = error as? ModelError { return app.services.phrasebook.message(for: error) }
        return (error as NSError).localizedDescription
    }

    public var screenName: String { "credits" }

    public struct State: Encodable {
        var verified: Bool
        var balance: Double?
        var packs: [String]
        var buying: String?
        var verifying: Bool
        var waitingForApproval: Bool
        var problem: String?
        var busy: Bool
    }

    public var state: State {
        State(
            verified: account.isVerified, balance: account.isVerified ? account.balance : nil, packs: account.isVerified ? CreditPack.ids : [],
            buying: buying, verifying: verifying, waitingForApproval: waitingForApproval, problem: problem, busy: buying != nil || verifying
        )
    }

    public var actions: [ActionInfo] {
        if problem != nil { return [ActionInfo("dismissProblem")] }
        var list = [ActionInfo("done")]
        if !account.isVerified, !verifying { list.append(ActionInfo("verify")) }
        if account.isVerified, buying == nil { list.append(ActionInfo("buy", ["pack": "product id"])) }
        return list
    }
}

/// The person's prompts, to send with a tap: their words, a title when they give one, in their order.
@MainActor
@Observable
public final class PromptsScreen: Screen, Identifiable, Hashable {
    public nonisolated static func == (lhs: PromptsScreen, rhs: PromptsScreen) -> Bool { lhs === rhs }
    public nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    @ObservationIgnored private let store: PromptStore
    @ObservationIgnored private let dismiss: () -> Void
    /// The prompts as being changed; kept when the screen closes.
    public var drafts: [SavedPrompt]

    init(store: PromptStore, dismiss: @escaping () -> Void) {
        self.store = store
        self.dismiss = dismiss
        drafts = store.prompts
    }

    convenience init(store: PromptStore, parent: EditorScreen) {
        self.init(store: store) { [weak parent] in parent?.dismissOverlay() }
    }

    /// Keeps the prompts as they are now.
    func close() {
        store.set(drafts)
    }

    public enum Action: Decodable, Sendable {
        case add(title: String, text: String)
        case edit(id: UUID, title: String, text: String)
        case delete(id: UUID)
        case move(id: UUID, to: Int)
        case done
    }

    public func send(_ action: Action) async {
        switch action {
        case .add(let title, let text): drafts.append(SavedPrompt(title: title, text: text))
        case .edit(let id, let title, let text):
            guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
            drafts[index].title = title
            drafts[index].text = text
        case .delete(let id): drafts.removeAll { $0.id == id }
        case .move(let id, let to):
            guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
            let prompt = drafts.remove(at: index)
            drafts.insert(prompt, at: min(max(0, to), drafts.count))
        case .done: dismiss()
        }
    }

    public var screenName: String { "prompts" }

    public struct State: Encodable {
        var prompts: [SavedPrompt]
    }

    public var state: State { State(prompts: drafts) }

    public var actions: [ActionInfo] {
        [
            ActionInfo("add", ["title": "string", "text": "string"]), ActionInfo("edit", ["id": "uuid", "title": "string", "text": "string"]),
            ActionInfo("delete", ["id": "uuid"]), ActionInfo("move", ["id": "uuid", "to": "int"]), ActionInfo("done"),
        ]
    }
}

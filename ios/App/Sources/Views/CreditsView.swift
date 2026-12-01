import OscuruCore
import StoreKit
import SwiftUI

/// The person's credits: what is left, and the packs that buy more. The one place they are bought,
/// reached from Settings, and from the composer when there is no credit left.
struct CreditsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.purchase) private var purchase
    /// Opened on its own (from the composer) rather than from Settings: it then closes with Done.
    private let standalone: Bool
    /// The packs in their order, once the App Store has said what they are: nil while it is asked.
    @State private var packs: [Product]? = nil
    /// The pack being bought, while the App Store and the server handle it.
    @State private var buying: Product.ID? = nil
    @State private var verifying = false
    @State private var problem: String? = nil

    init(standalone: Bool = false) {
        self.standalone = standalone
    }

    private var account: Account { model.account }

    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                balance
                if account.isVerified { packRow } else { verifyButton }
                Text(L10n.creditsFooter)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }
            .padding(.horizontal, 20)
            .padding(.top, 28)
            .padding(.bottom, 32)
        }
        .navigationTitle(L10n.creditsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if standalone {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.done) { dismiss() }
                        .accessibilityIdentifier("credits.done")
                }
            }
        }
        .alert(L10n.creditsFailed, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button(L10n.ok, role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .task { await account.refresh() }
        .task { await loadPacks() }
    }

    /// What is left, large: before the App Store has said who the person is, a dash.
    private var balance: some View {
        VStack(spacing: 6) {
            Text(L10n.creditsBalance)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(account.isVerified ? (account.balance.map(L10n.credits) ?? "–") : "–")
                .font(.system(size: 40, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(.numericText())
                .animation(.snappy, value: account.balance)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("credits.balance")
    }

    /// The packs side by side: how many credits, in the app's words, and the App Store's price.
    @ViewBuilder private var packRow: some View {
        if let packs, !packs.isEmpty {
            HStack(spacing: 10) {
                ForEach(packs) { pack in tile(pack) }
            }
        } else if packs != nil {
            Text(L10n.creditsUnavailable)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("credits.unavailable")
        } else {
            ProgressView()
                .frame(height: 132)
        }
    }

    private func tile(_ pack: Product) -> some View {
        let credits = CreditPack.credits(pack.id)
        return Button {
            buy(pack)
        } label: {
            VStack(spacing: 2) {
                Text(credits.formatted())
                    .font(.system(.title2, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(.primary)
                Text(L10n.creditsUnit)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ZStack {
                    if buying == pack.id {
                        ProgressView().tint(.black)
                    } else {
                        Text(pack.displayPrice)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
                .foregroundStyle(Color.black)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(Color.accentColor, in: Capsule())
                .padding(.top, 14)
            }
            .padding(.horizontal, 10)
            .padding(.top, 18)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
            .background(Color(white: 0.17), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(buying != nil)
        .opacity(buying == nil || buying == pack.id ? 1 : 0.5)
        .accessibilityLabel(L10n.creditsPack(L10n.credits(Double(credits) / 100), pack.displayPrice))
        .accessibilityIdentifier("credits.pack.\(credits)")
    }

    private var verifyButton: some View {
        Button(action: verify) {
            HStack(spacing: 8) {
                Text(L10n.creditsVerify)
                if verifying { ProgressView() }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .disabled(verifying)
        .accessibilityIdentifier("credits.verify")
    }

    /// The packs in their order, those the App Store knows.
    private func loadPacks() async {
        let found = (try? await Product.products(for: CreditPack.ids)) ?? []
        packs = CreditPack.ids.compactMap { id in found.first { $0.id == id } }
    }

    /// Buys a pack and hands it to the server, which adds its credit; the balance follows. One that
    /// waits for approval (Ask to Buy) arrives later, through `Account.deliverPurchases`.
    private func buy(_ pack: Product) {
        guard buying == nil else { return }
        buying = pack.id
        Task {
            defer { buying = nil }
            do {
                switch try await purchase(pack) {
                case .success(let result):
                    try await account.deliver(result)
                case .userCancelled, .pending:
                    break
                @unknown default:
                    break
                }
            } catch let error as ModelError {
                problem = L10n.message(for: error)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func verify() {
        guard !verifying else { return }
        verifying = true
        Task {
            defer { verifying = false }
            do {
                try await account.verify()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

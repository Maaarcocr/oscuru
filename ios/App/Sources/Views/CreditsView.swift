import OscuruCore
import StoreKit
import SwiftUI

/// The person's credits: what is left, and the packs that buy more. The one place they are bought,
/// reached from Settings, and from the composer when there is no credit left.
struct CreditsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// Opened on its own (from the composer) rather than from Settings: it then closes with Done.
    private let standalone: Bool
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

    /// The packs side by side, as StoreKit shows products (loading each, and saying when one is not
    /// on sale), drawn as tiles: how many credits, in the app's words, and the App Store's price.
    /// A bought pack goes to the server, which adds its credit; the balance follows. One that waits
    /// for approval (Ask to Buy) arrives later, through `Account.deliverPurchases`.
    private var packRow: some View {
        HStack(spacing: 10) {
            ForEach(CreditPack.ids, id: \.self) { id in
                ProductView(id: id)
            }
        }
        .productViewStyle(CreditTile(buying: buying))
        .onInAppPurchaseStart { product in buying = product.id }
        .onInAppPurchaseCompletion { _, result in
            do {
                if case .success(let verification) = try result.get() { try await account.deliver(verification) }
            } catch let error as ModelError {
                problem = L10n.message(for: error)
            } catch {
                problem = error.localizedDescription
            }
            buying = nil
        }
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

/// A pack, as a tile: how many credits, in the app's words, and the App Store's price, which buys it.
private struct CreditTile: ProductViewStyle {
    /// The pack being bought; the others wait.
    let buying: Product.ID?

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        switch configuration.state {
        case .success(let product):
            let credits = CreditPack.credits(product.id)
            Button {
                configuration.purchase()
            } label: {
                tile {
                    if buying == product.id {
                        ProgressView().tint(.black)
                    } else {
                        Text(product.displayPrice)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                } credits: {
                    Text(credits.formatted())
                }
            }
            .buttonStyle(.plain)
            .disabled(buying != nil)
            .opacity(buying == nil || buying == product.id ? 1 : 0.5)
            .accessibilityLabel(L10n.creditsPack(L10n.credits(Double(credits) / 100), product.displayPrice))
            .accessibilityIdentifier("credits.pack.\(credits)")
        case .loading:
            tile {
                ProgressView().tint(.black)
            } credits: {
                Text(verbatim: "–")
            }
        default:
            Text(L10n.creditsUnavailable)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 132)
                .accessibilityIdentifier("credits.unavailable")
        }
    }

    private func tile(@ViewBuilder price: () -> some View, @ViewBuilder credits: () -> some View) -> some View {
        VStack(spacing: 2) {
            credits()
                .font(.system(.title2, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(.primary)
            Text(L10n.creditsUnit)
                .font(.caption)
                .foregroundStyle(.secondary)
            price()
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
}

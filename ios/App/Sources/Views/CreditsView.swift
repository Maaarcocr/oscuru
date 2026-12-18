import OscuruCore
import OscuruFlow
import StoreKit
import SwiftUI

/// The person's credits: what is left, and the packs that buy more. The one place they are bought,
/// reached from Settings, and from the composer when there is no credit left.
struct CreditsView: View {
    @Bindable var screen: CreditsScreen
    /// Opened on its own (from the composer) rather than from Settings: it then closes with Done.
    var standalone = false

    private var account: Account { screen.account }

    private func send(_ action: CreditsScreen.Action) {
        Task { await screen.send(action) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                balance
                if account.isVerified { packRow } else { verifyButton }
                Text(.creditsFooter)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }
            .padding(.horizontal, 20)
            .padding(.top, 28)
            .padding(.bottom, 32)
        }
        .navigationTitle(.creditsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if standalone {
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonDone) { send(.done) }
                        .accessibilityIdentifier("credits.done")
                }
            }
        }
        .alert(.creditsFailed, isPresented: Binding(get: { screen.problem != nil }, set: { if !$0 { screen.problem = nil } })) {
            Button(.commonOk, role: .cancel) {}
        } message: {
            Text(screen.problem ?? "")
        }
    }

    /// What is left, large: before the App Store has said who the person is, a dash.
    private var balance: some View {
        VStack(spacing: 6) {
            Text(.creditsBalance)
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
        .productViewStyle(CreditTile(buying: screen.buying) { send(.buy(pack: $0)) })
    }

    private var verifyButton: some View {
        Button { send(.verify) } label: {
            HStack(spacing: 8) {
                Text(.creditsVerify)
                if screen.verifying { ProgressView() }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .disabled(screen.verifying)
        .accessibilityIdentifier("credits.verify")
    }
}

/// A pack, as a tile: how many credits, in the app's words, and the App Store's price, which buys it.
private struct CreditTile: ProductViewStyle {
    /// The pack being bought; the others wait.
    let buying: Product.ID?
    /// Buys a pack, through `CreditsScreen` (the App Store, then the server).
    let buy: (Product.ID) -> Void

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        switch configuration.state {
        case .success(let product):
            let credits = CreditPack.credits(product.id)
            Button {
                buy(product.id)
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
            .accessibilityLabel(.creditsPack(String(localized: .creditsCount(credits)), product.displayPrice))
            .accessibilityIdentifier("credits.pack.\(credits)")
        case .loading:
            tile {
                ProgressView().tint(.black)
            } credits: {
                Text(verbatim: "–")
            }
        default:
            Text(.creditsUnavailable)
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
            Text(.creditsUnit)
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

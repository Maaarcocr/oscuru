import SwiftUI

/// Asked once, before the first instruction: what the assistant sends to the AI model, and to whom.
/// Apple asks apps to say where personal data goes, an AI made by someone else included, and to have
/// the person's permission first.
struct ConsentSheet: View {
    let allow: () -> Void
    let notNow: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text(L10n.consentTitle)
                        .font(.title2.weight(.semibold))
                    Text(L10n.consentBody)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            Button(action: allow) {
                Text(L10n.consentAllow).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .accessibilityIdentifier("consent.allow")
            Button(action: notNow) {
                Text(L10n.consentNotNow)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderless)
            .controlSize(.large)
            .accessibilityIdentifier("consent.notNow")
        }
        .padding(.horizontal, 24)
        .padding(.top, 28)
        .padding(.bottom, 12)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

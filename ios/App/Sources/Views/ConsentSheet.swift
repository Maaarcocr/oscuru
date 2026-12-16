import SwiftUI
import OscuruFlow

/// Asked once, before the first instruction: what the assistant sends to the AI model, and to whom.
/// Apple asks apps to say where personal data goes, an AI made by someone else included, and to have
/// the person's permission first.
struct ConsentSheet: View {
    let allow: () -> Void
    let notNow: () -> Void
    /// The words and the buttons as they are laid out: the sheet is as tall as both, so all of it is
    /// read without scrolling. At the largest text sizes it is as tall as it can be, and scrolls.
    @State private var wordsHeight: CGFloat = 380
    @State private var buttonsHeight: CGFloat = 110

    private static let top: CGFloat = 28
    private static let bottom: CGFloat = 12
    private static let spacing: CGFloat = 10

    var body: some View {
        VStack(spacing: Self.spacing) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text(.consentTitle)
                        .font(.title2.weight(.semibold))
                    Text(.consentBody)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wordsHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: Self.spacing) {
                Button(action: allow) {
                    Text(.consentAllow).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .accessibilityIdentifier("consent.allow")
                Button(action: notNow) {
                    Text(.consentNotNow)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderless)
                .controlSize(.large)
                .accessibilityIdentifier("consent.notNow")
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { buttonsHeight = $0 }
        }
        .padding(.horizontal, 24)
        .padding(.top, Self.top)
        .padding(.bottom, Self.bottom)
        .presentationDetents([.height(Self.top + wordsHeight + Self.spacing + buttonsHeight + Self.bottom)])
        .presentationDragIndicator(.visible)
    }
}

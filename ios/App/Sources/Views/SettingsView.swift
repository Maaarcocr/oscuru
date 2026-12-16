import OscuruCore
import OscuruFlow
import SwiftUI

struct SettingsView: View {
    let screen: SettingsScreen

    private var account: Account { screen.account }

    private func send(_ action: SettingsScreen.Action) {
        Task { await screen.send(action) }
    }

    /// The privacy policy, on Oscuru's site (`site/`).
    private static let privacyPolicy = URL(string: "https://oscuru.com/privacy")!

    var body: some View {
        NavigationStack {
            Form {
                credits
                Section {
                    Toggle(.settingsFrames, isOn: Binding(get: { screen.frames }, set: { send(.setFrames(on: $0)) }))
                        .accessibilityIdentifier("settings.frames")
                    // The frames of each shot are kept beside the photo, for the assistant to merge
                    // another way. This is where their room is given back.
                    if let size = screen.keptFrames, size > 0 {
                        Button(.settingsDiscardFrames(size.formatted(.byteCount(style: .file))), role: .destructive) {
                            send(.discardFrames)
                        }
                        .accessibilityIdentifier("settings.discardFrames")
                        .alert(.settingsDiscardFramesTitle, isPresented: Binding(get: { screen.confirmingDiscard }, set: { if !$0 { send(.cancelDiscard) } })) {
                            Button(.settingsDiscardFramesConfirm, role: .destructive) { send(.confirmDiscard) }
                            Button(.commonCancel, role: .cancel) {}
                        } message: {
                            Text(.settingsDiscardFramesMessage)
                        }
                    }
                } header: {
                    Text(.cameraTitle)
                } footer: {
                    Text(.settingsFramesFooter)
                }
                Section {
                    Button {
                        send(.exportConversations)
                    } label: {
                        HStack {
                            Text(.settingsExportConversations)
                            Spacer()
                            if screen.exporting { ProgressView() }
                        }
                    }
                    .disabled(screen.exporting)
                    .accessibilityIdentifier("settings.exportConversations")
                    .alert(.shareFailed, isPresented: Binding(get: { screen.exportProblem != nil }, set: { if !$0 { send(.dismissProblem) } })) {
                        Button(.commonOk, role: .cancel) {}
                    } message: {
                        Text(screen.exportProblem ?? "")
                    }
                    NavigationLink {
                        DiagnosticsView()
                    } label: {
                        Text(.diagnosticsTitle)
                    }
                    .accessibilityIdentifier("settings.diagnostics")
                } footer: {
                    Text(.settingsExportConversationsFooter)
                }
                if account.isVerified { usage }
                Section {
                    Text(.privacyBody)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Link(destination: Self.privacyPolicy) {
                        Text(.privacyPolicy)
                    }
                    .accessibilityIdentifier("settings.privacyPolicy")
                } header: {
                    Text(.privacyTitle)
                }
                Section {
                    NavigationLink {
                        AcknowledgementsView()
                    } label: {
                        Text(.acknowledgementsTitle)
                    }
                    .accessibilityIdentifier("settings.acknowledgements")
                }
            }
            .navigationTitle(.commonSettings)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonDone) { send(.done) }
                        .accessibilityIdentifier("settings.done")
                }
            }
            .navigationDestination(item: Binding(get: { screen.credits }, set: { if $0 == nil { screen.closeCredits() } })) { credits in
                CreditsView(screen: credits)
            }
        }
        .asking(for: screen.screenName)
    }

    /// The credit left; the packs that buy more are a screen of their own.
    private var credits: some View {
        Section {
            Button {
                send(.openCredits)
            } label: {
                LabeledContent(String(localized: .creditsTitle), value: account.isVerified ? (account.balance.map(L10n.credits) ?? "–") : "–")
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("settings.credits")
        }
    }

    private var usage: some View {
        Section {
            LabeledContent(String(localized: .usageToday), value: L10n.credits(account.spentToday))
            LabeledContent(String(localized: .usageMonth), value: L10n.credits(account.spentThisMonth))
            LabeledContent(String(localized: .usageTotal), value: L10n.credits(account.spentInTotal))
        } header: {
            Text(.usageTitle)
        } footer: {
            Text(.usageFooter)
        }
    }
}

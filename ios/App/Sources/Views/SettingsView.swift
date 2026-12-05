import OscuruCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// Whether the camera offers frames: several RAW frames averaged into one shot.
    @AppStorage(Camera.framesKey) private var frames = false
    /// How much room the frames kept beside the photos take, once measured.
    @State private var keptFrames: Int64?
    @State private var confirmingDiscard = false
    @State private var exportingConversations = false
    @State private var exportedConversations: SharedFiles?
    @State private var exportProblem: String?

    private var account: Account { model.account }

    /// The privacy policy, on Oscuru's site (`site/`).
    private static let privacyPolicy = URL(string: "https://oscuru.com/privacy")!

    var body: some View {
        NavigationStack {
            Form {
                credits
                Section {
                    Toggle(.settingsFrames, isOn: $frames)
                        .accessibilityIdentifier("settings.frames")
                    // The frames of each shot are kept beside the photo, for the assistant to merge
                    // another way. This is where their room is given back.
                    if let size = keptFrames, size > 0 {
                        Button(.settingsDiscardFrames(size.formatted(.byteCount(style: .file))), role: .destructive) {
                            confirmingDiscard = true
                        }
                        .accessibilityIdentifier("settings.discardFrames")
                        .alert(.settingsDiscardFramesTitle, isPresented: $confirmingDiscard) {
                            Button(.settingsDiscardFramesConfirm, role: .destructive) {
                                Task {
                                    await model.library.discardKeptFrames()
                                    keptFrames = await model.library.keptFramesSize()
                                }
                            }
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
                .task { keptFrames = await model.library.keptFramesSize() }
                Section {
                    Button {
                        exportConversations()
                    } label: {
                        HStack {
                            Text(.settingsExportConversations)
                            Spacer()
                            if exportingConversations { ProgressView() }
                        }
                    }
                    .disabled(exportingConversations)
                    .accessibilityIdentifier("settings.exportConversations")
                    .sheet(item: $exportedConversations) { files in
                        ShareSheet(urls: files.urls).presentationDetents([.medium, .large])
                    }
                    .alert(.shareFailed, isPresented: Binding(get: { exportProblem != nil }, set: { if !$0 { exportProblem = nil } })) {
                        Button(.commonOk, role: .cancel) {}
                    } message: {
                        Text(exportProblem ?? "")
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
                    Button(.commonDone) { dismiss() }
                        .accessibilityIdentifier("settings.done")
                }
            }
            .task { await account.refresh() }
        }
    }

    /// Every conversation in one file, handed to the share sheet.
    private func exportConversations() {
        guard !exportingConversations else { return }
        exportingConversations = true
        Task {
            defer { exportingConversations = false }
            do {
                exportedConversations = SharedFiles([try await model.exportConversations()])
            } catch {
                exportProblem = error.localizedDescription
            }
        }
    }

    /// The credit left; the packs that buy more are a screen of their own.
    private var credits: some View {
        Section {
            NavigationLink {
                CreditsView()
            } label: {
                LabeledContent(String(localized: .creditsTitle), value: account.isVerified ? (account.balance.map(L10n.credits) ?? "–") : "–")
            }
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

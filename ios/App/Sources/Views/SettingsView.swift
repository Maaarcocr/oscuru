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

    var body: some View {
        NavigationStack {
            Form {
                credits
                Section {
                    Toggle(L10n.settingsFrames, isOn: $frames)
                        .accessibilityIdentifier("settings.frames")
                    // The frames of each shot are kept beside the photo, for the assistant to merge
                    // another way. This is where their room is given back.
                    if let size = keptFrames, size > 0 {
                        Button(L10n.settingsDiscardFrames(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), role: .destructive) {
                            confirmingDiscard = true
                        }
                        .accessibilityIdentifier("settings.discardFrames")
                        .alert(L10n.settingsDiscardFramesTitle, isPresented: $confirmingDiscard) {
                            Button(L10n.settingsDiscardFramesConfirm, role: .destructive) {
                                Task {
                                    await model.library.discardKeptFrames()
                                    keptFrames = await model.library.keptFramesSize()
                                }
                            }
                            Button(L10n.cancel, role: .cancel) {}
                        } message: {
                            Text(L10n.settingsDiscardFramesMessage)
                        }
                    }
                } header: {
                    Text(L10n.camera)
                } footer: {
                    Text(L10n.settingsFramesFooter)
                }
                .task { keptFrames = await model.library.keptFramesSize() }
                Section {
                    Button {
                        exportConversations()
                    } label: {
                        HStack {
                            Text(L10n.settingsExportConversations)
                            Spacer()
                            if exportingConversations { ProgressView() }
                        }
                    }
                    .disabled(exportingConversations)
                    .accessibilityIdentifier("settings.exportConversations")
                    .sheet(item: $exportedConversations) { files in
                        ShareSheet(urls: files.urls).presentationDetents([.medium, .large])
                    }
                    .alert(L10n.exportFailed, isPresented: Binding(get: { exportProblem != nil }, set: { if !$0 { exportProblem = nil } })) {
                        Button(L10n.ok, role: .cancel) {}
                    } message: {
                        Text(exportProblem ?? "")
                    }
                    NavigationLink {
                        DiagnosticsView()
                    } label: {
                        Text(L10n.diagnostics)
                    }
                    .accessibilityIdentifier("settings.diagnostics")
                } footer: {
                    Text(L10n.settingsExportConversationsFooter)
                }
                if account.isVerified { usage }
                Section {
                    Text(L10n.privacyBody)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text(L10n.privacyTitle)
                }
            }
            .navigationTitle(L10n.settings)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.done) { dismiss() }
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
                LabeledContent(L10n.creditsTitle, value: account.isVerified ? (account.balance.map(L10n.credits) ?? "–") : "–")
            }
            .accessibilityIdentifier("settings.credits")
        }
    }

    private var usage: some View {
        Section {
            LabeledContent(L10n.usageToday, value: L10n.credits(account.spentToday))
            LabeledContent(L10n.usageMonth, value: L10n.credits(account.spentThisMonth))
            LabeledContent(L10n.usageTotal, value: L10n.credits(account.spentInTotal))
        } header: {
            Text(L10n.usageTitle)
        } footer: {
            Text(L10n.usageFooter)
        }
    }
}

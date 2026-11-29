import OscuruCore
import StoreKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var verifying = false
    @State private var problem: String?
    /// The credit packs, once the App Store has said what they are: nil while it is asked.
    @State private var packs: [Product]?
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
                    NavigationLink {
                        ModelPicker()
                    } label: {
                        LabeledContent(L10n.settingsModel, value: account.models.first { $0.id == account.activeModel }?.name ?? account.activeModel)
                    }
                    .accessibilityIdentifier("settings.model")
                } footer: {
                    Text(L10n.settingsModelFooter)
                }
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
            .alert(L10n.creditsFailed, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button(L10n.ok, role: .cancel) {}
            } message: {
                Text(problem ?? "")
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

    /// The credit left and the packs that buy more; before the App Store has said who the person
    /// is, a way to ask it again.
    private var credits: some View {
        Section {
            if account.isVerified {
                LabeledContent(L10n.creditsBalance, value: account.balance.map(L10n.credits) ?? "–")
                    .accessibilityIdentifier("settings.balance")
                if let packs, !packs.isEmpty {
                    ForEach(packs) { pack in
                        ProductView(pack)
                            .productViewStyle(.compact)
                    }
                } else if packs != nil {
                    Text(L10n.creditsUnavailable)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.packsUnavailable")
                } else {
                    ProgressView()
                }
            } else {
                Button(action: verify) {
                    HStack {
                        Text(L10n.creditsVerify)
                        Spacer()
                        if verifying { ProgressView() }
                    }
                }
                .disabled(verifying)
                .accessibilityIdentifier("settings.verify")
            }
        } header: {
            Text(L10n.creditsTitle)
        } footer: {
            Text(L10n.creditsFooter)
        }
        .task { await loadPacks() }
        // A pack bought here goes to the server at once; anything else StoreKit hands over is
        // delivered as it comes (`Account.deliverPurchases`).
        .onInAppPurchaseCompletion { _, result in
            await purchased(result)
        }
    }

    /// The packs in their order, those the App Store knows.
    private func loadPacks() async {
        let found = (try? await Product.products(for: CreditPack.ids)) ?? []
        packs = CreditPack.ids.compactMap { id in found.first { $0.id == id } }
    }

    private func purchased(_ result: Result<Product.PurchaseResult, Error>) async {
        switch result {
        case .success(.success(let purchase)):
            do {
                try await account.deliver(purchase)
            } catch let error as ModelError {
                problem = L10n.message(for: error)
            } catch {
                problem = error.localizedDescription
            }
        case .success:
            // Cancelled, or waiting for approval: it arrives later if it is approved.
            break
        case .failure(let error):
            problem = error.localizedDescription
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

private struct ModelPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let account = model.account
        List {
            if account.models.isEmpty {
                Text(account.activeModel)
            }
            ForEach(account.models) { entry in
                Button {
                    account.chosenModel = entry.id
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name).foregroundStyle(.primary)
                            Text(L10n.modelPrice(id: entry.id, input: entry.promptPrice, output: entry.completionPrice))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if entry.id == account.activeModel {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                }
            }
        }
        .navigationTitle(L10n.settingsModel)
        .navigationBarTitleDisplayMode(.inline)
    }
}

import OscuruFlow
import SwiftUI

/// The person's prompts, to change: the title and words of each, more of their own, fewer, another
/// order. What is here when the sheet closes is what the composer offers.
struct PromptsView: View {
    @Bindable var screen: PromptsScreen
    /// The prompt being written, when one is open.
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    ForEach(screen.drafts) { prompt in
                        NavigationLink(value: prompt.id) {
                            VStack(alignment: .leading, spacing: 2) {
                                if !prompt.title.isEmpty {
                                    Text(verbatim: prompt.title).font(.subheadline.weight(.semibold))
                                }
                                Text(verbatim: prompt.text)
                                    .lineLimit(2)
                                    .foregroundStyle(prompt.title.isEmpty ? .primary : .secondary)
                            }
                        }
                        .accessibilityIdentifier("prompts.row")
                    }
                    .onDelete { screen.drafts.remove(atOffsets: $0) }
                    .onMove { screen.drafts.move(fromOffsets: $0, toOffset: $1) }
                    Button(String(localized: .promptsAdd), systemImage: "plus") {
                        let new = SavedPrompt(text: "")
                        screen.drafts.append(new)
                        path.append(new.id)
                    }
                    .accessibilityIdentifier("prompts.add")
                } footer: {
                    Text(.promptsFooter)
                }
            }
            .navigationDestination(for: UUID.self) { id in
                if let index = screen.drafts.firstIndex(where: { $0.id == id }) {
                    PromptEditor(prompt: $screen.drafts[index])
                }
            }
            .navigationTitle(.promptsTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonDone) { Task { await screen.send(.done) } }
                        .accessibilityIdentifier("prompts.done")
                }
            }
            // A prompt left without words is not one: it goes as soon as the list is back.
            .onChange(of: path) { _, open in
                if open.isEmpty { screen.drafts.removeAll { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
            }
        }
        // However the sheet is closed, what was written is kept (`PromptsScreen.close`).
    }
}

/// One prompt being written: a short title for its button, and the words it sends.
private struct PromptEditor: View {
    @Binding var prompt: SavedPrompt
    @FocusState private var focused: Bool

    var body: some View {
        Form {
            Section {
                TextField(String(localized: .promptsTitlePlaceholder), text: $prompt.title)
                    .accessibilityIdentifier("prompts.title")
            } header: {
                Text(.promptsTitleHeader)
            }
            Section {
                TextEditor(text: $prompt.text)
                    .frame(minHeight: 140)
                    .focused($focused)
                    .accessibilityIdentifier("prompts.text")
            } header: {
                Text(.promptsWordsHeader)
            }
        }
        .navigationTitle(prompt.title.isEmpty ? String(localized: .promptsNew) : prompt.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if prompt.text.isEmpty { focused = true } }
    }
}

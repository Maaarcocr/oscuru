import OscuruCore
import OscuruFlow
import SwiftUI

/// Where the person says what they want. Beside the words: their styles, to try on this photo or
/// to save its look as one, or, in a conversation that makes a style (`attaching`), pictures with
/// the look they want or a Lightroom preset to start from; and Stop while the assistant works.
/// What it holds and does is `EditorScreen`'s; this draws it.
struct Composer: View {
    @Environment(AppModel.self) private var model
    let conversation: EditorScreen
    @FocusState.Binding var focused: Bool

    private var editor: PhotoEditor { conversation.editor }
    private var attaching: Bool { conversation.attaching }

    private func send(_ action: EditorScreen.Action) {
        Task { await conversation.send(action) }
    }

    var body: some View {
        @Bindable var conversation = conversation
        VStack(spacing: 10) {
            if !conversation.attached.isEmpty {
                attachments
            }
            if conversation.showingStyles {
                StyleStrip(conversation: conversation)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if conversation.showsPrompts {
                prompts
            }
            HStack(alignment: .bottom, spacing: 8) {
                if attaching { attachButton } else { stylesButton }
                if conversation.canUse {
                    TextField(editor.isWorking ? .composerWorking : .composerPlaceholder, text: $conversation.draft, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($focused)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 21, style: .continuous))
                        .accessibilityIdentifier("composer.field")
                    action
                } else {
                    Button {
                        send(.openCredits)
                    } label: {
                        Text(model.account.isVerified ? .composerBuyCredits : .composerVerify).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .accessibilityIdentifier("composer.connect")
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(Color.black)
        .animation(.snappy, value: conversation.showingStyles)
        .animation(.snappy, value: conversation.attached.count)
        .onChange(of: focused) { _, typing in
            if typing { conversation.showingStyles = false }
        }
        .onChange(of: conversation.overlay != nil) { _, open in
            if open { focused = false }
        }
        .sheet(item: Binding(get: { conversation.credits }, set: { if $0 == nil { conversation.dismissOverlay() } })) { credits in
            NavigationStack { CreditsView(screen: credits, standalone: true) }
        }
        .sheet(isPresented: Binding(get: { conversation.askingConsent }, set: { if !$0 { send(.notNow) } })) {
            ConsentSheet { send(.allow) } notNow: { send(.notNow) }
        }
        .sheet(item: Binding(get: { conversation.promptsScreen }, set: { if $0 == nil { conversation.dismissOverlay() } })) { prompts in
            PromptsView(screen: prompts)
        }
        .disabled(conversation.readingPreset)
        .task {
            // UI tests cannot choose pictures in the system's picker: the showcase's are attached.
            if attaching, UITesting.isActive, !UITesting.styleReferences().isEmpty, conversation.attached.isEmpty { await conversation.send(.attachPictures) }
        }
        .alert(.stylePresetUnreadable, isPresented: Binding(get: { conversation.unreadablePreset != nil }, set: { if !$0 { send(.dismissProblem) } })) {
            Button(.commonOk, role: .cancel) {}
        } message: {
            Text(.stylePresetUnreadableMessage(conversation.unreadablePreset ?? ""))
        }
    }

    /// The pictures going with the words, each with a way to take it off.
    private var attachments: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(conversation.attached.enumerated()), id: \.offset) { index, jpeg in
                    Group {
                        if let image = UIImage(data: jpeg) { Image(uiImage: image).resizable().scaledToFill() } else { Color(white: 0.12) }
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        Button {
                            send(.removePicture(index: index))
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 18))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(Color.white, Color.black.opacity(0.6))
                        }
                        .padding(3)
                        .accessibilityLabel(.styleRemove)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("composer.attachment")
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, 12)
        }
    }

    /// What a style starts from: pictures from the person's library to go with the words, or a
    /// Lightroom preset from Files, which becomes the style at once.
    private var attachButton: some View {
        Menu {
            Button { send(.attachPictures) } label: { Label { Text(.composerAttachPictures) } icon: { Image(systemName: "photo.on.rectangle") } }
                .accessibilityIdentifier("composer.attach.pictures")
            Button { send(.attachPreset) } label: { Label { Text(.composerAttachPreset) } icon: { Image(systemName: "slider.horizontal.3") } }
                .accessibilityIdentifier("composer.attach.preset")
        } label: {
            Group {
                if conversation.readingPreset { ProgressView() } else { Image(systemName: "plus") }
            }
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 42, height: 42)
            .background(Color(white: 0.15), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(editor.isWorking)
        .accessibilityLabel(.composerAttach)
        .accessibilityIdentifier("composer.attach")
    }

    /// The person's prompts, for a first instruction: a tap sends one's words. The first button is
    /// where they are changed, added to and deleted.
    private var prompts: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    focused = false
                    send(.openPrompts)
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel(.promptsEdit)
                .accessibilityIdentifier("prompts.edit")
                ForEach(model.prompts.prompts) { prompt in
                    Button {
                        focused = false
                        send(.sendPrompt(id: prompt.id))
                    } label: {
                        // Its title, or without one its words (a long one shows how it starts).
                        Text(verbatim: prompt.name).lineLimit(1).truncationMode(.tail).frame(maxWidth: 240)
                    }
                    .accessibilityHint(Text(verbatim: prompt.title.isEmpty ? "" : prompt.text))
                    .accessibilityIdentifier("prompts.item")
                }
            }
            .font(.subheadline)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(.white)
            .padding(.horizontal, 16)
        }
    }

    /// Opens the styles above the composer, and closes them again.
    private var stylesButton: some View {
        Button {
            focused = false
            send(.toggleStyles)
        } label: {
            Image(systemName: "camera.filters")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(conversation.showingStyles ? Color.black : Color.white)
                .frame(width: 42, height: 42)
                .background(conversation.showingStyles ? Color.accentColor : Color(white: 0.15), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.stylesTitle)
        .accessibilityIdentifier("composer.styles")
    }

    /// Send, or stop while the assistant is working and there is nothing to send. Words sent while
    /// it works join its work between two steps.
    @ViewBuilder
    private var action: some View {
        let empty = conversation.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && conversation.attached.isEmpty
        if editor.isWorking, empty {
            Button {
                send(.stop)
            } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 34))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
                    .frame(height: 42)
            }
            .accessibilityLabel(.composerStop)
            .accessibilityIdentifier("composer.stop")
        } else {
            Button {
                focused = false
                send(.send)
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(empty ? Color(white: 0.3) : Color.accentColor)
                    .frame(height: 42)
            }
            .disabled(empty)
            .accessibilityLabel(.composerSend)
            .accessibilityIdentifier("composer.send")
        }
    }
}

/// The person's styles, each tried on this photo: tap one to put it on. The first tile saves the
/// photo's own look as a style.
private struct StyleStrip: View {
    @Environment(AppModel.self) private var model
    let conversation: EditorScreen
    @State private var naming = false
    @State private var name = ""

    private var editor: PhotoEditor { conversation.editor }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                Button {
                    name = ""
                    naming = true
                } label: {
                    StyleTile(title: String(localized: .stylesSaveLook), isNew: true)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("styles.save")
                ForEach(model.styles) { style in
                    Button {
                        Task { await conversation.send(.applyStyle(id: style.id)) }
                    } label: {
                        // Tried on the photo as it is now, so the tile shows what a tap would give.
                        StyleTile(title: style.name, version: "\(model.styleStore.version(of: style.id)) \(editor.stateVersion)") { await editor.preview(of: style)?.cgImage }
                    }
                    .buttonStyle(.plain)
                    .disabled(editor.isWorking)
                    .accessibilityLabel(style.name)
                    .accessibilityIdentifier("styles.item")
                }
                if model.styles.isEmpty {
                    Text(.stylesEmpty)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(width: 210, height: StyleTile.side, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
        }
        // Reserve just the height of a tile and its caption in the thread's bottom inset.
        .fixedSize(horizontal: false, vertical: true)
        .styleNameAlert(.stylesSaveLook, isPresented: $naming, name: $name) {
            let wanted = name
            Task { await conversation.send(.saveStyle(name: wanted)) }
        }
    }
}

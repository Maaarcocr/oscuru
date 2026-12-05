import OscuruCore
import PhotosUI
import SwiftUI

/// Where the person says what they want. Beside the words: their styles, to try on this photo or
/// to save its look as one, or, in a conversation that makes a style (`attaching`), pictures with
/// the look they want; how free a hand the assistant has with the words (faithful to their
/// picture, or an editorial take of its own); and Stop while the assistant works.
struct Composer: View {
    @Environment(AppModel.self) private var model
    let editor: PhotoEditor
    @FocusState.Binding var focused: Bool
    var attaching = false
    @State private var draft = ""
    /// Pictures to send with the words: chosen in the system's picker, made small.
    @State private var items: [PhotosPickerItem] = []
    @State private var attached: [Picked] = []
    @State private var showingStyles = false
    @State private var showingCredits = false
    @State private var showingConsent = false
    /// An instruction waiting for the person to allow what the assistant sends.
    @State private var waiting: String?
    @State private var showingPrompts = false

    /// The App Store has said who the person is and they have credit.
    private var canUse: Bool { model.account.canUseAssistant }

    /// A picture to send: small for the screen, and as a JPEG for the assistant. `item` is where it
    /// was chosen in the picker; UI tests give theirs without one.
    private struct Picked: Identifiable {
        let id = UUID()
        let item: PhotosPickerItem?
        let image: UIImage
        let jpeg: Data
    }

    /// The most pictures sent at once.
    static let maxPictures = 5

    var body: some View {
        VStack(spacing: 10) {
            if !attached.isEmpty {
                attachments
            }
            if showingStyles {
                StyleStrip(editor: editor)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if canUse, !attaching, !editor.hasInstructions, !editor.isWorking {
                prompts
            }
            HStack(alignment: .bottom, spacing: 8) {
                if attaching { attachButton } else { stylesButton }
                if canUse {
                    if !attaching { approachButton }
                    TextField(placeholder, text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($focused)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 21, style: .continuous))
                        .accessibilityIdentifier("composer.field")
                    action
                } else {
                    Button {
                        showingCredits = true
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
        .animation(.snappy, value: showingStyles)
        .onChange(of: focused) { _, typing in
            if typing { showingStyles = false }
        }
        .sheet(isPresented: $showingCredits) { NavigationStack { CreditsView(standalone: true) } }
        .sheet(isPresented: $showingConsent) {
            ConsentSheet {
                model.account.allowAssistant()
                showingConsent = false
                if let text = waiting {
                    waiting = nil
                    send(text)
                }
            } notNow: {
                waiting = nil
                showingConsent = false
            }
        }
        .sheet(isPresented: $showingPrompts) { PromptsView() }
        .onChange(of: items) { _, chosen in load(chosen) }
        .task { await given() }
    }

    /// The pictures going with the words, each with a way to take it off.
    private var attachments: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attached) { picture in
                    Image(uiImage: picture.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            Button {
                                remove(picture)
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

    /// Pictures from the person's library to go with the words.
    private var attachButton: some View {
        PhotosPicker(selection: $items, maxSelectionCount: Composer.maxPictures, matching: .images, preferredItemEncoding: .current) {
            Image(systemName: "photo.badge.plus")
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

    /// The pictures as chosen in the picker: those already here stay, new ones are made small.
    private func load(_ chosen: [PhotosPickerItem]) {
        Task {
            var loaded = attached.filter { $0.item == nil }
            for item in chosen {
                if let kept = attached.first(where: { $0.item == item }) {
                    loaded.append(kept)
                    continue
                }
                guard let photo = try? await item.loadTransferable(type: PickedPhoto.self) else { continue }
                let made = await Task.detached {
                    defer { try? FileManager.default.removeItem(at: photo.url) }
                    return Composer.small(photo.url)
                }.value
                if let made { loaded.append(Picked(item: item, image: made.image, jpeg: made.jpeg)) }
            }
            withAnimation(.snappy) { attached = loaded }
        }
    }

    private func remove(_ picture: Picked) {
        withAnimation(.snappy) {
            if let item = picture.item { items.removeAll { $0 == item } } else { attached.removeAll { $0.id == picture.id } }
        }
    }

    /// A picture made small, for the screen and as a JPEG for the assistant.
    nonisolated private static func small(_ file: URL) -> (image: UIImage, jpeg: Data)? {
        guard let image = Thumbnails.image(at: file, maxPixel: 1024), let jpeg = image.jpegData(compressionQuality: 0.85) else { return nil }
        return (image, jpeg)
    }

    /// The pictures a UI test attaches, which it cannot choose in the system's picker.
    private func given() async {
        guard attaching, UITesting.isActive, attached.isEmpty else { return }
        let files = UITesting.styleReferences()
        guard !files.isEmpty else { return }
        let made = await Task.detached { files.compactMap { Composer.small($0) } }.value
        attached = made.map { Picked(item: nil, image: $0.image, jpeg: $0.jpeg) }
    }

    /// The person's prompts, for a first instruction: a tap sends one's words. The first button is
    /// where they are changed, added to and deleted.
    private var prompts: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    focused = false
                    showingPrompts = true
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel(.promptsEdit)
                .accessibilityIdentifier("prompts.edit")
                ForEach(model.prompts.prompts) { prompt in
                    Button {
                        send(prompt.text)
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
            showingStyles.toggle()
        } label: {
            Image(systemName: "camera.filters")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(showingStyles ? Color.black : Color.white)
                .frame(width: 42, height: 42)
                .background(showingStyles ? Color.accentColor : Color(white: 0.15), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.stylesTitle)
        .accessibilityIdentifier("composer.styles")
    }

    /// What the empty field says: what the words will be read as.
    private var placeholder: LocalizedStringResource {
        if editor.isWorking { return .composerWorking }
        return editor.approach == .editorial && !attaching ? .composerPlaceholderEditorial : .composerPlaceholder
    }

    /// Whose picture the next instruction makes: off, the assistant keeps to the person's and does
    /// what the words say; lit, it makes an editorial take of its own.
    private var approachButton: some View {
        let editorial = editor.approach == .editorial
        return Button {
            editor.approach = editorial ? .faithful : .editorial
        } label: {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(editorial ? Color.black : Color.white)
                .frame(width: 42, height: 42)
                .background(editorial ? Color.accentColor : Color(white: 0.15), in: Circle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: editorial)
        .accessibilityLabel(.composerEditorial)
        .accessibilityHint(.composerEditorialHint)
        .accessibilityAddTraits(editorial ? .isSelected : [])
        .accessibilityIdentifier("composer.editorial")
    }

    /// Send, or stop while the assistant is working and there is nothing to send. Words sent while
    /// it works join its work between two steps.
    @ViewBuilder
    private var action: some View {
        let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attached.isEmpty
        if editor.isWorking, empty {
            Button {
                editor.stop()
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
                send(draft)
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

    private func send(_ text: String) {
        // Nothing goes to the AI model before the person has said it may: asked once, here.
        guard model.account.assistantAllowed else {
            waiting = text
            focused = false
            showingConsent = true
            return
        }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pictures = attached.map(\.jpeg)
        draft = ""
        focused = false
        showingStyles = false
        attached = []
        items = []
        let references = pictures.enumerated().map { index, jpeg in
            LabeledImage(label: "Reference \(index + 1) of \(pictures.count), with the look to make:", jpeg: jpeg)
        }
        editor.send(words.isEmpty ? String(localized: .styleFromPictures) : words, references: references)
    }
}

/// The person's styles, each tried on this photo: tap one to put it on. The first tile saves the
/// photo's own look as a style.
private struct StyleStrip: View {
    @Environment(AppModel.self) private var model
    let editor: PhotoEditor
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 12) {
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
                        Task { await editor.apply(style) }
                    } label: {
                        // Tried on the photo as it is now, so the tile shows what a tap would give.
                        StyleTile(title: style.name, version: "\(model.styleStore.version(of: style.id)) \(editor.stateVersion)") { await editor.preview(of: style) }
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
        .styleNameAlert(.stylesSaveLook, isPresented: $naming, name: $name) {
            let wanted = name
            Task { _ = await editor.saveStyle(named: wanted) }
        }
    }
}

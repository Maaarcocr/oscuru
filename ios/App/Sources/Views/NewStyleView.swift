import OscuruCore
import PhotosUI
import SwiftUI

/// Making a style. The person picks pictures with the look they want, from anywhere, or describes
/// it; the assistant makes the style on a copy of one of their photos (which does not change),
/// names it and saves it, and it shows on two more of their photos. Changes are asked for in words.
struct NewStyleView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var items: [PhotosPickerItem] = []
    @State private var pictures: [Picked] = []
    @State private var words = ""
    @State private var session: StyleSession?
    @State private var starting = false
    @State private var problem: String?
    @State private var showingConsent = false
    @State private var showingCredits = false

    /// A picture the look comes from: small for the screen, and as a JPEG for the assistant. `item`
    /// is where it was chosen in the picker; UI tests give theirs without one.
    private struct Picked: Identifiable {
        let id = UUID()
        let item: PhotosPickerItem?
        let image: UIImage
        let jpeg: Data
    }

    /// A picture made small, for the screen and as a JPEG for the assistant.
    nonisolated private static func small(_ file: URL) -> (image: UIImage, jpeg: Data)? {
        guard let image = Thumbnails.image(at: file, maxPixel: 1024), let jpeg = image.jpegData(compressionQuality: 0.85) else { return nil }
        return (image, jpeg)
    }

    /// The most pictures one style is made from.
    static let maxPictures = 5

    var body: some View {
        NavigationStack {
            Group {
                if let session {
                    StyleProgress(session: session)
                } else {
                    choosing
                }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(session?.style?.name ?? L10n.newStyle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if session == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.cancel) { dismiss() }
                            .accessibilityIdentifier("style.cancel")
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.done) { dismiss() }
                            .accessibilityIdentifier("style.done")
                    }
                }
            }
            .alert(L10n.styleFailed, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button(L10n.ok, role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
            .sheet(isPresented: $showingCredits) { NavigationStack { CreditsView(standalone: true) } }
            .sheet(isPresented: $showingConsent) {
                ConsentSheet {
                    model.account.allowAssistant()
                    showingConsent = false
                    make()
                } notNow: {
                    showingConsent = false
                }
            }
        }
        .onChange(of: items) { _, chosen in load(chosen) }
        .task { await given() }
        .onDisappear { session?.close() }
    }

    // MARK: Choosing

    private var described: String { words.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canMake: Bool { (!pictures.isEmpty || !described.isEmpty) && !model.library.photos.isEmpty && !starting }

    private var choosing: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(L10n.styleIntro)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                    ForEach(pictures) { picked in
                        Color(white: 0.09)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay { Image(uiImage: picked.image).resizable().scaledToFill() }
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    withAnimation(.snappy) {
                                        if let item = picked.item { items.removeAll { $0 == item } } else { pictures.removeAll { $0.id == picked.id } }
                                    }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 22))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(Color.white, Color.black.opacity(0.55))
                                }
                                .padding(6)
                                .accessibilityLabel(L10n.removePicture)
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("style.picture")
                            .transition(.scale.combined(with: .opacity))
                    }
                    if pictures.count < Self.maxPictures {
                        PhotosPicker(selection: $items, maxSelectionCount: Self.maxPictures, matching: .images, preferredItemEncoding: .current) {
                            VStack(spacing: 6) {
                                Image(systemName: "plus")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                Text(L10n.styleAddPictures)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .aspectRatio(1, contentMode: .fit)
                            .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Color(white: 0.3), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("style.pictures")
                    }
                }
                TextField(L10n.styleWordsPlaceholder, text: $words, axis: .vertical)
                    .lineLimit(2...5)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .accessibilityIdentifier("style.words")
                if model.library.photos.isEmpty {
                    Text(L10n.styleNeedsPhotos)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            Button {
                make()
            } label: {
                HStack(spacing: 10) {
                    if starting { ProgressView() }
                    Text(L10n.styleMake)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(!canMake)
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
            .accessibilityIdentifier("style.make")
        }
    }

    /// The pictures as chosen in the picker: those already here stay, new ones are made small.
    private func load(_ chosen: [PhotosPickerItem]) {
        Task {
            var loaded = pictures.filter { $0.item == nil }
            for item in chosen {
                if let kept = pictures.first(where: { $0.item == item }) {
                    loaded.append(kept)
                    continue
                }
                guard let photo = try? await item.loadTransferable(type: PickedPhoto.self) else { continue }
                let made = await Task.detached {
                    defer { try? FileManager.default.removeItem(at: photo.url) }
                    return NewStyleView.small(photo.url)
                }.value
                if let made { loaded.append(Picked(item: item, image: made.image, jpeg: made.jpeg)) }
            }
            withAnimation(.snappy) { pictures = loaded }
        }
    }

    /// The pictures a UI test makes its style from, which it cannot choose in the system's picker.
    private func given() async {
        guard UITesting.isActive, pictures.isEmpty else { return }
        let files = UITesting.styleReferences()
        guard !files.isEmpty else { return }
        let made = await Task.detached { files.compactMap { NewStyleView.small($0) } }.value
        withAnimation(.snappy) { pictures = made.map { Picked(item: nil, image: $0.image, jpeg: $0.jpeg) } }
    }

    /// Hands the pictures and words to the assistant, once the person has let it see their photos
    /// and has credit for it.
    private func make() {
        guard canMake else { return }
        guard model.account.assistantAllowed else {
            showingConsent = true
            return
        }
        guard model.account.canUseAssistant else {
            showingCredits = true
            return
        }
        starting = true
        let jpegs = pictures.map(\.jpeg)
        let words = described
        Task {
            defer { starting = false }
            do {
                if let made = try await model.makeStyle(from: jpegs, words: words) {
                    withAnimation(.snappy) { session = made }
                } else {
                    problem = L10n.styleNeedsPhotos
                }
            } catch {
                problem = String(describing: error)
            }
        }
    }
}

/// A style being made: the pictures it comes from, the look on the photo it is made on and on two
/// more of the person's photos, what the assistant says, and a way to ask for changes.
private struct StyleProgress: View {
    @Environment(AppModel.self) private var model
    let session: StyleSession
    @State private var request = ""
    @State private var showingCredits = false
    @FocusState private var typing: Bool

    private var canvas: PhotoEditor { session.canvas }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if !session.references.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(session.references.indices, id: \.self) { index in
                                Image(uiImage: session.references[index])
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 56, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.styleReferences(session.references.count))
                }
                // The look on the photo it is made on…
                Group {
                    if let picture = session.picture {
                        Image(uiImage: picture)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .transition(.opacity)
                    } else {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color(white: 0.09))
                            .frame(height: 260)
                    }
                }
                .padding(.horizontal, 20)
                .accessibilityIdentifier("style.canvas")
                // …and on two more.
                if !session.samples.isEmpty {
                    HStack(spacing: 10) {
                        ForEach(session.samples) { sample in
                            Color(white: 0.09)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay {
                                    if let image = sample.image {
                                        Image(uiImage: image).resizable().scaledToFill().transition(.opacity)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                    .padding(.horizontal, 20)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.styleOnYourPhotos)
                }
                status
                    .padding(.horizontal, 20)
            }
            .padding(.vertical, 12)
            .animation(.easeInOut(duration: 0.25), value: canvas.stateVersion)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) { bar }
        .task(id: canvas.stateVersion) { await session.render() }
        .sheet(isPresented: $showingCredits) { NavigationStack { CreditsView(standalone: true) } }
    }

    /// The instruction being carried out, or the last one.
    private var turn: Turn? {
        canvas.turns.last { if case .instruction = $0.kind { return true } else { return false } }
    }

    /// What the assistant is doing, what it said, or what went wrong.
    @ViewBuilder
    private var status: some View {
        if canvas.isWorking {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                ProgressView()
                Text(turn?.messages.last ?? turn?.steps.last(where: { $0.note != nil })?.note ?? L10n.styleMaking)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if case .failed(let message) = turn?.status {
            VStack(alignment: .leading, spacing: 10) {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if canvas.canContinue {
                    Button(L10n.continueRun) { canvas.continueRun() }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let reply = turn?.messages.last {
            Text(reply)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("style.reply")
        }
    }

    /// Words for a change, or the way to credit when there is none.
    @ViewBuilder
    private var bar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if model.account.canUseAssistant {
                TextField(L10n.styleChangePlaceholder, text: $request, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($typing)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 21, style: .continuous))
                    .accessibilityIdentifier("style.change")
                if canvas.isWorking, request.isEmpty {
                    Button {
                        canvas.stop()
                    } label: {
                        Image(systemName: "stop.fill").font(.body.weight(.semibold)).frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(L10n.stop)
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.body.weight(.semibold)).frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .disabled(request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel(L10n.send)
                    .accessibilityIdentifier("style.send")
                }
            } else {
                Button {
                    showingCredits = true
                } label: {
                    Text(model.account.isVerified ? L10n.composerBuyCredits : L10n.composerVerify).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(Color.black)
    }

    private func send() {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        request = ""
        typing = false
        session.ask(text)
    }
}

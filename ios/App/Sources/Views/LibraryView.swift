import OscuruCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A photo picked from the system library, as the file it is stored as (the RAW file when there is one).
struct PickedPhoto: Transferable {
    let url: URL

    static func keep(_ received: ReceivedTransferredFile) throws -> PickedPhoto {
        // The received file only lives for the length of this call: copy it.
        let copy = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-\(received.file.lastPathComponent)")
        try FileManager.default.copyItem(at: received.file, to: copy)
        return PickedPhoto(url: copy)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .rawImage, importing: keep)
        FileRepresentation(importedContentType: .image, importing: keep)
    }
}

/// Home: your styles, your photos, and the camera. A photo opens as a conversation; a style is
/// tapped and then the photos it goes on; Select chooses photos to share or delete.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var path: [String] = []
    @State private var problem: String?
    @State private var showingSettings = false
    @Namespace private var transition

    /// Adding photos: from the camera, the photo library, or files.
    @State private var showingCamera = false
    /// A photo to open once the camera has finished closing, so the two transitions don't overlap.
    @State private var openAfterCamera: String?
    @State private var choosingPhotos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var choosingFile = false
    @State private var importing = false

    /// Styles: making one, renaming one, and putting one on photos chosen in the grid.
    @State private var creatingStyle = false
    /// A Lightroom preset the style is made from, when one was opened in the app.
    @State private var preset: ImportedPreset?
    @State private var applying: Style?
    @State private var styling = false
    @State private var renaming: Style?
    @State private var styleName = ""

    /// The photos chosen while selecting; nil when not selecting.
    @State private var selection: Set<String>?
    /// Photos to delete once the person says so: the chosen ones, or one pressed.
    @State private var deleting: [String]?
    /// Photos being shared or saved from a pressed photo's menu.
    @State private var sharing: ShareRequest?
    @State private var saving: SaveRequest?

    private var photos: [PhotoDocument] { model.library.photos }
    /// The chosen photos, in the library's order.
    private var chosen: [String] { photos.map(\.id).filter { selection?.contains($0) ?? false } }

    var body: some View {
        NavigationStack(path: $path) {
            withDialogs(withPickers(screen))
        }
    }

    private var screen: some View {
        LibraryCollection(
            model: model, photos: photos, styles: model.styles,
            styleVersions: Dictionary(model.styles.map { ($0.id, model.styleStore.version(of: $0.id)) }, uniquingKeysWith: { first, _ in first }),
            selection: $selection, applying: applying,
            working: busy.union(photos.filter { model.isWorking(on: $0.id) }.map(\.id)),
            act: act
        )
        .ignoresSafeArea()
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(Text(verbatim: "Oscuru"))
        .toolbar {
            toolbar
            bottomBar
        }
        .navigationDestination(for: String.self) { id in
            if let document = model.library.document(id) {
                PhotoView(document: document)
            }
        }
    }

    /// What a style or a photo asks for, by a tap or from its menu.
    private func act(_ action: LibraryAction) {
        switch action {
        case .open(let id):
            path = [id]
        case .newStyle:
            preset = nil
            creatingStyle = true
        case .useStyle(let style):
            applying = style
            selection = []
        case .renameStyle(let style):
            styleName = style.name
            renaming = style
        case .deleteStyle(let style):
            model.styleStore.delete(id: style.id)
        case .share(let ids, let original):
            sharing = ShareRequest(photos: ids, original: original)
        case .save(let ids):
            saving = SaveRequest(photos: ids)
        case .select(let ids):
            selection = Set(ids)
        case .delete(let ids):
            deleting = ids
        }
    }

    /// The camera and the ways to add photos.
    private func withPickers(_ content: some View) -> some View {
        content
            .fullScreenCover(isPresented: $showingCamera, onDismiss: {
                if let id = openAfterCamera {
                    openAfterCamera = nil
                    path = [id]
                }
            }) {
                CameraView(library: model.library, simulated: UITesting.isActive) { id in
                    openAfterCamera = id
                    showingCamera = false
                }
                .navigationTransition(.zoom(sourceID: LibraryView.camera, in: transition))
            }
            .photosPicker(isPresented: $choosingPhotos, selection: $picked, matching: .images, preferredItemEncoding: .current)
            .onChange(of: picked) { _, items in
                guard !items.isEmpty else { return }
                picked = []
                add(items.map { item in
                    (name: nil, fetch: {
                        guard let photo = try await item.loadTransferable(type: PickedPhoto.self) else { throw CocoaError(.fileReadUnknown) }
                        return photo.url
                    })
                })
            }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.rawImage, .image], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                add(urls.map { url in
                    (name: url.lastPathComponent, fetch: {
                        // Files outside the app need permission for the length of the copy.
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let copy = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-\(url.lastPathComponent)")
                        try FileManager.default.copyItem(at: url, to: copy)
                        return copy
                    })
                })
            }
    }

    /// Sheets, questions and problems.
    private func withDialogs(_ content: some View) -> some View {
        content
            .sheet(isPresented: $showingSettings) { SettingsView() }
            .sheet(isPresented: $creatingStyle, onDismiss: takePreset) { NewStyleView(preset: preset) }
            .styleNameAlert(.commonRename, isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), name: $styleName) {
                if let renaming { _ = model.styleStore.rename(id: renaming.id, to: styleName) }
            }
            .alert(.libraryImportFailed, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button(.commonOk, role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
            .confirmationDialog(
                .libraryDeleteTitle(deleting?.count ?? 0), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible
            ) {
                Button(.commonDelete, role: .destructive) {
                    guard let ids = deleting else { return }
                    // Deleting the chosen photos ends choosing.
                    let wereChosen = selection != nil && Set(ids) == Set(chosen)
                    model.delete(ids)
                    if wereChosen { endSelecting() }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: {
                Text(.libraryDeleteMessage)
            }
            .sharing($sharing)
            .saving($saving)
            .onChange(of: photos.isEmpty) { _, empty in
                if empty { endSelecting() }
            }
            .onChange(of: model.presetRequested, initial: true) { _, _ in takePreset() }
            .alert(
                .stylePresetUnreadable, isPresented: Binding(get: { model.unreadablePreset != nil }, set: { if !$0 { model.unreadablePreset = nil } })
            ) {
                Button(.commonOk, role: .cancel) {}
            } message: {
                Text(.stylePresetUnreadableMessage(model.unreadablePreset ?? ""))
            }
            .onChange(of: model.cameraRequested, initial: true) { _, requested in
                guard requested else { return }
                model.cameraRequested = false
                path = []
                showingCamera = true
            }
    }

    // MARK: Styles

    /// Makes a style of a preset opened in the app, once no other style is being made.
    private func takePreset() {
        guard let requested = model.presetRequested, !creatingStyle else { return }
        model.presetRequested = nil
        path = []
        preset = requested
        creatingStyle = true
    }

    private func apply(_ style: Style) {
        guard !chosen.isEmpty, !styling else { return }
        styling = true
        Task {
            await model.apply(style, to: chosen)
            styling = false
            endSelecting()
        }
    }

    /// Photos being shared or saved from their menu, which show that they are.
    private var busy: Set<String> { Set((sharing?.photos ?? []) + (saving?.photos ?? [])) }

    private func endSelecting() {
        selection = nil
        applying = nil
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if let selection {
                let all = selection.count == photos.count
                Button(all ? .libraryDeselectAll : .librarySelectAll) {
                    self.selection = all ? [] : Set(photos.map(\.id))
                }
                .accessibilityIdentifier("library.selectAll")
            } else {
                Button(String(localized: .commonSettings), systemImage: "gearshape") { showingSettings = true }
                    .accessibilityIdentifier("library.settings")
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if selection != nil {
                Button(.commonCancel) { endSelecting() }
                    .accessibilityIdentifier("library.endSelect")
            } else {
                if !photos.isEmpty {
                    Button(.librarySelect) { selection = [] }
                        .accessibilityIdentifier("library.select")
                }
                if importing {
                    ProgressView()
                } else {
                    Menu(String(localized: .libraryAdd), systemImage: "plus") {
                        Button(String(localized: .libraryFromPhotos), systemImage: "photo.on.rectangle") { choosingPhotos = true }
                        Button(String(localized: .libraryFromFiles), systemImage: "folder") { choosingFile = true }
                    }
                    .accessibilityIdentifier("library.add")
                }
            }
        }
    }

    // MARK: Bottom

    private static let camera = "camera"

    private var chosenCount: LocalizedStringResource { chosen.isEmpty ? .librarySelectPhotos : .librarySelected(chosen.count) }

    /// The camera, at the bottom, where the composer is in a conversation and the shutter is in the
    /// camera, which grows out of it. While choosing: what to do with the chosen photos; while a
    /// style is put on, the style and Apply.
    @ToolbarContentBuilder
    private var bottomBar: some ToolbarContent {
        if selection == nil {
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button(String(localized: .cameraTitle), systemImage: "camera.fill") { showingCamera = true }
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("library.camera")
            }
            .matchedTransitionSource(id: LibraryView.camera, in: transition)
            ToolbarSpacer(.flexible, placement: .bottomBar)
        } else if let applying {
            ToolbarItem(placement: .bottomBar) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(applying.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(chosenCount)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("library.chosenCount")
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                if styling {
                    ProgressView()
                } else {
                    Button(.libraryApply) { apply(applying) }
                        .buttonStyle(.glassProminent)
                        .disabled(chosen.isEmpty)
                        .accessibilityIdentifier("library.applyStyle")
                }
            }
        } else {
            ToolbarItem(placement: .bottomBar) { ShareButton(photos: chosen) }
            ToolbarItem(placement: .bottomBar) { SaveButton(photos: chosen) }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Text(chosenCount)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .accessibilityIdentifier("library.chosenCount")
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button(String(localized: .commonDelete), systemImage: "trash", role: .destructive) { deleting = chosen }
                    .disabled(chosen.isEmpty)
                    .accessibilityIdentifier("library.delete")
            }
        }
    }

    // MARK: Adding photos

    /// Brings files into the library, one after another. `fetch` produces a temporary copy to
    /// import; `name` is the file's own, or nil for a photo from Photos, which is named for when it
    /// was taken. A single photo opens straight away; several stay in the library to look at.
    private func add(_ sources: [(name: String?, fetch: () async throws -> URL)]) {
        guard !importing, !sources.isEmpty else { return }
        importing = true
        Task {
            defer { importing = false }
            var added: [PhotoDocument] = []
            var failures: [String] = []
            for source in sources {
                do {
                    let url = try await source.fetch()
                    defer { try? FileManager.default.removeItem(at: url) }
                    added.append(try await model.library.add(from: url, name: source.name))
                } catch {
                    failures.append(String(describing: error))
                }
            }
            if sources.count == 1, let document = added.first { path = [document.id] }
            if !failures.isEmpty { problem = failures.joined(separator: "\n") }
        }
    }
}

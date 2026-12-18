import OscuruCore
import OscuruFlow
import SwiftUI

/// Home: your styles, your photos, and the camera. A photo opens as a conversation; a style is
/// tapped and then the photos it goes on; Select chooses photos to share or delete. What it shows
/// and does is `HomeScreen`'s; this draws it.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Namespace private var transition

    private var home: HomeScreen { model.home }
    private var photos: [PhotoDocument] { home.photos }

    private func send(_ action: HomeScreen.Action) {
        Task { await home.send(action) }
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.path) {
            withDialogs(withCamera(screen))
        }
    }

    private var screen: some View {
        @Bindable var home = home
        return LibraryCollection(
            model: model, photos: photos, styles: model.styles,
            styleVersions: Dictionary(model.styles.map { ($0.id, model.styleStore.version(of: $0.id)) }, uniquingKeysWith: { first, _ in first }),
            selection: $home.selection, applying: home.applying,
            working: home.working,
            deleting: home.deleting.flatMap { ids in home.deletingFrom.map { (ids: ids, from: $0) } },
            act: act
        )
        .ignoresSafeArea()
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(Text(verbatim: "Oscuru"))
        .toolbar {
            toolbar
            bottomBar
        }
        .navigationDestination(for: PhotoScreen.self) { screen in
            PhotoView(screen: screen)
        }
        .asking(for: home.screenName)
    }

    /// What a style or a photo asks for, by a tap or from its menu.
    private func act(_ action: LibraryAction) {
        switch action {
        case .open(let id): send(.open(id: id))
        case .newStyle: send(.newStyle)
        case .useStyle(let style): send(.useStyle(id: style.id))
        case .renameStyle(let style): send(.renameStyle(id: style.id))
        case .deleteStyle(let style): send(.deleteStyle(id: style.id))
        case .share(let ids, let original): send(.share(ids: ids, original: original))
        case .save(let ids): send(.save(ids: ids))
        case .select(let ids): send(.select(ids: ids))
        case .delete(let ids, let from): send(.delete(ids: ids, from: from))
        case .confirmDelete: send(.confirmDelete)
        case .cancelDelete: send(.cancelDelete)
        }
    }

    /// The camera, over everything; the photo it took last opens once it has gone.
    private func withCamera(_ content: some View) -> some View {
        content
            .fullScreenCover(
                isPresented: Binding(get: { model.camera != nil }, set: { if !$0 { model.closeCamera() } }),
                onDismiss: { model.cameraDismissed() }
            ) {
                if let camera = model.camera {
                    CameraView(camera: camera, close: { model.closeCamera() }, open: { model.closeCamera(opening: $0) })
                        .navigationTransition(.zoom(sourceID: LibraryView.camera, in: transition))
                }
            }
    }

    /// Sheets, questions and problems.
    private func withDialogs(_ content: some View) -> some View {
        @Bindable var home = home
        return content
            .sheet(item: Binding(get: { model.sheet }, set: { if $0 == nil { model.dismissSheet() } })) { sheet in
                switch sheet {
                case .settings(let screen): SettingsView(screen: screen)
                case .newStyle(let screen): NewStyleView(screen: screen)
                }
            }
            .styleNameAlert(.commonRename, isPresented: Binding(get: { home.renaming != nil }, set: { if !$0 { send(.cancelRename) } }), name: $home.styleName) {
                send(.confirmRename)
            }
            .alert(.libraryImportFailed, isPresented: Binding(get: { home.problem != nil }, set: { if !$0 { home.problem = nil } })) {
                Button(.commonOk, role: .cancel) {}
            } message: {
                Text(home.problem ?? "")
            }
            .exportProblems()
            .onChange(of: photos.isEmpty) { _, empty in
                if empty { send(.endSelecting) }
            }
            .alert(.stylePresetUnreadable, isPresented: Binding(get: { home.unreadablePreset != nil }, set: { if !$0 { home.unreadablePreset = nil } })) {
                Button(.commonOk, role: .cancel) {}
            } message: {
                Text(.stylePresetUnreadableMessage(home.unreadablePreset ?? ""))
            }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if let selection = home.selection {
                let all = selection.count == photos.count
                Button(all ? .libraryDeselectAll : .librarySelectAll) { send(all ? .deselectAll : .selectAll) }
                    .accessibilityIdentifier("library.selectAll")
            } else {
                Button(String(localized: .commonSettings), systemImage: "gearshape") { send(.openSettings) }
                    .accessibilityIdentifier("library.settings")
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if home.selection != nil {
                Button(.commonCancel) { send(.endSelecting) }
                    .accessibilityIdentifier("library.endSelect")
            } else {
                if !photos.isEmpty {
                    Button(.librarySelect) { send(.select(ids: [])) }
                        .accessibilityIdentifier("library.select")
                }
                if home.importing {
                    ProgressView()
                } else {
                    Menu(String(localized: .libraryAdd), systemImage: "plus") {
                        Button(String(localized: .libraryFromPhotos), systemImage: "photo.on.rectangle") { send(.addFromPhotos) }
                        Button(String(localized: .libraryFromFiles), systemImage: "folder") { send(.addFromFiles) }
                    }
                    .accessibilityIdentifier("library.add")
                }
            }
        }
    }

    // MARK: Bottom

    private static let camera = "camera"

    private var chosenCount: LocalizedStringResource { home.chosen.isEmpty ? .librarySelectPhotos : .librarySelected(home.chosen.count) }

    /// The camera, at the bottom, where the composer is in a conversation and the shutter is in the
    /// camera, which grows out of it. While choosing: what to do with the chosen photos; while a
    /// style is put on, the style and Apply.
    @ToolbarContentBuilder
    private var bottomBar: some ToolbarContent {
        if home.selection == nil {
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button(String(localized: .cameraTitle), systemImage: "camera.fill") { send(.openCamera) }
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("library.camera")
            }
            .matchedTransitionSource(id: LibraryView.camera, in: transition)
            ToolbarSpacer(.flexible, placement: .bottomBar)
        } else if let applying = home.applying {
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
                if home.styling {
                    ProgressView()
                } else {
                    Button(.libraryApply) { send(.applyStyle) }
                        .buttonStyle(.glassProminent)
                        .disabled(home.chosen.isEmpty)
                        .accessibilityIdentifier("library.applyStyle")
                }
            }
        } else {
            ToolbarItem(placement: .bottomBar) { ShareButton(photos: home.chosen, owner: home.screenName) }
            ToolbarItem(placement: .bottomBar) { SaveButton(photos: home.chosen) }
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
                Button(String(localized: .commonDelete), systemImage: "trash", role: .destructive) { send(.delete(ids: home.chosen)) }
                    .disabled(home.chosen.isEmpty)
                    .accessibilityIdentifier("library.delete")
                    // Asked from this button, the question comes out of it (a photo pressed asks out
                    // of the photo: `LibraryCollection`).
                    .confirmationDialog(
                        .libraryDeleteTitle(home.deleting?.count ?? 0),
                        isPresented: Binding(get: { home.deleting != nil && home.deletingFrom == nil }, set: { if !$0 { send(.cancelDelete) } }),
                        titleVisibility: .visible
                    ) {
                        Button(.commonDelete, role: .destructive) { send(.confirmDelete) }
                        Button(.commonCancel, role: .cancel) {}
                    } message: {
                        Text(.libraryDeleteMessage)
                    }
            }
        }
    }
}

import Foundation
import Observation
import OscuruCore

/// Home: the person's styles, their photos and the camera. A photo opens as a conversation; a
/// style is tapped and then the photos it goes on; Select chooses photos to share, save or delete.
@MainActor
@Observable
public final class HomeScreen: Screen {
    @ObservationIgnored private unowned let app: AppModel

    /// The photos chosen while selecting; nil when not selecting.
    public var selection: Set<String>?
    /// The style being put on the photos chosen, while choosing them.
    public private(set) var applying: Style?
    /// The style is going on the chosen photos now.
    public private(set) var styling = false
    /// Photos are being brought into the library.
    public private(set) var importing = false
    /// Photos to delete once the person says so: the chosen ones, or one pressed.
    public private(set) var deleting: [String]?
    /// The photo the delete was asked from (pressed), so that the question comes out of it; nil when
    /// asked from the bar of chosen photos, so that it comes out of the bar's button.
    public private(set) var deletingFrom: String?
    /// The style being renamed, and the name it is given.
    public private(set) var renaming: Style?
    public var styleName = ""
    /// What could not be added to the library, and why.
    public var problem: String?
    /// A file opened in the app that is not a preset Oscuru can read.
    public var unreadablePreset: String?

    init(app: AppModel) {
        self.app = app
    }

    public var photos: [PhotoDocument] { app.library.photos }
    public var styles: [Style] { app.styles }
    /// The chosen photos, in the library's order.
    public var chosen: [String] { photos.map(\.id).filter { selection?.contains($0) ?? false } }
    /// Photos the assistant is working on, or on their way out of the app.
    public var working: Set<String> {
        Set(photos.map(\.id).filter { app.isWorking(on: $0) || app.exports.isBusy([$0]) })
    }

    // MARK: Actions

    public enum Action: Decodable, Sendable {
        case open(id: String)
        case addFromPhotos
        case addFromFiles
        case openCamera
        case openSettings
        case newStyle
        case useStyle(id: String)
        case renameStyle(id: String)
        case setStyleName(name: String)
        case confirmRename
        case cancelRename
        case deleteStyle(id: String)
        case select(ids: [String])
        case toggle(id: String)
        case selectAll
        case deselectAll
        case endSelecting
        case applyStyle
        case share(ids: [String], original: Bool)
        case save(ids: [String])
        /// `from` is the photo pressed to ask, when it was; without it, the chosen photos' bar asked.
        case delete(ids: [String], from: String? = nil)
        case confirmDelete
        case cancelDelete
        case dismissProblem
    }

    public func send(_ action: Action) async {
        switch action {
        case .open(let id): app.show(photo: id)
        case .addFromPhotos: await add(.photos)
        case .addFromFiles: await add(.photoFiles)
        case .openCamera: app.openCamera()
        case .openSettings: app.present(.settings(SettingsScreen(app: app)))
        case .newStyle: app.present(.newStyle(StyleScreen(app: app, preset: nil)))
        case .useStyle(let id):
            guard let style = styles.first(where: { $0.id == id }) else { return }
            applying = style
            selection = []
        case .renameStyle(let id):
            guard let style = styles.first(where: { $0.id == id }) else { return }
            styleName = style.name
            renaming = style
        case .setStyleName(let name): styleName = name
        case .confirmRename:
            if let renaming { _ = app.styleStore.rename(id: renaming.id, to: styleName) }
            renaming = nil
        case .cancelRename: renaming = nil
        case .deleteStyle(let id): app.styleStore.delete(id: id)
        case .select(let ids): selection = Set(ids)
        case .toggle(let id):
            guard var chosen = selection else { return }
            if chosen.contains(id) { chosen.remove(id) } else { chosen.insert(id) }
            selection = chosen
        case .selectAll: if selection != nil { selection = Set(photos.map(\.id)) }
        case .deselectAll: if selection != nil { selection = [] }
        case .endSelecting: endSelecting()
        case .applyStyle: await applyStyle()
        case .share(let ids, let original): await app.share(ids, original: original, from: screenName)
        case .save(let ids): await app.save(ids)
        case .delete(let ids, let from):
            guard !ids.isEmpty else { return }
            deletingFrom = from.flatMap { from in photos.contains { $0.id == from } ? from : nil }
            deleting = ids
        case .confirmDelete:
            guard let ids = deleting else { return }
            deleting = nil
            deletingFrom = nil
            // Deleting the chosen photos ends choosing.
            let wereChosen = selection != nil && Set(ids) == Set(chosen)
            app.delete(ids)
            if wereChosen || photos.isEmpty { endSelecting() }
        case .cancelDelete:
            deleting = nil
            deletingFrom = nil
        case .dismissProblem:
            problem = nil
            unreadablePreset = nil
            app.exports.problem = nil
        }
    }

    private func endSelecting() {
        selection = nil
        applying = nil
    }

    private func applyStyle() async {
        guard let style = applying, !chosen.isEmpty, !styling else { return }
        styling = true
        await app.apply(style, to: chosen)
        styling = false
        endSelecting()
    }

    /// Brings photos into the library from the platform's picker. A single photo opens straight
    /// away; several stay in the library to look at.
    private func add(_ kind: PlatformRequests.Kind) async {
        guard !importing else { return }
        let answer = await app.requests.ask(kind, from: screenName)
        switch answer {
        case .files(let files) where !files.isEmpty:
            importing = true
            let failures = await app.add(files)
            importing = false
            if !failures.isEmpty { problem = failures.joined(separator: "\n") }
        case .failed(let message): problem = message
        default: break
        }
    }

    // MARK: Inspection

    public var screenName: String { "home" }

    public struct State: Encodable {
        public struct Photo: Encodable {
            var id: String
            var name: String
            var raw: Bool
            var working: Bool
            var edited: Bool
        }

        var photos: [Photo]
        var styles: [StyleSummary]
        var selection: [String]?
        var applying: String?
        var deleting: [String]?
        var deletingFrom: String?
        var renaming: String?
        var styleName: String?
        var problem: String?
        var unreadablePreset: String?
        var exportProblem: String?
        var saved: Int
        var busy: Bool
    }

    public var state: State {
        let working = working
        return State(
            photos: photos.map {
                .init(id: $0.id, name: $0.name, raw: $0.info.isRaw, working: working.contains($0.id), edited: $0.state != EditingState(defaults: $0.info.defaults))
            },
            styles: styles.map(StyleSummary.init),
            selection: selection.map { _ in chosen },
            applying: applying?.id,
            deleting: deleting,
            deletingFrom: deletingFrom,
            renaming: renaming?.id,
            styleName: renaming == nil ? nil : styleName,
            problem: problem,
            unreadablePreset: unreadablePreset,
            exportProblem: app.exports.problem.map { String(describing: $0) },
            saved: app.exports.saved,
            busy: importing || styling || !app.exports.sharing.isEmpty || !app.exports.saving.isEmpty
        )
    }

    public var actions: [ActionInfo] {
        if deleting != nil { return [ActionInfo("confirmDelete"), ActionInfo("cancelDelete")] }
        if renaming != nil { return [ActionInfo("setStyleName", ["name": "string"]), ActionInfo("confirmRename"), ActionInfo("cancelRename")] }
        if problem != nil || unreadablePreset != nil || app.exports.problem != nil { return [ActionInfo("dismissProblem")] }
        var list: [ActionInfo] = []
        if selection == nil {
            list += [
                ActionInfo("open", ["id": "photo id"]), ActionInfo("addFromPhotos"), ActionInfo("addFromFiles"), ActionInfo("openCamera"),
                ActionInfo("openSettings"), ActionInfo("newStyle"),
            ]
            if !styles.isEmpty {
                list += [ActionInfo("useStyle", ["id": "style id"]), ActionInfo("renameStyle", ["id": "style id"]), ActionInfo("deleteStyle", ["id": "style id"])]
            }
            if !photos.isEmpty {
                list += [
                    ActionInfo("select", ["ids": "[photo id]"]), ActionInfo("share", ["ids": "[photo id]", "original": "bool"]),
                    ActionInfo("save", ["ids": "[photo id]"]), ActionInfo("delete", ["ids": "[photo id]", "from": "photo id?"]),
                ]
            }
        } else {
            list += [ActionInfo("toggle", ["id": "photo id"]), ActionInfo("selectAll"), ActionInfo("deselectAll"), ActionInfo("endSelecting")]
            if applying != nil {
                if !chosen.isEmpty && !styling { list.append(ActionInfo("applyStyle")) }
            } else if !chosen.isEmpty {
                list += [ActionInfo("share", ["ids": "[photo id]", "original": "bool"]), ActionInfo("save", ["ids": "[photo id]"]), ActionInfo("delete", ["ids": "[photo id]", "from": "photo id?"])]
            }
        }
        return list
    }
}

/// A style as screens list it.
public struct StyleSummary: Encodable {
    var id: String
    var name: String

    init(_ style: Style) {
        id = style.id
        name = style.name
    }
}

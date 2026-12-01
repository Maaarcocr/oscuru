import Foundation
import Observation
import OscuruCore

/// A style being made, as a conversation: the assistant makes the look on a working copy of one
/// of the person's photos (`canvas`, with a conversation of its own, so the photo itself never
/// changes), names it and saves it, and changes it when asked.
@MainActor
@Observable
final class StyleSession {
    /// The working copy the look is made on, and the assistant at work on it.
    let canvas: PhotoEditor

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let folder: URL
    /// The styles there were before: the one this makes is the one that was not.
    @ObservationIgnored private let before: Set<String>

    init(model: AppModel, canvas: PhotoEditor, folder: URL) {
        self.model = model
        self.canvas = canvas
        self.folder = folder
        before = Set(model.styles.map(\.id))
    }

    /// The style this made, once the assistant has saved it; saved again as changes are asked for.
    var style: Style? { model.styles.last { !before.contains($0.id) } }

    /// Stops the assistant and lets go of the working copy and its conversation. The style, once
    /// saved, stays.
    func close() {
        model.closeCanvas(canvas)
        try? FileManager.default.removeItem(at: folder)
    }
}

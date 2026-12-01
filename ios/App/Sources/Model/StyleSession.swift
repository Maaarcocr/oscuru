import Foundation
import Observation
import OscuruCore
import UIKit

/// A style the assistant is making. The person gives pictures with the look they want, or words for
/// it; the assistant makes the look on a working copy of one of their photos (`canvas`, with a
/// conversation of its own, so the photo itself never changes), names it and saves it
/// (`photo.styles.save`), and two more of their photos show the look as it grows. Changes are asked
/// for in words, in the same conversation.
@MainActor
@Observable
final class StyleSession {
    /// The working copy the look is made on, and the assistant at work on it.
    let canvas: PhotoEditor
    /// The pictures the look comes from, as the person chose them.
    let references: [UIImage]
    /// The canvas as it is now.
    private(set) var picture: UIImage?
    /// Two more of the person's photos, with the look as it is now.
    private(set) var samples: [Sample]

    struct Sample: Identifiable {
        let id: String
        var image: UIImage?
    }

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let referenceJPEGs: [Data]
    /// The styles there were before: the one this makes is the one that was not.
    @ObservationIgnored private let before: Set<String>

    init(model: AppModel, canvas: PhotoEditor, folder: URL, references: [Data], samples: [String]) {
        self.model = model
        self.canvas = canvas
        self.folder = folder
        referenceJPEGs = references
        self.references = references.compactMap { UIImage(data: $0) }
        self.samples = samples.map { Sample(id: $0) }
        before = Set(model.styles.map(\.id))
    }

    /// The style this made, once the assistant has saved it; saved again as changes are asked for.
    var style: Style? { model.styles.last { !before.contains($0.id) } }

    /// Where a style is made, and the photos it is shown on: the newest RAW photo, which has the
    /// most latitude (else the newest photo), and the next two. Nil without photos.
    static func photos(from library: [PhotoDocument]) -> (canvas: PhotoDocument, samples: [PhotoDocument])? {
        guard let canvas = library.first(where: { $0.info.isRaw }) ?? library.first else { return nil }
        return (canvas, Array(library.filter { $0.id != canvas.id }.prefix(2)))
    }

    /// The first instruction: the pictures, then the words, in the person's language.
    func begin(words: String) {
        let count = referenceJPEGs.count
        let pictures = referenceJPEGs.enumerated().map { index, jpeg in
            LabeledImage(label: "Reference \(index + 1) of \(count), with the look to make:", jpeg: jpeg)
        }
        canvas.send("[New style] " + L10n.styleRequest(words: words, pictures: count), references: pictures)
    }

    /// Asks for a change to the look.
    func ask(_ words: String) {
        canvas.send(words)
    }

    /// The canvas and the samples, drawn again for the canvas as it is now. Until the look has been
    /// touched, the samples show as they are.
    func render() async {
        let state = canvas.state
        if let image = await canvas.picture(of: state) { picture = UIImage(cgImage: image) }
        let look = state == canvas.original ? nil : Look(state: state, defaults: canvas.info.defaults)
        for id in samples.map(\.id) {
            guard let data = await model.preview(of: id, edge: 700, look: look), let image = UIImage(data: data) else { continue }
            if let index = samples.firstIndex(where: { $0.id == id }) { samples[index].image = image }
        }
    }

    /// Stops the assistant and lets go of the working copy and its conversation. The style, once
    /// saved, stays.
    func close() {
        model.closeCanvas(canvas)
        try? FileManager.default.removeItem(at: folder)
    }
}

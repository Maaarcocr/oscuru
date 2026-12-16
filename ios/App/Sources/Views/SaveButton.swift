import OscuruFlow
import SwiftUI

/// Saves photos to the person's photo library, developed as JPEGs with their edits, in one tap.
/// The button shows a tick for a moment when they are in; Photos files each under when it was taken.
struct SaveButton: View {
    @Environment(AppModel.self) private var model
    /// The photos to save, in order.
    let photos: [String]
    @State private var saved = false

    var body: some View {
        let busy = !model.exports.saving.isDisjoint(with: photos)
        Button {
            Task {
                let before = model.exports.saved
                await model.save(photos)
                guard model.exports.saved > before else { return }
                saved = true
                try? await Task.sleep(for: .seconds(1.5))
                saved = false
            }
        } label: {
            ZStack {
                if busy {
                    ProgressView()
                } else {
                    Image(systemName: saved ? "checkmark" : "square.and.arrow.down")
                        .font(.body.weight(.semibold))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 30, height: 30)
        }
        .disabled(photos.isEmpty || busy)
        .accessibilityLabel(saved ? .saveDone : .saveTitle)
        .accessibilityIdentifier("save")
    }
}

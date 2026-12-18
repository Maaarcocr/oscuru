import OscuruCore
import OscuruFlow
import SwiftUI

/// Making a style, as a conversation: the assistant says how it can help, and the person answers
/// with words, or pictures with the look they want, or both. It works on a copy of one of their
/// photos, which does not change, names the style and saves it with theirs, and changes it when
/// asked, as in a photo's conversation. From a Lightroom preset, the style is made from its
/// settings at once, and the conversation is there to refine it. `StyleScreen` holds it.
struct NewStyleView: View {
    let screen: StyleScreen

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let conversation = screen.conversation {
                    ThreadView(conversation: conversation)
                } else if let problem = screen.problem {
                    ContentUnavailableView(
                        .styleNew, systemImage: "camera.filters", description: Text(problem == "needsPhotos" ? String(localized: .styleNeedsPhotos) : problem))
                } else {
                    ProgressView().tint(.white)
                }
            }
            .navigationTitle(screen.name ?? String(localized: .styleNew))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonDone) { Task { await screen.send(.done) } }
                        .accessibilityIdentifier("style.done")
                }
            }
        }
    }
}

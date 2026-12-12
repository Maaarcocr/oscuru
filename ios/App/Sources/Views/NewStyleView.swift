import OscuruCore
import SwiftUI

/// Making a style, as a conversation: the assistant says how it can help, and the person answers
/// with words, or pictures with the look they want, or both. It works on a copy of one of their
/// photos, which does not change, names the style and saves it with theirs, and changes it when
/// asked, as in a photo's conversation. From a Lightroom `preset`, the style is made from its
/// settings at once, and the conversation is there to refine it.
struct NewStyleView: View {
    var preset: ImportedPreset?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var session: StyleSession?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let session {
                    ThreadView(editor: session.canvas, attaching: true)
                } else if let problem {
                    ContentUnavailableView(.styleNew, systemImage: "camera.filters", description: Text(problem))
                } else {
                    ProgressView().tint(.white)
                }
            }
            .navigationTitle(session?.style?.name ?? String(localized: .styleNew))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonDone) { dismiss() }
                        .accessibilityIdentifier("style.done")
                }
            }
        }
        .task {
            guard session == nil, problem == nil else { return }
            do {
                if let made = try await model.makeStyle(from: preset) {
                    session = made
                } else {
                    problem = String(localized: .styleNeedsPhotos)
                }
            } catch {
                problem = String(describing: error)
            }
        }
        .onDisappear { session?.close() }
    }
}

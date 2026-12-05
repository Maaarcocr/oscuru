import SwiftUI

/// Saves photos to the person's photo library, developed as JPEGs with their edits, in one tap.
/// The button shows a tick for a moment when they are in; Photos files each under when it was taken.
struct SaveButton: View {
    /// The photos to save, in order.
    let photos: [String]
    @State private var request: SaveRequest?
    @State private var saved = false

    var body: some View {
        Button {
            request = SaveRequest(photos: photos)
        } label: {
            ZStack {
                if request != nil {
                    ProgressView()
                } else {
                    Image(systemName: saved ? "checkmark" : "square.and.arrow.down")
                        .font(.body.weight(.semibold))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 30, height: 30)
        }
        .disabled(photos.isEmpty || request != nil)
        .accessibilityLabel(saved ? .saveDone : .saveTitle)
        .accessibilityIdentifier("save")
        .saving($request) {
            saved = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                saved = false
            }
        }
    }
}

/// Photos asked to be saved to the person's photo library.
struct SaveRequest: Equatable {
    let id = UUID()
    let photos: [String]
}

extension View {
    /// Saves what `request` asks for (`AppModel.saveToPhotos`): felt and announced when they are
    /// in, then `saved`; a problem is said. The request is cleared once it is done.
    func saving(_ request: Binding<SaveRequest?>, saved: @escaping () -> Void = {}) -> some View {
        modifier(Saving(request: request, saved: saved))
    }
}

private struct Saving: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var request: SaveRequest?
    let saved: () -> Void
    @State private var done = 0
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .task(id: request?.id) {
                guard let request else { return }
                do {
                    try await model.saveToPhotos(request.photos)
                    done += 1
                    AccessibilityNotification.Announcement(String(localized: .saveDone)).post()
                    saved()
                } catch is PhotosAccessDenied {
                    problem = String(localized: .saveDenied)
                } catch {
                    problem = String(describing: error)
                }
                self.request = nil
            }
            .sensoryFeedback(.success, trigger: done)
            .alert(.saveFailed, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button(.commonOk, role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
    }
}

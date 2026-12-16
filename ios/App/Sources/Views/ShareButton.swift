import OscuruFlow
import SwiftUI

/// The one way photos leave the app: developed, as JPEGs, or the original files untouched (a RAW
/// stays RAW). A menu with the two, then the system share sheet (`asking(for: owner)` shows it).
struct ShareButton: View {
    @Environment(AppModel.self) private var model
    /// The photos to share, in order.
    let photos: [String]
    /// The screen sharing them, where the share sheet shows.
    let owner: String

    var body: some View {
        let busy = !model.exports.sharing.isDisjoint(with: photos)
        Menu {
            ShareChoices(photos: photos, owner: owner)
        } label: {
            ZStack {
                if busy {
                    ProgressView()
                } else {
                    Image(systemName: "square.and.arrow.up").font(.body.weight(.semibold))
                }
            }
            .frame(width: 30, height: 30)
        }
        .disabled(photos.isEmpty || busy)
        .accessibilityLabel(.shareTitle)
        .accessibilityIdentifier("share")
    }
}

/// The two ways to share, as the items of a menu: `ShareButton`'s, and a photo's when it is pressed on Home.
struct ShareChoices: View {
    @Environment(AppModel.self) private var model
    let photos: [String]
    let owner: String

    var body: some View {
        Button {
            Task { await model.share(photos, original: false, from: owner) }
        } label: {
            Text(.shareDeveloped)
            Text(.shareDevelopedFooter)
        }
        .accessibilityIdentifier("share.developed")
        Button {
            Task { await model.share(photos, original: true, from: owner) }
        } label: {
            Text(.shareOriginal)
            Text(.shareOriginalFooter)
        }
        .accessibilityIdentifier("share.original")
    }
}

extension View {
    /// What went wrong sharing or saving photos, said; and photos saved, felt and announced.
    func exportProblems() -> some View {
        modifier(ExportProblems())
    }
}

private struct ExportProblems: ViewModifier {
    @Environment(AppModel.self) private var model

    private var title: LocalizedStringResource {
        if case .shareFailed? = model.exports.problem { return .shareFailed }
        return .saveFailed
    }

    private var message: String {
        switch model.exports.problem {
        case .shareFailed(let text), .saveFailed(let text): text
        case .saveDenied: String(localized: .saveDenied)
        case nil: ""
        }
    }

    func body(content: Content) -> some View {
        @Bindable var exports = model.exports
        content
            .alert(title, isPresented: Binding(get: { exports.problem != nil }, set: { if !$0 { exports.problem = nil } })) {
                Button(.commonOk, role: .cancel) {}
            } message: {
                Text(message)
            }
            .sensoryFeedback(.success, trigger: exports.saved)
            .onChange(of: exports.saved) { AccessibilityNotification.Announcement(String(localized: .saveDone)).post() }
    }
}

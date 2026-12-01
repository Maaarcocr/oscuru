import SwiftUI
import UIKit

/// The one way photos leave the app: developed, as JPEGs, or the original files untouched (a RAW
/// stays RAW). A menu with the two, then the system share sheet.
struct ShareButton: View {
    /// The photos to share, in order.
    let photos: [String]
    @State private var request: ShareRequest?

    var body: some View {
        Menu {
            ShareChoices(photos: photos, request: $request)
        } label: {
            ZStack {
                if request != nil {
                    ProgressView()
                } else {
                    Image(systemName: "square.and.arrow.up").font(.body.weight(.semibold))
                }
            }
            .frame(width: 30, height: 30)
        }
        .disabled(photos.isEmpty || request != nil)
        .accessibilityLabel(L10n.share)
        .accessibilityIdentifier("share")
        .sharing($request)
    }
}

/// The two ways to share, as the items of a menu: `ShareButton`'s, and a photo's when it is pressed on Home.
struct ShareChoices: View {
    let photos: [String]
    @Binding var request: ShareRequest?

    var body: some View {
        Button {
            request = ShareRequest(photos: photos, original: false)
        } label: {
            Text(L10n.shareDeveloped)
            Text(L10n.shareDevelopedFooter)
        }
        .accessibilityIdentifier("share.developed")
        Button {
            request = ShareRequest(photos: photos, original: true)
        } label: {
            Text(L10n.shareOriginal)
            Text(L10n.shareOriginalFooter)
        }
        .accessibilityIdentifier("share.original")
    }
}

/// Photos asked to be shared, as developed JPEGs or as their original files.
struct ShareRequest: Equatable {
    let id = UUID()
    let photos: [String]
    let original: Bool
}

extension View {
    /// Shares what `request` asks for: the photos made into files (`AppModel.export`), then the
    /// system share sheet. The request is cleared once the files are ready or have failed.
    func sharing(_ request: Binding<ShareRequest?>) -> some View {
        modifier(Sharing(request: request))
    }
}

private struct Sharing: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var request: ShareRequest?
    @State private var shared: SharedFiles?
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .task(id: request?.id) {
                guard let request else { return }
                do {
                    shared = SharedFiles(try await model.export(request.photos, original: request.original))
                } catch {
                    problem = String(describing: error)
                }
                self.request = nil
            }
            .sheet(item: $shared) { files in
                ShareSheet(urls: files.urls).presentationDetents([.medium, .large])
            }
            .alert(L10n.exportFailed, isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button(L10n.ok, role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
    }
}

/// Files ready for the share sheet.
struct SharedFiles: Identifiable {
    let id = UUID()
    let urls: [URL]

    init(_ urls: [URL]) {
        self.urls = urls
    }
}

/// The system share sheet: save to Photos or Files, AirDrop, and so on.
struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

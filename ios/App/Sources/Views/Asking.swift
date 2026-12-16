import OscuruCore
import OscuruFlow
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A photo picked from the system library, as the file it is stored as (the RAW file when there is one).
struct PickedPhoto: Transferable {
    let url: URL

    static func keep(_ received: ReceivedTransferredFile) throws -> PickedPhoto {
        // The received file only lives for the length of this call: copy it.
        let copy = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-\(received.file.lastPathComponent)")
        try FileManager.default.copyItem(at: received.file, to: copy)
        return PickedPhoto(url: copy)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .rawImage, importing: keep)
        FileRepresentation(importedContentType: .image, importing: keep)
    }
}

extension PresetImport {
    /// Only the preset picker treats a DNG as a style. Adding a photo still imports the RAW file.
    static let contentTypes: [UTType] = [
        UTType(importedAs: "com.adobe.xmp"), UTType(importedAs: "com.adobe.lightroom.lrtemplate"), UTType(filenameExtension: "dng"),
    ].compactMap { $0 }
}

extension View {
    /// Shows the system's own screen for what the screen named `owner` asks of the platform (the
    /// photo picker, the file browser, the share sheet) and answers it with what the person chose.
    func asking(for owner: String) -> some View {
        modifier(Asking(owner: owner))
    }
}

private struct Asking: ViewModifier {
    @Environment(AppModel.self) private var model
    let owner: String
    @State private var items: [PhotosPickerItem] = []
    /// What was picked is being copied: the picker closing is not a cancel.
    @State private var loading = false

    private var request: PlatformRequests.Request? { model.requests.pending.first { $0.owner == owner } }

    private func answer(_ answer: PlatformRequests.Answer) {
        guard let request else { return }
        model.requests.answer(request.id, answer)
    }

    private var pickingPhotos: Bool {
        switch request?.kind {
        case .photos, .references: true
        default: false
        }
    }

    private var browsingFiles: Bool {
        switch request?.kind {
        case .photoFiles, .preset: true
        default: false
        }
    }

    private var maxSelection: Int? {
        if case .references(let max)? = request?.kind { return max }
        return nil
    }

    private var sharing: SharedFiles? {
        if case .share(let urls)? = request?.kind { return SharedFiles(id: request!.id, urls: urls) }
        return nil
    }

    /// A picker closed: unless what was picked is on its way, nothing was.
    private func closed() {
        let id = request?.id
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !loading, let id, model.requests.pending.contains(where: { $0.id == id }) else { return }
            model.requests.answer(id, .cancelled)
        }
    }

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: Binding(get: { pickingPhotos && !testing }, set: { if !$0 { closed() } }), selection: $items, maxSelectionCount: maxSelection,
                matching: .images, preferredItemEncoding: .current
            )
            .onChange(of: items) { _, chosen in
                guard !chosen.isEmpty else { return }
                items = []
                load(chosen)
            }
            .fileImporter(
                isPresented: Binding(get: { browsingFiles && !testing }, set: { if !$0 { closed() } }),
                allowedContentTypes: request?.kind == .preset ? PresetImport.contentTypes : [.rawImage, .image],
                allowsMultipleSelection: request?.kind == .photoFiles
            ) { result in
                loading = true
                Task {
                    defer { loading = false }
                    switch result {
                    case .success(let urls): answer(await files(urls))
                    case .failure(let error): answer(.failed(error.localizedDescription))
                    }
                }
            }
            .sheet(item: Binding(get: { sharing }, set: { if $0 == nil { answer(.done) } })) { files in
                ShareSheet(urls: files.urls).presentationDetents([.medium, .large])
            }
            .task(id: request?.id) { if testing { answerForTests() } }
    }

    /// Files from the file browser, copied while the system lets the app reach them.
    private func files(_ urls: [URL]) async -> PlatformRequests.Answer {
        let kind = request?.kind
        return await Task.detached {
            do {
                if kind == .preset {
                    guard let url = urls.first else { return .cancelled }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return .preset(try Data(contentsOf: url, options: .mappedIfSafe), fileName: url.lastPathComponent)
                }
                return .files(
                    try urls.map { url in
                        // Files outside the app need permission for the length of the copy.
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let copy = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-\(url.lastPathComponent)")
                        try FileManager.default.copyItem(at: url, to: copy)
                        return PlatformRequests.PickedFile(url: copy, name: url.lastPathComponent)
                    })
            } catch {
                return .failed(error.localizedDescription)
            }
        }.value
    }

    /// Photos from the photo library: their files, or (for a style's references) small JPEGs.
    private func load(_ chosen: [PhotosPickerItem]) {
        let references = maxSelection != nil
        loading = true
        Task {
            defer { loading = false }
            var files: [PlatformRequests.PickedFile] = []
            var pictures: [Data] = []
            for item in chosen {
                guard let photo = try? await item.loadTransferable(type: PickedPhoto.self) else { continue }
                if references {
                    let jpeg = await Task.detached {
                        defer { try? FileManager.default.removeItem(at: photo.url) }
                        return Thumbnails.image(at: photo.url, maxPixel: 1024)?.jpegData(compressionQuality: 0.85)
                    }.value
                    if let jpeg { pictures.append(jpeg) }
                } else {
                    files.append(PlatformRequests.PickedFile(url: photo.url, name: nil))
                }
            }
            answer(references ? .pictures(pictures) : .files(files))
        }
    }

    // MARK: UI tests

    private var testing: Bool { UITesting.isActive && (request?.kind == .preset || request.map { if case .references = $0.kind { true } else { false } } ?? false) }

    /// What UI tests pick, which they cannot do in the system's pickers: the preset they gave, and
    /// the showcase's pictures.
    private func answerForTests() {
        switch request?.kind {
        case .preset:
            guard let url = UITesting.pickedPreset(), let data = try? Data(contentsOf: url) else { return answer(.cancelled) }
            answer(.preset(data, fileName: url.lastPathComponent))
        case .references:
            let files = UITesting.styleReferences()
            Task {
                let pictures = await Task.detached { files.compactMap { Thumbnails.image(at: $0, maxPixel: 1024)?.jpegData(compressionQuality: 0.85) } }.value
                answer(.pictures(pictures))
            }
        default: break
        }
    }
}

/// Files ready for the share sheet.
struct SharedFiles: Identifiable {
    let id: UUID
    let urls: [URL]

    init(id: UUID = UUID(), urls: [URL]) {
        self.id = id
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

import CAndroidHost
import Foundation
import OscuruFlow

/// The person's gallery: photos added through MediaStore, into Pictures/Oscuru. Android asks no
/// permission for an app adding its own pictures.
struct AndroidPhotoLibrary: PhotoLibraryWriter {
    struct NotSaved: Error, CustomStringConvertible {
        let file: String
        var description: String { "\(file) could not be added to the gallery" }
    }

    func requestAddAccess() async -> Bool { true }

    func add(_ files: [URL]) async throws {
        for file in files where oscuru_host_save(file.path) == 0 {
            throw NotSaved(file: file.lastPathComponent)
        }
    }
}

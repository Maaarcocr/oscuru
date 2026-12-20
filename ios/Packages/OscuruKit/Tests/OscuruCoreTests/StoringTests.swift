import Foundation
import Testing

@testable import OscuruCore

struct StoringTests {
    @Test func storesWholeFilesAndReplacesThemAtomically() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "storing-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "photo.bin")
        let big = Data((0..<3_000_001).map { UInt8($0 % 251) })
        try big.store(to: file)
        #expect(try Data(contentsOf: file) == big)
        // Shorter over longer: nothing of the old file is left.
        try Data("short".utf8).store(to: file)
        #expect(try Data(contentsOf: file) == Data("short".utf8))
        try big.store(to: file, atomically: true)
        #expect(try Data(contentsOf: file) == big)
        // No temporary file is left beside it.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["photo.bin"])
        // A folder that doesn't exist fails, and leaves nothing.
        #expect(throws: (any Error).self) { try big.store(to: folder.appending(path: "missing/photo.bin"), atomically: true) }
    }
}

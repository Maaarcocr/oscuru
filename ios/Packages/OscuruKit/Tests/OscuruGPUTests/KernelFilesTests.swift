import Foundation
import XCTest

@testable import OscuruCore
@testable import OscuruGPU

/// OscuruGPU's kernels are read from the module's own bundle when no host loader is set (the
/// iPhone app, every test), so the loader changes no pixel there; a host's loader hands over the
/// same text.
final class KernelFilesTests: XCTestCase {
    private func kernels() throws -> [String] {
        let folder = try XCTUnwrap(KernelLibrary.bundle.resourceURL?.appending(path: "Kernels"))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".wgsl") }
            .map { String($0.dropLast(5)) }
        XCTAssertFalse(names.isEmpty)
        return names.sorted()
    }

    func testWithoutALoaderEveryKernelIsTheBundles() throws {
        XCTAssertNil(Resources.loader)
        for name in try kernels() {
            let bundled = try XCTUnwrap(KernelLibrary.bundle.url(forResource: name, withExtension: "wgsl", subdirectory: "Kernels"), name)
            XCTAssertEqual(KernelLibrary.url(name), bundled, name)
            XCTAssertTrue(bundled.path.hasPrefix(KernelLibrary.bundle.bundlePath), name)
        }
    }

    func testAFolderLoaderHandsOverTheSameText() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "kernels-\(UUID().uuidString)")
        let folder = root.appending(path: "OscuruGPU")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = try XCTUnwrap(KernelLibrary.bundle.resourceURL?.appending(path: "Kernels"))
        try FileManager.default.copyItem(at: bundled, to: folder.appending(path: "Kernels"))
        Resources.loader = FolderResources(root: root)
        defer { Resources.loader = nil }
        for name in try kernels() {
            let loaded = try XCTUnwrap(KernelLibrary.url(name), name)
            XCTAssertTrue(loaded.path.hasPrefix(root.path), name)
            let own = try XCTUnwrap(KernelLibrary.bundle.url(forResource: name, withExtension: "wgsl", subdirectory: "Kernels"))
            XCTAssertEqual(try Data(contentsOf: loaded), try Data(contentsOf: own), name)
        }
    }
}

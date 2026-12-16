import Foundation
import XCTest

@testable import OscuruCore

/// The camera colour library and responses are read from the module's own bundle when no host
/// loader is set (the iPhone app, every test), so the loader changes no pixel there; a host's
/// loader hands over the same bytes.
final class ResourcesTests: XCTestCase {
    private let files = [("CameraLibrary", "bin"), ("CameraResponses", "plist")]

    func testWithoutALoaderTheFilesAreTheBundles() throws {
        XCTAssertNil(Resources.loader)
        for (name, ext) in files {
            let bundled = try XCTUnwrap(CameraResponse.bundle.url(forResource: name, withExtension: ext), "\(name).\(ext)")
            XCTAssertEqual(CameraResponse.url(name, ext), bundled, "\(name).\(ext)")
            XCTAssertTrue(bundled.path.hasPrefix(CameraResponse.bundle.bundlePath), "\(name).\(ext)")
        }
    }

    func testAFolderLoaderHandsOverTheSameBytes() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "resources-\(UUID().uuidString)")
        let folder = root.appending(path: "OscuruCore")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, ext) in files {
            let bundled = try XCTUnwrap(CameraResponse.bundle.url(forResource: name, withExtension: ext))
            try FileManager.default.copyItem(at: bundled, to: folder.appending(path: "\(name).\(ext)"))
        }
        Resources.loader = FolderResources(root: root)
        defer { Resources.loader = nil }
        for (name, ext) in files {
            let loaded = try XCTUnwrap(CameraResponse.url(name, ext), "\(name).\(ext)")
            XCTAssertTrue(loaded.path.hasPrefix(root.path), "\(name).\(ext)")
            let bundled = try XCTUnwrap(CameraResponse.bundle.url(forResource: name, withExtension: ext))
            XCTAssertEqual(try Data(contentsOf: loaded), try Data(contentsOf: bundled), "\(name).\(ext)")
        }
        XCTAssertNil(CameraResponse.url("Missing", "bin"), "a loader's missing file is missing, not the bundle's")
    }
}

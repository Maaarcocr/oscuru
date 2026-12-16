import Foundation

/// Where the package's files are found: the camera colour library, the camera responses and the
/// renderer's and RAW developer's WGSL kernels. SwiftPM's own lookup (`Bundle.module`) finds them
/// beside a test runner, in a macOS tool and in the iPhone app. A host it cannot serve, such as
/// an Android app (which keeps them as assets inside its package), sets `Resources.loader` before
/// anything is opened and hands them over itself.
public protocol ResourceLoader: Sendable {
    /// The file `name` (with its extension) of `module` ("OscuruCore", "OscuruGPU", "OscuruRaw"),
    /// in `subdirectory` when given, as a file on disk; nil when the host has no such file.
    func url(module: String, name: String, subdirectory: String?) -> URL?
}

public enum Resources {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var installed: (any ResourceLoader)?

    /// The host's loader; nil uses `Bundle.module`. Set it once, before the first photo is opened:
    /// what is read is kept.
    public static var loader: (any ResourceLoader)? {
        get { lock.withLock { installed } }
        set { lock.withLock { installed = newValue } }
    }

    /// The file from the host's loader when there is one, otherwise from the module's own bundle.
    public static func url(module: String, name: String, subdirectory: String? = nil, bundled: () -> URL?) -> URL? {
        if let loader { return loader.url(module: module, name: name, subdirectory: subdirectory) }
        return bundled()
    }
}

/// A loader that finds every module's files under one folder: `<root>/<module>/<subdirectory>/<name>`.
/// What a host that unpacks the package's files itself (an Android app, from its assets) uses.
public struct FolderResources: ResourceLoader {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func url(module: String, name: String, subdirectory: String?) -> URL? {
        var url = root.appending(path: module, directoryHint: .isDirectory)
        if let subdirectory { url = url.appending(path: subdirectory, directoryHint: .isDirectory) }
        url = url.appending(path: name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Android)
    import Android
#endif

#if !canImport(Darwin)
    // The system's own calls, which Data's methods of the same names hide inside its extension.
    private func systemOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 { open(path, flags, mode) }
    private func systemWrite(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { write(descriptor, bytes, count) }
    private func systemClose(_ descriptor: Int32) -> Int32 { close(descriptor) }
#endif

extension Data {
    /// Writes the bytes to `url` and returns once the system has them, as Apple's Foundation does:
    /// they outlive the app being closed or stopped, but aren't forced onto the storage. Foundation
    /// off Apple's systems syncs every `write(to:)`, which kept a Pixel 10 Pro shot's 25 MB original
    /// waiting 50-115 ms on the storage before it could be opened. `atomically`: through a
    /// temporary file beside it, renamed over it, so a reader sees the old file or the whole new one.
    public func store(to url: URL, atomically: Bool = false) throws {
        #if canImport(Darwin)
            try write(to: url, options: atomically ? .atomic : [])
        #else
            let target = url.path
            let path = atomically ? url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)").path : target
            let descriptor = systemOpen(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target]) }
            var failed = false
            withUnsafeBytes { bytes in
                guard var at = bytes.baseAddress else { return }
                var left = bytes.count
                while left > 0 {
                    let written = systemWrite(descriptor, at, left)
                    if written < 0 {
                        if errno == EINTR { continue }
                        failed = true
                        return
                    }
                    at += written
                    left -= written
                }
            }
            if systemClose(descriptor) != 0 { failed = true }
            if !failed, atomically, rename(path, target) != 0 { failed = true }
            if failed {
                if atomically { unlink(path) }
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target])
            }
        #endif
    }
}

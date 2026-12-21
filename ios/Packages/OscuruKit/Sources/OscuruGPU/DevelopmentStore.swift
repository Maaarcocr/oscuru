import Foundation
import OscuruCore

/// Developments kept on disk between openings of a photo: developing is deterministic, so a photo
/// opened again (another launch, after its photo was let go) reads the picture its RAW gave last
/// time instead of developing it again. A development is found by everything it comes from: the
/// file (`KeptDevelopments.identity`), the scale, the raw settings (white balance, noise reduction,
/// colour, frames) and the engine's build (`version`), so a new build develops afresh. Only
/// developments up to `mostBytes` are kept (a photo's screen-sized one, not a full-size export's),
/// the ones used least lately let go past `room`.
public final class DevelopmentStore: @unchecked Sendable {
    /// The store developments are kept in, when the host keeps them (set once, at launch).
    nonisolated(unsafe) public static var shared: DevelopmentStore?

    public let folder: URL
    public let version: String
    public let room: Int
    public let mostBytes: Int

    private let lock = NSLock()
    private let writing = DispatchQueue(label: "oscuru.development-store", qos: .utility)
    private static let magic = Data("OSCURU-DEVELOPMENT-1\n".utf8)

    /// Keeps developments in `folder` for the engine's build `version`; the folder's files from
    /// other builds are let go.
    public init(folder: URL, version: String, room: Int = 1_500_000_000, mostBytes: Int = 48_000_000) {
        self.folder = folder
        self.version = version
        self.room = room
        self.mostBytes = mostBytes
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let mine = Self.prefix(version)
        writing.async {
            for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            where !file.lastPathComponent.hasPrefix(mine) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// The development `key` names, `width` × `height` RGBA half floats, when one is kept.
    func load(_ key: String, width: Int, height: Int) -> Data? {
        let started = DispatchTime.now().uptimeNanoseconds
        let url = file(key)
        // Mapped (files are written whole, by rename): Foundation off Apple's systems reads the whole
        // file for `.mappedIfSafe`, a copy before the pixels' own.
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        let header = header(key, width: width, height: height)
        let bytes = width * height * PixelFormat.rgba16Float.bytesPerPixel
        guard data.count == header.count + bytes, data.prefix(header.count) == header else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        // Used now: the last to go.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        let pixels = data.subdata(in: header.count..<data.count)
        GPU.trace?("Store: read a \(width) × \(height) development in \((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) ms")
        return pixels
    }

    /// Whether the development `key` names is kept.
    func has(_ key: String) -> Bool { FileManager.default.fileExists(atPath: file(key).path) }

    /// Keeps a development (its pixels got and written whole, away from the caller: getting them
    /// may wait for the graphics processor), then lets the least used go past `room`.
    func save(_ key: String, width: Int, height: Int, pixels: @escaping @Sendable () -> Data?) {
        let url = file(key), room = room, folder = folder, header = header(key, width: width, height: height), mostBytes = mostBytes
        writing.async {
            guard let pixels = pixels(), pixels.count == width * height * PixelFormat.rgba16Float.bytesPerPixel, pixels.count <= mostBytes else { return }
            var data = header
            data.append(pixels)
            try? data.store(to: url, atomically: true)
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            var files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []).compactMap { file -> (URL, Date, Int)? in
                guard let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
                return (file, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
            }
            files.sort { $0.1 < $1.1 }
            var total = files.reduce(0) { $0 + $1.2 }
            for (file, _, size) in files where total > room && file != url {
                try? FileManager.default.removeItem(at: file)
                total -= size
            }
        }
    }

    /// Waits for the developments being written (before a tool exits, tests).
    public func settle() { writing.sync {} }

    private func file(_ key: String) -> URL {
        folder.appending(path: Self.prefix(version) + Self.hash(key) + ".dev")
    }

    private static func prefix(_ version: String) -> String { hash(version) + "-" }

    /// What a file starts with: its size and whole key, the build's included.
    private func header(_ key: String, width: Int, height: Int) -> Data {
        var data = Self.magic
        data.append(Data("\(width) \(height) \(version)\n\(key)\n".utf8))
        return data
    }

    /// Two 64-bit FNV-1a hashes of the text (with different starts), as 32 hex digits: a name for
    /// the file. The file's header holds the whole key, checked on reading.
    private static func hash(_ text: String) -> String {
        var a: UInt64 = 0xcbf2_9ce4_8422_2325, b: UInt64 = 0x8422_2325_cbf2_9ce4
        for byte in text.utf8 {
            a = (a ^ UInt64(byte)) &* 0x100_0000_01b3
            b = (b ^ UInt64(byte)) &* 0x100_0000_01b3
            b = b &+ (b >> 29)
        }
        // FNV's last bytes barely reach its high bits: mixed through (MurmurHash3's finish).
        func mixed(_ x: UInt64) -> UInt64 {
            var x = x
            x ^= x >> 33
            x &*= 0xff51_afd7_ed55_8ccd
            x ^= x >> 33
            x &*= 0xc4ce_b9fe_1a85_ec53
            return x ^ (x >> 33)
        }
        return String(format: "%016llx%016llx", mixed(a), mixed(b))
    }
}

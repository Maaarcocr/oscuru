import Foundation
import OscuruCore
import OscuruGPU

/// The RAW developer's WGSL, kept as files in `Kernels/` and read once. A `//! raw "name"` line
/// brings in `Kernels/name.wgsl` (each file once); `{{FORMAT}}` is the storage format a kernel
/// writes, where it takes one, and `{{FORMAT2}}` its second.
enum RawKernels {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sources: [String: String] = [:]

    /// Whether the noise reduction's 5 × 5 steps read their taps straight from the textures (each
    /// kernel's `direct` entry) rather than from lattice tiles in workgroup memory: the same sums in
    /// the same order. For measuring which a graphics processor runs faster.
    nonisolated(unsafe) static var direct = false
    static func tiledEntry(_ name: String) -> String { direct && RawWork.tiled.contains(name) ? "direct" : "main" }

    /// This module's own files, as SwiftPM packs them.
    static let bundle = Bundle.module

    /// Where `Kernels/<name>.wgsl` is read from: the host's loader when it has one, else the bundle.
    static func url(_ name: String) -> URL? {
        Resources.url(module: "OscuruRaw", name: "\(name).wgsl", subdirectory: "Kernels") {
            bundle.url(forResource: name, withExtension: "wgsl", subdirectory: "Kernels")
        }
    }

    /// The kernel `entry` of `Kernels/<name>.wgsl`, compiled once per graphics processor (it keeps
    /// what it compiled).
    static func kernel(_ gpu: GPU, _ name: String, entry: String = "main", format: PixelFormat? = nil, second: PixelFormat? = nil) throws -> Kernel {
        try gpu.rawKernel(name, entry: entry, format: format, second: second) {
            var source = try resolved(name)
            var label = "raw.\(name).\(entry)"
            if let format {
                source = source.replacingOccurrences(of: "{{FORMAT}}", with: format.wgsl)
                label += "[\(format.wgsl)]"
            }
            if let second {
                source = source.replacingOccurrences(of: "{{FORMAT2}}", with: second.wgsl)
                label += "[\(second.wgsl)]"
            }
            return (source, label)
        }
    }

    /// `Kernels/<name>.wgsl` with its `//! raw` lines replaced by those files.
    static func resolved(_ name: String) throws -> String {
        if let cached = lock.withLock({ sources[name] }) { return cached }
        var included: Set<String> = []
        let text = try resolve(name, included: &included)
        lock.withLock { sources[name] = text }
        return text
    }

    private static func resolve(_ name: String, included: inout Set<String>) throws -> String {
        guard let url = url(name),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { throw GPUError.invalid("there is no RAW kernel file \(name).wgsl") }
        included.insert(name)
        var lines: [String] = []
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("//! raw ") else {
                lines.append(String(line))
                continue
            }
            let parts = trimmed.split(separator: "\"")
            guard parts.count >= 2 else { throw GPUError.invalid("a malformed include in \(name).wgsl: \(trimmed)") }
            let other = String(parts[1])
            if included.contains(other) { continue }
            lines.append(try resolve(other, included: &included))
        }
        return lines.joined(separator: "\n")
    }
}

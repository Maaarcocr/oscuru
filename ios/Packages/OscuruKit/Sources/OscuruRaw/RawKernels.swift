import Foundation
import OscuruGPU

/// The RAW developer's WGSL, kept as files in `Kernels/` and read once. A `//! raw "name"` line
/// brings in `Kernels/name.wgsl` (each file once); `{{FORMAT}}` is the storage format a kernel
/// writes, where it takes one, and `{{FORMAT2}}` its second.
enum RawKernels {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sources: [String: String] = [:]

    /// The kernel `entry` of `Kernels/<name>.wgsl`, compiled once per graphics processor (it keeps
    /// what it compiled).
    static func kernel(_ gpu: GPU, _ name: String, entry: String = "main", format: PixelFormat? = nil, second: PixelFormat? = nil) throws -> Kernel {
        var source = try resolved(name)
        var label = "raw.\(name).\(entry)"
        if let format {
            source = source.replacingOccurrences(of: "{{FORMAT}}", with: format.wgslName)
            label += "[\(format.wgslName)]"
        }
        if let second {
            source = source.replacingOccurrences(of: "{{FORMAT2}}", with: second.wgslName)
            label += "[\(second.wgslName)]"
        }
        return try gpu.kernel(source, entry: entry, label: label)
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
        guard let url = Bundle.module.url(forResource: name, withExtension: "wgsl", subdirectory: "Kernels"),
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

extension PixelFormat {
    /// The format's name in WGSL, for a kernel's storage texture.
    var wgslName: String {
        switch self {
        case .rgba8Unorm: "rgba8unorm"
        case .r8Unorm: "r8unorm"
        case .rgba16Float: "rgba16float"
        case .rgba32Float: "rgba32float"
        case .r32Float: "r32float"
        case .rg32Float: "rg32float"
        case .r16Float: "r16float"
        }
    }
}

import Foundation
import OscuruCore

/// OscuruGPU's WGSL, kept as files in `Kernels/` and read once.
enum KernelLibrary {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sources: [String: String] = [:]

    /// This module's own files, as SwiftPM packs them.
    static let bundle = Bundle.module

    /// Where `Kernels/<name>.wgsl` is read from: the host's loader when it has one, else the bundle.
    static func url(_ name: String) -> URL? {
        Resources.url(module: "OscuruGPU", name: "\(name).wgsl", subdirectory: "Kernels") {
            bundle.url(forResource: name, withExtension: "wgsl", subdirectory: "Kernels")
        }
    }

    /// The text of `Kernels/<name>.wgsl`.
    static func source(_ name: String) throws -> String {
        if let cached = lock.withLock({ sources[name] }) { return cached }
        guard let url = url(name),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { throw GPUError.invalid("there is no kernel file \(name).wgsl") }
        lock.withLock { sources[name] = text }
        return text
    }

    /// `source` with every `{{NAME}}` replaced by `constants[NAME]`; a name left without a value is
    /// a mistake in the caller.
    static func substitute(_ source: String, _ constants: [String: String]) throws -> String {
        var text = source
        for (name, value) in constants { text = text.replacingOccurrences(of: "{{\(name)}}", with: value) }
        if let open = text.range(of: "{{"), let close = text[open.upperBound...].range(of: "}}") {
            throw GPUError.invalid("the kernel needs a value for \(text[open.upperBound..<close.lowerBound])")
        }
        return text
    }

    /// `source` with every `//! include "name"` line replaced by that file, each file once.
    static func resolveIncludes(_ source: String) throws -> String {
        var included: Set<String> = []
        return try resolve(source, included: &included)
    }

    private static func resolve(_ source: String, included: inout Set<String>) throws -> String {
        guard source.contains("//! include") else { return source }
        var lines: [String] = []
        for line in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("//! include") else {
                lines.append(String(line))
                continue
            }
            let parts = trimmed.split(separator: "\"")
            guard parts.count >= 2 else { throw GPUError.invalid("a malformed include: \(trimmed)") }
            let name = String(parts[1])
            if included.contains(name) { continue }
            included.insert(name)
            lines.append("// ---- \(name).wgsl")
            lines.append(try resolve(try KernelLibrary.source(name), included: &included))
            lines.append("// ---- end of \(name).wgsl")
        }
        return lines.joined(separator: "\n")
    }

    /// The `@workgroup_size` of entry point `entry`, which must be given as literal numbers.
    static func workgroupSize(of entry: String, in source: String) throws -> (x: Int, y: Int, z: Int) {
        guard let function = source.range(of: "fn \(entry)(") ?? source.range(of: "fn \(entry) (") else {
            throw GPUError.invalid("there is no entry point \(entry)")
        }
        let before = source[..<function.lowerBound]
        guard let attribute = before.range(of: "@workgroup_size(", options: .backwards) else {
            throw GPUError.invalid("\(entry) has no @workgroup_size")
        }
        let rest = before[attribute.upperBound...]
        guard let close = rest.firstIndex(of: ")") else { throw GPUError.invalid("\(entry)'s @workgroup_size is not closed") }
        let numbers = rest[..<close].split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !numbers.isEmpty, numbers.count <= 3, numbers.allSatisfy({ ($0 ?? 0) > 0 }) else {
            throw GPUError.invalid("\(entry)'s @workgroup_size must be literal numbers")
        }
        let values = numbers.compactMap { $0 }
        return (values[0], values.count > 1 ? values[1] : 1, values.count > 2 ? values[2] : 1)
    }
}

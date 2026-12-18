import Foundation
import OscuruCore
import OscuruONNX

/// SAM 3.1 on Android: its three models run by Google's LiteRT, on the phone's graphics chip where
/// it can (the host's `Masks.kt`), with `SAM3Finder`'s own logic around them, as on the iPhone.
/// The image model is four LiteRT files run one after the other; what it makes of a picture
/// stays with the host, and this hands `SAM3Finder` a stand-in for it: the number of the reading.
/// The detector and the tracker are asked about that reading, and say so if it has moved on.
public final class LiteRTMasks: SAM3Accelerator, @unchecked Sendable {
    /// Where the host keeps SAM 3.1's files on this phone (`prompts.bin` beside the models), or nil
    /// when this build has none.
    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    /// The host has SAM 3.1 when `prompts.bin` is in its folder (it puts it there with the models).
    public static func available(in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(SAM3Finder.File.prompts.rawValue).path)
    }

    public func runs(_ file: SAM3Finder.File) -> Bool { file != .prompts }

    public func run(_ file: SAM3Finder.File, _ inputs: [ONNXModel.Input], outputs: [String]) throws -> [ONNXModel.Output] {
        let named = Dictionary(inputs.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        switch file {
        case .image:
            guard let pixels = named["pixels"]?.floats else { throw ONNXModel.Failure(description: "image: no pixels") }
            let reply = try HostCalls.shared.wait(["call": .string("masks"), "step": .string("read")], body: Self.bytes(pixels))
            guard let reading = reply.json["reading"]?.doubleValue else { throw ONNXModel.Failure(description: "image: no reading") }
            // d0, d1, d2, t0, t1, t2: each stands for the reading the host keeps.
            return outputs.map { _ in ONNXModel.Output(shape: [1], values: [Float(reading)]) }
        case .detect:
            guard let words = named["prompt"]?.floats, let valid = named["valid"]?.integers else { throw ONNXModel.Failure(description: "detect: no prompt") }
            let reply = try HostCalls.shared.wait(
                ["call": .string("masks"), "step": .string("detect"), "reading": .number(try Self.reading(named["d0"])), "valid": .array(valid.map { .number(Double($0)) })],
                body: Self.bytes(words))
            return try Self.outputs(reply, outputs)
        case .tap:
            guard let points = named["points"]?.floats, let labels = named["labels"]?.integers else { throw ONNXModel.Failure(description: "tap: no points") }
            let reply = try HostCalls.shared.wait(
                ["call": .string("masks"), "step": .string("tap"), "reading": .number(try Self.reading(named["t0"])), "labels": .array(labels.map { .number(Double($0)) })],
                body: Self.bytes(points))
            return try Self.outputs(reply, outputs)
        case .prompts:
            throw ONNXModel.Failure(description: "prompts.bin is not a model")
        }
    }

    public func letGo() {
        _ = try? HostCalls.shared.wait(["call": .string("masks"), "step": .string("letGo")])
    }

    /// The reading a stand-in names.
    private static func reading(_ input: ONNXModel.Input?) throws -> Double {
        guard let value = input?.floats?.first else { throw ONNXModel.Failure(description: "no reading of the picture") }
        return Double(value)
    }

    private static func bytes(_ floats: [Float]) -> Data {
        floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// The host's outputs, by name: `outputs` in its JSON gives each one's name and shape, in the
    /// order their floats follow one another in the body (little-endian, as Android's are).
    private static func outputs(_ reply: HostCalls.Reply, _ wanted: [String]) throws -> [ONNXModel.Output] {
        guard let listed = reply.json["outputs"]?.arrayValue, let body = reply.body else { throw ONNXModel.Failure(description: "no outputs") }
        var found: [String: ONNXModel.Output] = [:]
        var offset = 0
        try body.withUnsafeBytes { raw in
            for entry in listed {
                guard let object = entry.objectValue, let name = object["name"]?.stringValue, let shape = object["shape"]?.arrayValue?.compactMap({ $0.doubleValue }) else {
                    throw ONNXModel.Failure(description: "an output without a name or shape")
                }
                let dimensions = shape.map { Int($0) }
                let count = dimensions.reduce(1, *)
                guard offset + count * 4 <= raw.count else { throw ONNXModel.Failure(description: "\(name): body too short") }
                let values = [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
                    _ = UnsafeMutableRawBufferPointer(buffer).copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + count * 4)]))
                    initialized = count
                }
                found[name] = ONNXModel.Output(shape: dimensions, values: values)
                offset += count * 4
            }
        }
        return try wanted.map { name in
            guard let output = found[name] else { throw ONNXModel.Failure(description: "no output \(name)") }
            return output
        }
    }
}

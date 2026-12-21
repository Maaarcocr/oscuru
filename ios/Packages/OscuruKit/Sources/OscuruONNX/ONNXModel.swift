import CONNXRuntime
import Foundation

/// An ONNX model run with ONNX Runtime (`CONNXRuntime`), on float and int64 tensors.
public final class ONNXModel: @unchecked Sendable {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String

        public init(description: String) {
            self.description = description
        }
    }

    /// An input: its name, shape and values.
    public struct Input {
        public let name: String
        public let shape: [Int64]
        public let floats: [Float]?
        public let integers: [Int64]?

        public init(_ name: String, shape: [Int], _ values: [Float]) {
            precondition(shape.reduce(1, *) == values.count, "\(name): \(values.count) values for shape \(shape)")
            self.name = name
            self.shape = shape.map(Int64.init)
            floats = values
            integers = nil
        }

        public init(_ name: String, shape: [Int], integers values: [Int64]) {
            precondition(shape.reduce(1, *) == values.count, "\(name): \(values.count) values for shape \(shape)")
            self.name = name
            self.shape = shape.map(Int64.init)
            floats = nil
            integers = values
        }
    }

    /// An output: its shape and values.
    public struct Output {
        public let shape: [Int]
        public let values: [Float]

        public init(shape: [Int], values: [Float]) {
            self.shape = shape
            self.values = values
        }
    }

    private let model: OpaquePointer
    /// One run at a time.
    private let lock = NSLock()

    /// A C string written into `buffer`.
    private static func text(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Loads ONNX Runtime from `library` once, for every model after.
    public static func load(library: String) throws {
        var error = [CChar](repeating: 0, count: 512)
        guard oscuru_onnx_load(library, &error, error.count) == 0 else { throw Failure(description: Self.text(error)) }
    }

    /// The model at `url`, run with up to `threads` threads (0: ONNX Runtime's choice).
    public init(_ url: URL, threads: Int = 0) throws {
        var error = [CChar](repeating: 0, count: 512)
        guard let model = oscuru_onnx_open(url.path, Int32(threads), &error, error.count) else {
            throw Failure(description: "\(url.lastPathComponent): \(Self.text(error))")
        }
        self.model = model
    }

    deinit {
        oscuru_onnx_close(model)
    }

    /// Runs the model, returning the outputs named, in order.
    public func run(_ inputs: [Input], outputs names: [String]) throws -> [Output] {
        try lock.withLock {
            var error = [CChar](repeating: 0, count: 512)
            var outputs = [OscuruONNXOutput](repeating: OscuruONNXOutput(), count: names.count)
            // Every name, shape and value buffer stays put for the run.
            let inputNames = inputs.map { strdup($0.name) }
            let outputNames = names.map { UnsafePointer(strdup($0)) }
            defer {
                inputNames.forEach { free($0) }
                outputNames.forEach { free(UnsafeMutablePointer(mutating: $0)) }
            }
            let shapes = inputs.map { input -> UnsafeMutablePointer<Int64> in
                let shape = UnsafeMutablePointer<Int64>.allocate(capacity: max(1, input.shape.count))
                shape.initialize(from: input.shape, count: input.shape.count)
                return shape
            }
            let buffers = inputs.map { input -> UnsafeMutableRawPointer in
                if let floats = input.floats {
                    let buffer = UnsafeMutablePointer<Float>.allocate(capacity: max(1, floats.count))
                    buffer.initialize(from: floats, count: floats.count)
                    return UnsafeMutableRawPointer(buffer)
                }
                let integers = input.integers ?? []
                let buffer = UnsafeMutablePointer<Int64>.allocate(capacity: max(1, integers.count))
                buffer.initialize(from: integers, count: integers.count)
                return UnsafeMutableRawPointer(buffer)
            }
            defer {
                shapes.forEach { $0.deallocate() }
                buffers.forEach { $0.deallocate() }
            }
            let described = inputs.indices.map { index in
                OscuruONNXInput(
                    name: inputNames[index], type: inputs[index].floats == nil ? 7 : 1, data: buffers[index], shape: shapes[index],
                    rank: Int32(inputs[index].shape.count))
            }
            let status = described.withUnsafeBufferPointer { inputBuffer in
                outputNames.withUnsafeBufferPointer { nameBuffer in
                    outputs.withUnsafeMutableBufferPointer { outputBuffer in
                        oscuru_onnx_run(
                            model, inputBuffer.baseAddress, Int32(inputs.count), nameBuffer.baseAddress, outputBuffer.baseAddress, Int32(names.count), &error,
                            error.count)
                    }
                }
            }
            guard status == 0 else { throw Failure(description: Self.text(error)) }
            return outputs.map { output in
                let shape: [Int] = withUnsafeBytes(of: output.shape) { raw in
                    let all = raw.bindMemory(to: Int64.self)
                    return (0..<Int(output.rank)).map { Int(all[$0]) }
                }
                let values = Array(UnsafeBufferPointer(start: output.data, count: output.count))
                oscuru_onnx_free(output.data)
                return Output(shape: shape, values: values)
            }
        }
    }
}

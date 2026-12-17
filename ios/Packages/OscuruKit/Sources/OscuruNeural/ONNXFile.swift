import Foundation

/// The parts of an ONNX model file that its weights need: each initializer (name, shape, type and
/// where its bytes are, in the file or in its external data file) and each node (name, operator,
/// inputs, integer attributes). A small reader of ONNX's protocol buffers, so OscuruNeural runs a
/// model from the very files ONNX Runtime reads, byte for byte the same weights.
public struct ONNXFile: Sendable {
    public enum Failure: Error, CustomStringConvertible {
        case malformed(String)
        case missing(String)

        public var description: String {
            switch self {
            case .malformed(let what): "the ONNX file is malformed: \(what)"
            case .missing(let what): "the ONNX file has no \(what)"
            }
        }
    }

    /// ONNX's element types this reader knows.
    public enum ElementType: Int, Sendable {
        case float = 1, uint8 = 2, int8 = 3, uint16 = 4, int16 = 5, int32 = 6, int64 = 7, bool = 9, float16 = 10, double = 11
        case uint32 = 12, uint64 = 13, bfloat16 = 16

        var size: Int {
            switch self {
            case .uint8, .int8, .bool: 1
            case .float16, .bfloat16, .uint16, .int16: 2
            case .float, .int32, .uint32: 4
            case .int64, .double, .uint64: 8
            }
        }
    }

    public struct Initializer: Sendable {
        public let name: String
        public let shape: [Int]
        public let type: ElementType
        /// Where its bytes are: in the model file itself, or at an offset of the external data file.
        let inFile: Range<Int>?
        let external: (location: String, offset: Int, length: Int)?

        public var count: Int { shape.reduce(1, *) }
    }

    public struct Node: Sendable {
        public let name: String
        public let op: String
        public let inputs: [String]
        public let outputs: [String]
        public let integers: [String: Int]
    }

    public let initializers: [String: Initializer]
    public let nodes: [Node]
    /// The graph's inputs and their shapes (-1 where a dimension is named, not fixed).
    public let inputs: [String: [Int]]
    private let model: Data
    private let folder: URL
    private let externalFiles: [String: Data]

    /// Reads `url`; its external data files (in the same folder) are mapped, not read.
    public init(_ url: URL) throws {
        model = try Data(contentsOf: url, options: .alwaysMapped)
        folder = url.deletingLastPathComponent()
        var initializers: [String: Initializer] = [:]
        var nodes: [Node] = []
        var inputs: [String: [Int]] = [:]
        try model.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var reader = Reader(bytes: bytes, range: 0..<bytes.count)
            while let (field, value) = try reader.next() {
                guard field == 7, case .bytes(let graph) = value else { continue }
                var graphReader = Reader(bytes: bytes, range: graph)
                while let (graphField, graphValue) = try graphReader.next() {
                    guard case .bytes(let range) = graphValue else { continue }
                    if graphField == 1 {
                        nodes.append(try Self.node(bytes, range))
                    } else if graphField == 5 {
                        // Initializers of types this reader does not know are left out.
                        if let initializer = try Self.initializer(bytes, range) { initializers[initializer.name] = initializer }
                    } else if graphField == 11 {
                        let (name, shape) = try Self.valueInfo(bytes, range)
                        inputs[name] = shape
                    }
                }
            }
        }
        self.initializers = initializers
        self.nodes = nodes
        self.inputs = inputs
        var externalFiles: [String: Data] = [:]
        for location in Set(initializers.values.compactMap { $0.external?.location }) {
            externalFiles[location] = try Data(contentsOf: folder.appendingPathComponent(location), options: .alwaysMapped)
        }
        self.externalFiles = externalFiles
    }

    /// The node named `name`.
    public func node(_ name: String) throws -> Node {
        guard let node = nodes.first(where: { $0.name == name }) else { throw Failure.missing("node \(name)") }
        return node
    }

    /// An initializer's raw little-endian bytes, handed to `body`.
    public func withBytes<T>(_ name: String, _ body: (UnsafeRawBufferPointer, Initializer) throws -> T) throws -> T {
        guard let initializer = initializers[name] else { throw Failure.missing("initializer \(name)") }
        let expected = initializer.count * initializer.type.size
        if let range = initializer.inFile {
            guard range.count == expected else { throw Failure.malformed("\(name) holds \(range.count) bytes, not \(expected)") }
            return try model.withUnsafeBytes { try body(UnsafeRawBufferPointer(rebasing: $0[range]), initializer) }
        }
        guard let external = initializer.external, let data = externalFiles[external.location] else {
            throw Failure.malformed("\(name) has no data")
        }
        guard external.length == expected, external.offset + external.length <= data.count else {
            throw Failure.malformed("\(name)'s external data (\(external.length) bytes at \(external.offset)) does not fit")
        }
        return try data.withUnsafeBytes { try body(UnsafeRawBufferPointer(rebasing: $0[external.offset..<(external.offset + external.length)]), initializer) }
    }

    /// A float initializer's values (float32, or float16 widened).
    public func floats(_ name: String) throws -> [Float] {
        try withBytes(name) { raw, initializer in
            switch initializer.type {
            case .float:
                return (0..<initializer.count).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
            case .float16:
                return (0..<initializer.count).map { Half.float(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self))) }
            default:
                throw Failure.malformed("\(name) is \(initializer.type), not floats")
            }
        }
    }

    /// An initializer's bytes as they are.
    public func bytes(_ name: String) throws -> [UInt8] {
        try withBytes(name) { raw, _ in Array(raw) }
    }

    public func shape(_ name: String) throws -> [Int] {
        guard let initializer = initializers[name] else { throw Failure.missing("initializer \(name)") }
        return initializer.shape
    }

    // MARK: Protocol buffers

    enum Value {
        case integer(UInt64)
        case bytes(Range<Int>)
        case fixed32(UInt32)
        case fixed64(UInt64)
    }

    struct Reader {
        let bytes: UnsafeBufferPointer<UInt8>
        var position: Int
        let end: Int

        init(bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) {
            self.bytes = bytes
            position = range.lowerBound
            end = range.upperBound
        }

        mutating func varint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard position < end, shift < 64 else { throw Failure.malformed("a number runs past its field") }
                let byte = bytes[position]
                position += 1
                result |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return result }
                shift += 7
            }
        }

        mutating func next() throws -> (Int, Value)? {
            guard position < end else { return nil }
            let key = try varint()
            let field = Int(key >> 3)
            switch key & 7 {
            case 0: return (field, .integer(try varint()))
            case 1:
                guard position + 8 <= end else { throw Failure.malformed("a field runs past its message") }
                var value: UInt64 = 0
                for index in 0..<8 { value |= UInt64(bytes[position + index]) << (8 * UInt64(index)) }
                position += 8
                return (field, .fixed64(value))
            case 2:
                let length = Int(try varint())
                guard length >= 0, position + length <= end else { throw Failure.malformed("a field runs past its message") }
                defer { position += length }
                return (field, .bytes(position..<(position + length)))
            case 5:
                guard position + 4 <= end else { throw Failure.malformed("a field runs past its message") }
                var value: UInt32 = 0
                for index in 0..<4 { value |= UInt32(bytes[position + index]) << (8 * UInt32(index)) }
                position += 4
                return (field, .fixed32(value))
            default:
                throw Failure.malformed("wire type \(key & 7)")
            }
        }
    }

    private static func string(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> String {
        String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)
    }

    /// Integers given one by one or packed.
    private static func integers(_ bytes: UnsafeBufferPointer<UInt8>, _ value: Value) throws -> [Int64] {
        switch value {
        case .integer(let number): return [Int64(bitPattern: number)]
        case .bytes(let range):
            var reader = Reader(bytes: bytes, range: range)
            var values: [Int64] = []
            while reader.position < reader.end { values.append(Int64(bitPattern: try reader.varint())) }
            return values
        default: throw Failure.malformed("an integer list")
        }
    }

    private static func node(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) throws -> Node {
        var reader = Reader(bytes: bytes, range: range)
        var name = ""
        var op = ""
        var inputs: [String] = []
        var outputs: [String] = []
        var integers: [String: Int] = [:]
        while let (field, value) = try reader.next() {
            guard case .bytes(let range) = value else { continue }
            switch field {
            case 1: inputs.append(string(bytes, range))
            case 2: outputs.append(string(bytes, range))
            case 3: name = string(bytes, range)
            case 4: op = string(bytes, range)
            case 5:
                // An attribute: only integer ones (name 1, i 3) are kept.
                var attribute = Reader(bytes: bytes, range: range)
                var attributeName: String?
                var integer: Int?
                while let (attributeField, attributeValue) = try attribute.next() {
                    if attributeField == 1, case .bytes(let nameRange) = attributeValue { attributeName = string(bytes, nameRange) }
                    if attributeField == 3, case .integer(let number) = attributeValue { integer = Int(Int64(bitPattern: number)) }
                }
                if let attributeName, let integer { integers[attributeName] = integer }
            default: break
            }
        }
        return Node(name: name, op: op, inputs: inputs, outputs: outputs, integers: integers)
    }

    /// A ValueInfoProto: its name and its tensor's shape.
    private static func valueInfo(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) throws -> (String, [Int]) {
        func message(_ range: Range<Int>, _ field: Int) throws -> [Range<Int>] {
            var reader = Reader(bytes: bytes, range: range)
            var found: [Range<Int>] = []
            while let (number, value) = try reader.next() {
                if number == field, case .bytes(let inner) = value { found.append(inner) }
            }
            return found
        }
        var reader = Reader(bytes: bytes, range: range)
        var name = ""
        var shape: [Int] = []
        while let (field, value) = try reader.next() {
            guard case .bytes(let inner) = value else { continue }
            if field == 1 { name = string(bytes, inner) }
            if field == 2 {
                // TypeProto.tensor_type (1) → shape (2) → dim (1) → dim_value (1).
                for tensor in try message(inner, 1) {
                    for dims in try message(tensor, 2) {
                        for dim in try message(dims, 1) {
                            var dimension = Reader(bytes: bytes, range: dim)
                            var size = -1
                            while let (dimField, dimValue) = try dimension.next() {
                                if dimField == 1, case .integer(let number) = dimValue { size = Int(Int64(bitPattern: number)) }
                            }
                            shape.append(size)
                        }
                    }
                }
            }
        }
        return (name, shape)
    }

    private static func initializer(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) throws -> Initializer? {
        var reader = Reader(bytes: bytes, range: range)
        var name = ""
        var shape: [Int] = []
        var type = 0
        var raw: Range<Int>?
        var floatData: Range<Int>?
        var external: [String: String] = [:]
        while let (field, value) = try reader.next() {
            switch (field, value) {
            case (1, _): shape += try integers(bytes, value).map { Int($0) }
            case (2, .integer(let number)): type = Int(number)
            case (4, .bytes(let range)): floatData = range
            case (8, .bytes(let range)): name = string(bytes, range)
            case (9, .bytes(let range)): raw = range
            case (13, .bytes(let range)):
                var entry = Reader(bytes: bytes, range: range)
                var key = ""
                var text = ""
                while let (entryField, entryValue) = try entry.next() {
                    guard case .bytes(let part) = entryValue else { continue }
                    if entryField == 1 { key = string(bytes, part) } else if entryField == 2 { text = string(bytes, part) }
                }
                external[key] = text
            default: break
            }
        }
        guard let elementType = ElementType(rawValue: type) else { return nil }
        if let location = external["location"] {
            let offset = Int(external["offset"] ?? "0") ?? 0
            guard let length = Int(external["length"] ?? "") else { throw Failure.malformed("\(name) has no external length") }
            return Initializer(name: name, shape: shape, type: elementType, inFile: nil, external: (location, offset, length))
        }
        // Packed float_data is the same little-endian bytes as raw_data.
        return Initializer(name: name, shape: shape, type: elementType, inFile: raw ?? floatData ?? (range.lowerBound..<range.lowerBound), external: nil)
    }
}

/// IEEE half floats, read without the platform's Float16.
enum Half {
    static func float(_ bits: UInt16) -> Float {
        let sign = UInt32(bits >> 15) << 31
        let exponent = Int((bits >> 10) & 0x1f)
        let fraction = UInt32(bits & 0x3ff)
        if exponent == 0 {
            if fraction == 0 { return Float(bitPattern: sign) }
            let value = Float(fraction) / 1024 / 16384
            return sign == 0 ? value : -value
        }
        if exponent == 31 { return Float(bitPattern: sign | 0x7f80_0000 | (fraction << 13)) }
        return Float(bitPattern: sign | UInt32(exponent - 15 + 127) << 23 | fraction << 13)
    }
}

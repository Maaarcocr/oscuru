import Foundation

/// SAM 3.1's image pass weights as OscuruNeural's kernels take them, read from `image.onnx` and its
/// data file (the very bytes ONNX Runtime reads):
///
/// - each layer's six matrices stay in ONNX Runtime's 4-bit blocks (MatMulNBits, blocks of 128, a
///   scale and a zero point each), the query, key and value matrices one after the other so one
///   matmul makes all three;
/// - the necks' convolutions as float rows, with steps that are linear one after the other folded
///   into one (worked out in doubles): each transposed convolution with the 1 × 1 projection after
///   it, and in the tracker's neck the 3 × 3 convolution with the 1 × 1 one after it (conv_s0,
///   conv_s1). The maths is the same; only rounding differs, at float precision.
struct SAM3Weights {
    /// A 4-bit matrix's place in a layer's buffers.
    struct Matrix {
        let rows: Int // N
        let depth: Int // K
        let blocks: Int
        let words: Int // where it starts in the layer's `quantised`
        let scales: Int // and in its `scales` (two floats a block)
        let bias: Int // and its bias in `small`
    }

    struct Layer {
        var quantised: [UInt8] = []
        var scales: [Float] = []
        /// Biases, then the two layer norms (scales then offsets).
        var small: [Float] = []
        var qkv, output, up, down: Matrix
        var norm1 = 0, norm2 = 0
    }

    /// A convolution as rows of K floats, and its bias.
    struct Dense {
        let rows: Int
        let depth: Int
        let weights: [Float]
        let bias: [Float]
    }

    struct Neck {
        /// Level 0: the first transposed convolution (GELU after it), then the second with
        /// proj1 folded in, then the 3 × 3 convolution. Level 1: the transposed convolution with
        /// proj1, then the 3 × 3. Level 2: proj1, then the 3 × 3.
        let up0, up0b, conv0, up1, conv1, project2, conv2: Dense
    }

    let side: Int
    let grid: Int
    let layers: [Layer]
    let global: Set<Int>
    let window: Int
    /// The patch embedding (1024 rows of 3 · 14 · 14) and the pretraining grid's position
    /// embeddings (24 × 24 positions of 1024).
    let patch: [Float]
    let positions: [Float]
    let positionGrid: Int
    let firstNorm: [Float]
    let detector, tracker: Neck

    static let width = 1024
    static let heads = 16
    static let headSize = 64

    init(model url: URL) throws {
        let file = try ONNXFile(url)
        let patchShape = try file.shape("backbone.embeddings.patch_embeddings.projection.weight")
        guard patchShape == [1024, 3, 14, 14] else { throw ONNXFile.Failure.malformed("patch embedding \(patchShape)") }
        // The side the export reads pictures at (pixels [1, 3, S, S]), S / 14 patches a side, in
        // windows of 24 patches (SAM 3's) for all but its global layers.
        guard let input = file.inputs["pixels"], input.count == 4, input[2] > 0, input[2] == input[3], input[2] % (14 * 24) == 0 else {
            throw ONNXFile.Failure.malformed("pixels \(file.inputs["pixels"] ?? [])")
        }
        side = input[2]
        grid = side / 14
        window = 24
        patch = try file.floats("backbone.embeddings.patch_embeddings.projection.weight")
        // [1, 1024, 24, 24] channels first: made positions × channels.
        let embedding = try file.floats("12070")
        positionGrid = 24
        var positions = [Float](repeating: 0, count: 576 * 1024)
        for channel in 0..<1024 {
            for position in 0..<576 { positions[position * 1024 + channel] = embedding[channel * 576 + position] }
        }
        self.positions = positions
        firstNorm = try file.floats("backbone.layer_norm.weight") + file.floats("backbone.layer_norm.bias")

        var layers: [Layer] = []
        var global: Set<Int> = []
        let windowed = Set(file.nodes.filter { $0.op == "Pad" && $0.name.hasPrefix("/backbone/layers.") }.compactMap { node in
            Int(node.name.split(separator: "/")[1].split(separator: ".")[1])
        })
        for index in 0..<32 {
            if !windowed.contains(index) { global.insert(index) }
            let prefix = "backbone.layers.\(index)."
            func matmul(_ path: String) throws -> ONNXFile.Node { try file.node("/backbone/layers.\(index)/\(path)/MatMul_Q4") }
            var quantised: [UInt8] = []
            var scales: [Float] = []
            var small: [Float] = []
            /// Appends matrices one after the other as one, with their biases.
            func append(_ nodes: [ONNXFile.Node], biases: [String]) throws -> Matrix {
                let words = quantised.count / 4
                let scaleStart = scales.count
                let biasStart = small.count
                var rows = 0
                var depth = 0
                var blocks = 0
                for node in nodes {
                    guard node.op == "MatMulNBits", node.integers["bits"] == 4, node.integers["block_size"] == 128,
                        let k = node.integers["K"], let n = node.integers["N"]
                    else { throw ONNXFile.Failure.malformed("\(node.name) is not a 4-bit matmul in blocks of 128") }
                    let count = (k + 127) / 128
                    guard depth == 0 || depth == k else { throw ONNXFile.Failure.malformed("\(node.name): depths differ") }
                    depth = k
                    blocks = count
                    rows += n
                    let data = try file.bytes(node.inputs[1])
                    guard data.count == n * count * 64 else { throw ONNXFile.Failure.malformed("\(node.name)'s blocks") }
                    quantised += data
                    let scale = try file.floats(node.inputs[2])
                    let zeros = try file.bytes(node.inputs[3])
                    let zeroRow = (count + 1) / 2
                    guard scale.count == n * count, zeros.count == n * zeroRow else { throw ONNXFile.Failure.malformed("\(node.name)'s scales") }
                    for row in 0..<n {
                        for block in 0..<count {
                            let byte = zeros[row * zeroRow + block / 2]
                            scales.append(scale[row * count + block])
                            scales.append(Float(block % 2 == 0 ? byte & 15 : byte >> 4))
                        }
                    }
                }
                for bias in biases { small += try file.floats(prefix + bias) }
                guard small.count - biasStart == rows else { throw ONNXFile.Failure.malformed("layer \(index)'s biases") }
                return Matrix(rows: rows, depth: depth, blocks: blocks, words: words, scales: scaleStart, bias: biasStart)
            }
            let qkv = try append(
                [matmul("attention/q_proj"), matmul("attention/k_proj"), matmul("attention/v_proj")],
                biases: ["attention.q_proj.bias", "attention.k_proj.bias", "attention.v_proj.bias"])
            let output = try append([matmul("attention/o_proj")], biases: ["attention.o_proj.bias"])
            let up = try append([matmul("mlp/fc1")], biases: ["mlp.fc1.bias"])
            let down = try append([matmul("mlp/fc2")], biases: ["mlp.fc2.bias"])
            var layer = Layer(quantised: quantised, scales: scales, small: small, qkv: qkv, output: output, up: up, down: down)
            layer.norm1 = layer.small.count
            layer.small += try file.floats(prefix + "layer_norm1.weight") + file.floats(prefix + "layer_norm1.bias")
            layer.norm2 = layer.small.count
            layer.small += try file.floats(prefix + "layer_norm2.weight") + file.floats(prefix + "layer_norm2.bias")
            layers.append(layer)
        }
        self.layers = layers
        self.global = global
        detector = try Self.neck(file, "dneck", tracker: false)
        tracker = try Self.neck(file, "tneck", tracker: true)
    }

    // MARK: The necks

    private static func doubles(_ file: ONNXFile, _ name: String) throws -> [Double] { try file.floats(name).map(Double.init) }

    /// A [Ci, Co, 2, 2] transposed convolution as rows n = (dy · 2 + dx) · Co + c of Ci, after
    /// which `project` ([Cp, Co], with its bias) is applied when given.
    private static func transposed(_ weights: [Double], _ bias: [Double], inputs: Int, outputs: Int, project: ([Double], [Double])? = nil) -> Dense {
        let final = project.map { $0.1.count } ?? outputs
        var rows = [Float](repeating: 0, count: 4 * final * inputs)
        var column = [Double](repeating: 0, count: outputs)
        for sub in 0..<4 {
            for input in 0..<inputs {
                for c in 0..<outputs { column[c] = weights[(input * outputs + c) * 4 + sub] }
                if let (matrix, _) = project {
                    for p in 0..<final {
                        var sum = 0.0
                        for c in 0..<outputs { sum += matrix[p * outputs + c] * column[c] }
                        rows[(sub * final + p) * inputs + input] = Float(sum)
                    }
                } else {
                    for c in 0..<outputs { rows[(sub * final + c) * inputs + input] = Float(column[c]) }
                }
            }
        }
        var folded = bias
        if let (matrix, projectBias) = project {
            folded = (0..<final).map { p in (0..<outputs).reduce(projectBias[p]) { $0 + matrix[p * outputs + $1] * bias[$1] } }
        }
        let biases = (0..<4).flatMap { _ in folded.map(Float.init) }
        return Dense(rows: 4 * final, depth: inputs, weights: rows, bias: biases)
    }

    /// A [Co, Ci, 3, 3] convolution as rows of (ky, kx, ci), with `after` ([Ca, Co], bias) folded
    /// in when given, and `extra` added to its bias.
    private static func threeByThree(_ weights: [Double], _ bias: [Double], outputs: Int, inputs: Int, after: ([Double], [Double])? = nil, extra: [Double]? = nil) -> Dense {
        let final = after.map { $0.1.count } ?? outputs
        var rows = [Float](repeating: 0, count: final * 9 * inputs)
        for o in 0..<final {
            for tap in 0..<9 {
                for i in 0..<inputs {
                    var value = 0.0
                    if let (matrix, _) = after {
                        for c in 0..<outputs { value += matrix[o * outputs + c] * weights[(c * inputs + i) * 9 + tap] }
                    } else {
                        value = weights[(o * inputs + i) * 9 + tap]
                    }
                    rows[(o * 9 + tap) * inputs + i] = Float(value)
                }
            }
        }
        var folded = bias
        if let (matrix, afterBias) = after {
            folded = (0..<final).map { o in (0..<outputs).reduce(afterBias[o]) { $0 + matrix[o * outputs + $1] * bias[$1] } }
        }
        if let extra { folded = zip(folded, extra).map { $0 + $1 } }
        return Dense(rows: final, depth: 9 * inputs, weights: rows, bias: folded.map(Float.init))
    }

    private static func neck(_ file: ONNXFile, _ name: String, tracker: Bool) throws -> Neck {
        func level(_ index: Int, _ part: String) throws -> [Double] { try doubles(file, "\(name).fpn_layers.\(index).\(part)") }
        let up0 = transposed(try level(0, "scale_layers.0.weight"), try level(0, "scale_layers.0.bias"), inputs: 1024, outputs: 512)
        let up0b = transposed(
            try level(0, "scale_layers.2.weight"), try level(0, "scale_layers.2.bias"), inputs: 512, outputs: 256,
            project: (try level(0, "proj1.weight"), try level(0, "proj1.bias")))
        let up1 = transposed(
            try level(1, "scale_layers.0.weight"), try level(1, "scale_layers.0.bias"), inputs: 1024, outputs: 512,
            project: (try level(1, "proj1.weight"), try level(1, "proj1.bias")))
        let project2 = Dense(rows: 256, depth: 1024, weights: try file.floats("\(name).fpn_layers.2.proj1.weight"), bias: try file.floats("\(name).fpn_layers.2.proj1.bias"))
        let conv0 = threeByThree(
            try level(0, "proj2.weight"), try level(0, "proj2.bias"), outputs: 256, inputs: 256,
            after: tracker ? (try doubles(file, "s0.weight"), try doubles(file, "s0.bias")) : nil)
        let conv1 = threeByThree(
            try level(1, "proj2.weight"), try level(1, "proj2.bias"), outputs: 256, inputs: 256,
            after: tracker ? (try doubles(file, "s1.weight"), try doubles(file, "s1.bias")) : nil)
        // The tracker's last level has no_memory_embedding added (the export's one Add initializer).
        let noMemory = tracker ? try file.initializers.values.first { $0.shape == [1, 256, 1, 1] }.map { try doubles(file, $0.name) } : nil
        if tracker && noMemory == nil { throw ONNXFile.Failure.missing("no_memory_embedding") }
        let conv2 = threeByThree(try level(2, "proj2.weight"), try level(2, "proj2.bias"), outputs: 256, inputs: 256, extra: noMemory)
        return Neck(up0: up0, up0b: up0b, conv0: conv0, up1: up1, conv1: conv1, project2: project2, conv2: conv2)
    }
}

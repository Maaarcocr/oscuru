import Dispatch
import Foundation
import OscuruGPU
import OscuruONNX

/// SAM 3.1's image pass on the graphics processor, through OscuruNeural's own kernels (WGSL, run by
/// WebGPU: Metal on Apple's devices, Vulkan elsewhere): the same pixels in and the same six feature
/// levels out as `image.onnx`, from that file's own weights.
///
/// Everything is worked out in 32-bit floats from the 4-bit weights as ONNX Runtime stores them, so
/// the features follow the model's exact maths (ONNX Runtime on the processor rounds activations to
/// 8 bits inside each 4-bit matmul, and lands a few percent from it).
public final class SAM3GPUImagePass: SAM3ImagePass, @unchecked Sendable {
    /// How its matmuls may be worked out.
    public enum Matmuls: Sendable {
        /// With cooperative matrices where the device has them and they agree with plain
        /// arithmetic on a small check run once; plainly elsewhere.
        case best
        /// Plain arithmetic only.
        case plain
    }

    private let model: URL
    private let matmuls: Matmuls
    private let lock = NSLock()
    private var prepared: Prepared?
    private var chosen: (Prepared.Matmuls, String)?

    /// `image.onnx` at `model`, its data file beside it.
    public init(model: URL, matmuls: Matmuls = .best) {
        self.model = model
        self.matmuls = matmuls
    }

    public func run(pixels: [Float], side: Int) throws -> [ONNXModel.Output] {
        try lock.withLock {
            let prepared = try prepare()
            guard side == prepared.weights.side, pixels.count == 3 * side * side else {
                throw ONNXModel.Failure(description: "the GPU image pass reads \(prepared.weights.side) × \(prepared.weights.side) pixels, not \(side)")
            }
            return try prepared.run(pixels: pixels)
        }
    }

    public func letGo() {
        lock.withLock { prepared = nil }
    }

    /// The graphics processor it runs on and how its matmuls are worked out, such as "Apple A20
    /// Pro GPU (Metal), cooperative matrices"; opens it.
    public func device() throws -> String {
        try lock.withLock {
            let gpu = try GPU.shared()
            return "\(gpu.name) (\(gpu.backend)), \(try choose(gpu).1)"
        }
    }

    private func choose(_ gpu: GPU) throws -> (Prepared.Matmuls, String) {
        if let chosen { return chosen }
        let made = matmuls == .plain ? (Prepared.Matmuls.plain, "plain arithmetic (asked for)") : try Prepared.chooseMatmuls(gpu)
        chosen = made
        return made
    }

    /// How long each kind of step takes on this device: each timed on its own, `rounds` times, the
    /// median kept.
    public func profile(rounds: Int = 5) throws -> String {
        try lock.withLock { try prepare().profile(rounds: rounds) }
    }

    private func prepare() throws -> Prepared {
        if let prepared { return prepared }
        let gpu = try GPU.shared()
        let made = try Prepared(gpu: gpu, weights: SAM3Weights(model: model), matmuls: try choose(gpu).0)
        prepared = made
        return made
    }
}

/// Weights on the graphics processor, its kernels and the buffers a run works in.
final class Prepared {
    let gpu: GPU
    let weights: SAM3Weights
    let kernels: Kernels
    let layers: [(quantised: Buffer, scales: Buffer, small: Buffer)]
    let patch: Buffer
    let positions: Buffer
    let firstNorm: Buffer
    let rope: [Int: Buffer]
    let zero: Buffer
    let necks: [NeckBuffers]
    // Work: the residual stream, normalised rows, queries/keys/values, attention, the MLP's middle.
    let x, h, qkv, attention, middle: Buffer
    let pixels: Buffer
    /// The six outputs, d0–d2 then t0–t2, channels first.
    let outputs: [(buffer: Buffer, shape: [Int])]

    struct NeckBuffers {
        let up0, up0b, conv0, up1, conv1, project2, conv2: (weights: Buffer, bias: Buffer, rows: Int, depth: Int)
    }

    /// How matmuls are worked out: in plain arithmetic, or with cooperative matrices (each
    /// operand order, see gemm_coop.wgsl), attention's too or only the linear layers'.
    enum Matmuls: Equatable, Sendable {
        case plain
        case cooperative(order: Int, attention: Bool)
    }

    struct Kernels {
        let layerNorm: Kernel
        let attention: Kernel
        let matmuls: Matmuls
        private let gpu: GPU

        init(gpu: GPU, matmuls: Matmuls = .plain) throws {
            self.gpu = gpu
            self.matmuls = matmuls
            layerNorm = try gpu.kernel(try Kernels.source("layernorm"), label: "layernorm")
            if case .cooperative(let order, true) = matmuls {
                let constants =
                    order == 0
                    ? ["ROWS_ROLE": "A", "COLUMNS_ROLE": "B", "QK": "q[d], k", "PV": "probabilities, v"]
                    : ["ROWS_ROLE": "B", "COLUMNS_ROLE": "A", "QK": "k, q[d]", "PV": "v, probabilities"]
                attention = try gpu.kernel(try Kernels.source("attention_coop", constants), label: "attention_coop[\(order)]")
            } else {
                attention = try gpu.kernel(try Kernels.source("attention"), label: "attention")
            }
        }

        /// Whether attention runs with cooperative matrices (attention_coop.wgsl).
        var cooperativeAttention: Bool {
            if case .cooperative(_, true) = matmuls { return true }
            return false
        }

        /// Attention over `qkv` (tokens × 3072) into `out` (tokens × 1024), in windows of `window`
        /// on a `grid` × `grid` patch grid, with that window's rotary table.
        func attend(_ commands: inout Commands, grid: Int, window: Int, qkv: Buffer, rope: Buffer, out: Buffer) {
            var params = Params()
            params.uint(grid)
            params.uint(window)
            params.float(Float(0.125))
            params.uint(0)
            let across = grid / window
            let bindings: [Binding] = [.params(params), .buffer(qkv), .buffer(rope), .buffer(out)]
            if cooperativeAttention {
                let items = window * window / 32 * SAM3Weights.heads * across * across
                commands.dispatch(attention, width: min(items, 192) * attention.workgroupSize.x, bindings)
            } else {
                commands.dispatch(
                    attention, width: (window * window + 63) / 64 * attention.workgroupSize.x, height: SAM3Weights.heads, depth: across * across, bindings)
            }
        }

        /// `Kernels/<name>.wgsl` with its `//! include "other"` lines replaced by those files and
        /// each `{{KEY}}` by its constant.
        static func source(_ name: String, _ constants: [String: String] = [:]) throws -> String {
            func file(_ name: String) throws -> String {
                guard let url = Bundle.module.url(forResource: name, withExtension: "wgsl", subdirectory: "Kernels"),
                    let text = try? String(contentsOf: url, encoding: .utf8)
                else { throw GPUError.invalid("there is no kernel file \(name).wgsl") }
                return text
            }
            var text = try file(name)
            while let line = text.range(of: #"//! include "[^"]+""#, options: .regularExpression) {
                let included = text[line].split(separator: "\"")[1]
                text.replaceSubrange(line, with: try file(String(included)))
            }
            for (key, value) in constants { text = text.replacingOccurrences(of: "{{\(key)}}", with: value) }
            return text
        }

        func gemm(a: Int, b: Int, act: Int, out: Int) throws -> Kernel {
            var constants = ["A_MODE": "\(a)", "B_MODE": "\(b)", "ACT": "\(act)", "OUT": "\(out)"]
            switch matmuls {
            case .plain:
                return try gpu.kernel(try Kernels.source("gemm", constants), label: "gemm[\(a)\(b)\(act)\(out)]")
            case .cooperative(let order, _):
                constants["ORDER"] = "\(order)"
                return try gpu.kernel(try Kernels.source("gemm_coop", constants), label: "gemm_coop[\(a)\(b)\(act)\(out)\(order)]")
            }
        }

        /// Workgroups for an M × N matmul: one a tile, up to `most`, each then taking tiles in turn.
        static func groups(m: Int, n: Int, most: Int = 192) -> Int {
            min(most, ((m + 63) / 64) * ((n + 63) / 64))
        }
    }

    init(gpu: GPU, weights: SAM3Weights, matmuls: Matmuls) throws {
        self.gpu = gpu
        self.weights = weights
        kernels = try Kernels(gpu: gpu, matmuls: matmuls)
        func upload<T>(_ values: [T], _ label: String) throws -> Buffer {
            try values.withUnsafeBytes { bytes in
                let buffer = try gpu.buffer(bytes: max(16, bytes.count), label: label)
                try gpu.write(bytes, to: buffer)
                return buffer
            }
        }
        layers = try weights.layers.enumerated().map { index, layer in
            (try upload(layer.quantised, "layer \(index) weights"), try upload(layer.scales, "layer \(index) scales"), try upload(layer.small, "layer \(index) biases"))
        }
        patch = try upload(weights.patch, "patch embedding")
        positions = try upload(weights.positions, "position embeddings")
        firstNorm = try upload(weights.firstNorm, "first layer norm")
        var rope: [Int: Buffer] = [:]
        for window in Set([weights.window, weights.grid]) {
            rope[window] = try upload(Prepared.rope(side: window, window: weights.window), "rope \(window)")
        }
        self.rope = rope
        zero = try upload([Float](repeating: 0, count: 16), "zero")
        necks = try [weights.detector, weights.tracker].map { neck in
            func dense(_ d: SAM3Weights.Dense, _ label: String) throws -> (Buffer, Buffer, Int, Int) {
                (try upload(d.weights, label), try upload(d.bias, label + " bias"), d.rows, d.depth)
            }
            return NeckBuffers(
                up0: try dense(neck.up0, "up0"), up0b: try dense(neck.up0b, "up0b"), conv0: try dense(neck.conv0, "conv0"),
                up1: try dense(neck.up1, "up1"), conv1: try dense(neck.conv1, "conv1"), project2: try dense(neck.project2, "project2"),
                conv2: try dense(neck.conv2, "conv2"))
        }
        let tokens = weights.grid * weights.grid
        let width = SAM3Weights.width
        x = try gpu.buffer(bytes: tokens * width * 4, label: "residual")
        h = try gpu.buffer(bytes: tokens * width * 4, label: "normalised")
        qkv = try gpu.buffer(bytes: tokens * 3 * width * 4, label: "queries, keys, values")
        attention = try gpu.buffer(bytes: tokens * width * 4, label: "attention")
        let middleRows = weights.layers[0].up.rows
        // The MLP's middle also holds the necks' largest step (4 g × 4 g × 256).
        middle = try gpu.buffer(bytes: max(tokens * middleRows, 16 * tokens * 256) * 4, label: "middle")
        pixels = try gpu.buffer(bytes: 3 * weights.side * weights.side * 4, label: "pixels")
        let g = weights.grid
        outputs = try [
            ([1, 256, 4 * g, 4 * g], "d0"), ([1, 256, 2 * g, 2 * g], "d1"), ([1, 256, g, g], "d2"),
            ([1, necks[1].conv0.rows, 4 * g, 4 * g], "t0"), ([1, necks[1].conv1.rows, 2 * g, 2 * g], "t1"), ([1, 256, g, g], "t2"),
        ].map { shape, label in (try gpu.buffer(bytes: shape.reduce(1, *) * 4, label: label), shape) }
    }

    /// Cooperative matrices if this device has them (on Metal, whose subgroups are 32 wide) and
    /// they agree with plain arithmetic on a small 4-bit matmul, in the operand order that does;
    /// plain arithmetic otherwise. With why.
    static func chooseMatmuls(_ gpu: GPU) throws -> (Matmuls, String) {
        guard gpu.hasCooperativeMatrix else { return (.plain, "plain arithmetic (no cooperative matrices)") }
        guard gpu.backend == "Metal" else { return (.plain, "plain arithmetic (cooperative matrices only on Metal)") }
        let (m, n, k) = (100, 72, 256)
        var state: UInt64 = 1
        func random() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit: Double = Double(state >> 11) / 9_007_199_254_740_992
            return Float(unit * 2 - 1)
        }
        let x = (0..<(m * k)).map { _ in random() }
        let quantised = (0..<(n * k / 2)).map { _ in UInt8(truncatingIfNeeded: Int((random() + 1) * 128)) }
        var scales: [Float] = []
        for _ in 0..<(n * k / 128) {
            scales.append(abs(random()) * 0.1)
            scales.append(Float(Int((random() + 1) * 7.5)))
        }
        let bias = (0..<n).map { _ in random() }
        func upload<T>(_ values: [T]) throws -> Buffer {
            try values.withUnsafeBytes { bytes in
                let buffer = try gpu.buffer(bytes: max(16, bytes.count), label: "matmul check")
                try gpu.write(bytes, to: buffer)
                return buffer
            }
        }
        let inputs = try [upload(x), upload(quantised), upload(scales), upload(bias)]
        let empty = try upload([Float](repeating: 0, count: 4))
        func run(_ matmuls: Matmuls) throws -> [Float] {
            let kernel = try Kernels(gpu: gpu, matmuls: matmuls).gemm(a: 0, b: 0, act: 0, out: 0)
            let out = try upload([Float](repeating: 0, count: m * n))
            var params = Params()
            for value in [m, n, k, 0, 0, 0, k / 128, 0, 0, 0, 0, 0] { params.uint(value) }
            var commands = Commands()
            commands.dispatch(kernel, width: Kernels.groups(m: m, n: n) * kernel.workgroupSize.x, [.params(params)] + (inputs + [out, empty]).map { .buffer($0) })
            let readback = commands.read(out)
            try gpu.run(commands, label: "matmul check")
            return readback.floats
        }
        let plain = try run(.plain)
        let size = plain.map(abs).max() ?? 1
        var notes: [String] = []
        for order in [0, 1] {
            do {
                let cooperative = try run(.cooperative(order: order, attention: false))
                let worst = zip(plain, cooperative).map { abs($0 - $1) }.max() ?? .infinity
                if worst > 1e-4 * size {
                    notes.append("order \(order) off by \(worst / size)")
                    continue
                }
            } catch {
                notes.append("order \(order): \(error)")
                continue
            }
            // Attention in the same order, against plain attention on random queries, keys and
            // values: windowed and global on a 16 × 16 grid.
            do {
                let grid = 16
                let qkv = try upload((0..<(grid * grid * 3072)).map { _ in random() })
                let out = try gpu.buffer(bytes: grid * grid * 1024 * 4, label: "attention check")
                func attend(_ matmuls: Matmuls) throws -> [Float] {
                    let kernels = try Kernels(gpu: gpu, matmuls: matmuls)
                    var all: [Float] = []
                    for window in [8, 16] {
                        let rope = try upload(Prepared.rope(side: window, window: 8))
                        var commands = Commands()
                        kernels.attend(&commands, grid: grid, window: window, qkv: qkv, rope: rope, out: out)
                        let readback = commands.read(out)
                        try gpu.run(commands, label: "attention check")
                        all += readback.floats
                    }
                    return all
                }
                let want = try attend(.plain)
                let got = try attend(.cooperative(order: order, attention: true))
                let size = want.map(abs).max() ?? 1
                let worst = zip(want, got).map { abs($0 - $1) }.max() ?? .infinity
                if worst <= 1e-4 * size {
                    return (.cooperative(order: order, attention: true), "cooperative matrices (order \(order)), attention too")
                }
                notes.append("attention off by \(worst / size)")
            } catch {
                notes.append("attention: \(error)")
            }
            return (.cooperative(order: order, attention: false), "cooperative matrices (order \(order)), attention in plain arithmetic (\(notes.joined(separator: "; ")))")
        }
        return (.plain, "plain arithmetic (cooperative matrices disagreed: \(notes.joined(separator: "; ")))")
    }

    /// How `matmuls` works, in words.
    static func describe(_ matmuls: Matmuls) -> String {
        switch matmuls {
        case .plain: "matmuls and attention in plain arithmetic"
        case .cooperative(_, true): "matmuls and attention with cooperative matrices"
        case .cooperative(_, false): "matmuls with cooperative matrices, attention in plain arithmetic"
        }
    }

    /// Each position's cosines then sines for the 32 pairs of a head's dimensions, as SAM 3's ViT
    /// works them out (float32 positions and frequencies): x for the first 16 pairs, y for the rest,
    /// positions scaled by window / side.
    static func rope(side: Int, window: Int) -> [Float] {
        let frequencies = (0..<16).map { Float(1.0 / pow(10000.0, Double(2 * $0) / 32)) }
        let scale = Float(Double(window) / Double(side))
        var table = [Float](repeating: 0, count: side * side * 64)
        for y in 0..<side {
            for x in 0..<side {
                let position = y * side + x
                for pair in 0..<32 {
                    let coordinate = Float(pair < 16 ? x : y) * scale
                    let angle = coordinate * frequencies[pair % 16]
                    table[position * 64 + pair] = Float(cos(Double(angle)))
                    table[position * 64 + 32 + pair] = Float(sin(Double(angle)))
                }
            }
        }
        return table
    }

    // MARK: Recording

    struct Gemm {
        var a = 0, b = 0, act = 0, out = 0
        var width = 0, height = 0, channels = 0
    }

    func gemm(
        _ commands: inout Commands, _ mode: Gemm, a: Buffer, weights: Buffer, scales: Buffer? = nil, bias: Buffer, out: Buffer,
        m: Int, n: Int, k: Int, blocks: Int = 0, bOffset: Int = 0, sOffset: Int = 0, biasOffset: Int = 0, extra: Buffer? = nil
    ) throws {
        let kernel = try kernels.gemm(a: mode.a, b: mode.b, act: mode.act, out: mode.out)
        var params = Params()
        for value in [m, n, k, mode.width, mode.height, mode.channels, blocks, bOffset, sOffset, biasOffset, 0, 0] { params.uint(value) }
        commands.dispatch(
            kernel, width: Kernels.groups(m: m, n: n) * kernel.workgroupSize.x,
            [.params(params), .buffer(a), .buffer(weights), .buffer(scales ?? zero), .buffer(bias), .buffer(out), .buffer(extra ?? zero)])
    }

    /// Layer norm of every token's row; its scales and offsets at `offset` in `weights`.
    func layerNorm(_ commands: inout Commands, _ source: Buffer, weights: Buffer, offset: Int, into out: Buffer) {
        var params = Params()
        params.uint(self.weights.grid * self.weights.grid)
        params.uint(SAM3Weights.width)
        params.float(Float(1e-6))
        params.uint(offset)
        commands.dispatch(kernels.layerNorm, width: self.weights.grid * self.weights.grid * kernels.layerNorm.workgroupSize.x, [.params(params), .buffer(source), .buffer(weights), .buffer(out)])
    }

    func recordEmbedding(_ commands: inout Commands) throws {
        let tokens = weights.grid * weights.grid
        try gemm(
            &commands, Gemm(a: 1, b: 1, act: 0, out: 4, width: weights.side, height: weights.side), a: pixels, weights: patch, bias: zero, out: x,
            m: tokens, n: SAM3Weights.width, k: 3 * 14 * 14, extra: positions)
        layerNorm(&commands, x, weights: firstNorm, offset: 0, into: x)
    }

    func recordLayer(_ commands: inout Commands, _ index: Int) throws {
        let layer = weights.layers[index]
        let buffers = layers[index]
        let tokens = weights.grid * weights.grid
        layerNorm(&commands, x, weights: buffers.small, offset: layer.norm1, into: h)
        func matmul(_ matrix: SAM3Weights.Matrix, _ mode: Gemm, from: Buffer, to: Buffer) throws {
            try gemm(
                &commands, mode, a: from, weights: buffers.quantised, scales: buffers.scales, bias: buffers.small, out: to, m: tokens, n: matrix.rows,
                k: matrix.depth, blocks: matrix.blocks, bOffset: matrix.words, sOffset: matrix.scales, biasOffset: matrix.bias)
        }
        try matmul(layer.qkv, Gemm(), from: h, to: qkv)
        let window = weights.global.contains(index) ? weights.grid : weights.window
        kernels.attend(&commands, grid: weights.grid, window: window, qkv: qkv, rope: rope[window]!, out: attention)
        try matmul(layer.output, Gemm(out: 1), from: attention, to: x)
        layerNorm(&commands, x, weights: buffers.small, offset: layer.norm2, into: h)
        try matmul(layer.up, Gemm(act: 1), from: h, to: middle)
        try matmul(layer.down, Gemm(out: 1), from: middle, to: x)
    }

    /// One neck (0 the detector's, 1 the tracker's) from the residual stream to its three outputs.
    func recordNeck(_ commands: inout Commands, _ index: Int) throws {
        let neck = necks[index]
        let g = weights.grid
        let tokens = g * g
        let outs = outputs[(3 * index)..<(3 * index + 3)].map(\.buffer)
        // Level 0: 2g × 2g × 512 (GELU) in `qkv` (3 g² × 1024 floats), then 4g × 4g × 256 in
        // `middle`, then the 3 × 3.
        try gemm(
            &commands, Gemm(b: 1, act: 1, out: 2, width: g, height: g, channels: 512), a: x, weights: neck.up0.weights, bias: neck.up0.bias,
            out: qkv, m: tokens, n: neck.up0.rows, k: neck.up0.depth)
        try gemm(
            &commands, Gemm(b: 1, out: 2, width: 2 * g, height: 2 * g, channels: 256), a: qkv, weights: neck.up0b.weights, bias: neck.up0b.bias,
            out: middle, m: 4 * tokens, n: neck.up0b.rows, k: neck.up0b.depth)
        try gemm(
            &commands, Gemm(a: 2, b: 1, out: 3, width: 4 * g, height: 4 * g, channels: 256), a: middle, weights: neck.conv0.weights,
            bias: neck.conv0.bias, out: outs[0], m: 16 * tokens, n: neck.conv0.rows, k: neck.conv0.depth)
        // Level 1: 2g × 2g × 256 in `attention` (g² × 1024, the same size), then the 3 × 3.
        try gemm(
            &commands, Gemm(b: 1, out: 2, width: g, height: g, channels: 256), a: x, weights: neck.up1.weights, bias: neck.up1.bias,
            out: attention, m: tokens, n: neck.up1.rows, k: neck.up1.depth)
        try gemm(
            &commands, Gemm(a: 2, b: 1, out: 3, width: 2 * g, height: 2 * g, channels: 256), a: attention, weights: neck.conv1.weights,
            bias: neck.conv1.bias, out: outs[1], m: 4 * tokens, n: neck.conv1.rows, k: neck.conv1.depth)
        // Level 2: g × g × 256 in `h`.
        try gemm(
            &commands, Gemm(b: 1), a: x, weights: neck.project2.weights, bias: neck.project2.bias, out: h, m: tokens, n: neck.project2.rows,
            k: neck.project2.depth)
        try gemm(
            &commands, Gemm(a: 2, b: 1, out: 3, width: g, height: g, channels: 256), a: h, weights: neck.conv2.weights, bias: neck.conv2.bias,
            out: outs[2], m: tokens, n: neck.conv2.rows, k: neck.conv2.depth)
    }

    func run(pixels input: [Float]) throws -> [ONNXModel.Output] {
        try input.withUnsafeBytes { try gpu.write($0, to: pixels) }
        var commands = Commands()
        try recordEmbedding(&commands)
        for index in weights.layers.indices { try recordLayer(&commands, index) }
        try recordNeck(&commands, 0)
        try recordNeck(&commands, 1)
        let readbacks = outputs.map { commands.read($0.buffer, bytes: $0.shape.reduce(1, *) * 4) }
        try gpu.run(commands, label: "SAM 3.1 image pass")
        return zip(readbacks, outputs).map { ONNXModel.Output(shape: $1.shape, values: $0.floats) }
    }

    // MARK: Timing

    func profile(rounds: Int) throws -> String {
        func time(_ record: (inout Commands) throws -> Void) throws -> Double {
            var samples: [Double] = []
            for _ in 0..<rounds {
                var commands = Commands()
                try record(&commands)
                let start = DispatchTime.now().uptimeNanoseconds
                try gpu.run(commands, label: "timing")
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            return samples.sorted()[samples.count / 2]
        }
        func ms(_ value: Double) -> String { String(format: "%.1f ms", value) }
        let tokens = weights.grid * weights.grid
        let windowed = (0..<weights.layers.count).first { !weights.global.contains($0) } ?? 0
        let global = weights.global.min() ?? 0
        var lines: [String] = ["\(gpu.name) (\(gpu.backend)), \(Prepared.describe(kernels.matmuls)), all in 32-bit floats"]
        let whole = try time { commands in
            try recordEmbedding(&commands)
            for index in weights.layers.indices { try recordLayer(&commands, index) }
            try recordNeck(&commands, 0)
            try recordNeck(&commands, 1)
        }
        lines.append("Image pass without reading back: \(ms(whole))")
        let readback = try time { commands in for output in outputs { _ = commands.read(output.buffer, bytes: output.shape.reduce(1, *) * 4) } }
        lines.append("Reading the features back: \(ms(readback))")
        lines.append("Patch embedding: \(ms(try time { try recordEmbedding(&$0) }))")
        let layer = weights.layers[windowed]
        let buffers = layers[windowed]
        func matmul(_ name: String, _ matrix: SAM3Weights.Matrix, _ mode: Gemm, from: Buffer, to: Buffer) throws {
            let duration = try time {
                try gemm(
                    &$0, mode, a: from, weights: buffers.quantised, scales: buffers.scales, bias: buffers.small, out: to, m: tokens, n: matrix.rows,
                    k: matrix.depth, blocks: matrix.blocks, bOffset: matrix.words, sOffset: matrix.scales, biasOffset: matrix.bias)
            }
            let flops = 2.0 * Double(tokens * matrix.rows * matrix.depth)
            lines.append("  \(name) (\(tokens) × \(matrix.depth) · \(matrix.depth) × \(matrix.rows)): \(ms(duration)), \(String(format: "%.0f", flops / duration / 1e6)) GFLOP/s")
        }
        lines.append("A windowed layer: \(ms(try time { try recordLayer(&$0, windowed) }))")
        lines.append("  layer norm: \(ms(try time { layerNorm(&$0, x, weights: buffers.small, offset: layer.norm1, into: h) }))")
        try matmul("queries, keys, values", layer.qkv, Gemm(), from: h, to: qkv)
        try matmul("attention output", layer.output, Gemm(out: 1), from: attention, to: x)
        try matmul("MLP up (GELU)", layer.up, Gemm(act: 1), from: h, to: middle)
        try matmul("MLP down", layer.down, Gemm(out: 1), from: middle, to: x)
        for (name, index) in [("windowed", windowed), ("global", global)] {
            let window = weights.global.contains(index) ? weights.grid : weights.window
            let duration = try time { kernels.attend(&$0, grid: weights.grid, window: window, qkv: qkv, rope: rope[window]!, out: attention) }
            let tokens = weights.grid * weights.grid
            let flops = 4.0 * Double(tokens * window * window * SAM3Weights.width)
            lines.append("  attention, \(name): \(ms(duration)), \(String(format: "%.0f", flops / duration / 1e6)) GFLOP/s")
        }
        lines.append("A global layer: \(ms(try time { try recordLayer(&$0, global) }))")
        lines.append("Detector neck: \(ms(try time { try recordNeck(&$0, 0) }))")
        lines.append("Tracker neck: \(ms(try time { try recordNeck(&$0, 1) }))")
        return lines.joined(separator: "\n")
    }
}

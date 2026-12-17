import Dispatch
import Foundation
import OscuruGPU
import OscuruONNX

/// SAM 3.1's image pass on the graphics processor, through OscuruNeural's own kernels (WGSL, run by
/// WebGPU: Metal on Apple's devices, Vulkan elsewhere): the same pixels in and the same six feature
/// levels out as `image.onnx`, from that file's own weights.
///
/// It works from the 4-bit weights as ONNX Runtime stores them, in 32-bit floats (the features
/// follow the model's exact maths to about 0.005%) or with the transformer's matmuls in 16-bit
/// arithmetic (about 0.1-0.4% from it). ONNX Runtime on the processor rounds activations to 8 bits
/// inside each 4-bit matmul, and lands 3-8% from it.
///
/// As a `SAM3Accelerator` it runs `image.onnx` for `SAM3Finder`, taking its `pixels` and giving the
/// outputs asked for by name (d0-d2, t0-t2).
public final class SAM3GPUImagePass: SAM3Accelerator, @unchecked Sendable {
    /// The arithmetic of the transformer's matmuls.
    public enum Arithmetic: String, Sendable, CaseIterable {
        case float32 = "32-bit floats"
        /// 16-bit inside each run of 16 products, 32-bit sums of those; 32-bit floats on a
        /// graphics processor without `f16`.
        case float16 = "16-bit floats inside, 32-bit sums"
    }

    private let model: URL
    private let arithmetic: Arithmetic
    private let lock = NSLock()
    private var prepared: Prepared?

    /// `image.onnx` at `model`, its data file beside it.
    public init(model: URL, arithmetic: Arithmetic = .float32) {
        self.model = model
        self.arithmetic = arithmetic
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

    public func runs(_ file: SAM3Finder.File) -> Bool { file == .image }

    public func run(_ file: SAM3Finder.File, _ inputs: [ONNXModel.Input], outputs names: [String]) throws -> [ONNXModel.Output] {
        guard file == .image, let input = inputs.first(where: { $0.name == "pixels" }), let pixels = input.floats, input.shape.count == 4 else {
            throw ONNXModel.Failure(description: "the GPU image pass runs only image.onnx, on its pixels")
        }
        let all = try run(pixels: pixels, side: Int(input.shape[3]))
        let order = ["d0", "d1", "d2", "t0", "t1", "t2"]
        return try names.map { name in
            guard let index = order.firstIndex(of: name) else { throw ONNXModel.Failure(description: "the image pass gives no \(name)") }
            return all[index]
        }
    }

    public func letGo() {
        lock.withLock { prepared = nil }
    }

    /// The graphics processor it runs on, such as "Apple A20 Pro GPU (Metal)"; opens it.
    public func device() throws -> String {
        let gpu = try GPU.shared()
        return "\(gpu.name) (\(gpu.backend))"
    }

    /// How long each kind of step takes on this device: each timed on its own, `rounds` times, the
    /// median kept.
    public func profile(rounds: Int = 5) throws -> String {
        try lock.withLock { try prepare().profile(rounds: rounds) }
    }

    private func prepare() throws -> Prepared {
        if let prepared { return prepared }
        let gpu = try GPU.shared()
        let made = try Prepared(gpu: gpu, weights: SAM3Weights(model: model), arithmetic: arithmetic)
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
    /// One stamp a submission (stamp.wgsl), and how many runs there have been.
    let stampBuffer: Buffer
    var runs: UInt32 = 0
    /// The six outputs, d0–d2 then t0–t2, channels first.
    let outputs: [(buffer: Buffer, shape: [Int])]

    struct NeckBuffers {
        let up0, up0b, conv0, up1, conv1, project2, conv2: (weights: Buffer, bias: Buffer, rows: Int, depth: Int)
    }

    struct Kernels {
        let layerNorm: Kernel
        let attention: Kernel
        let stamp: Kernel
        /// What the 4-bit matmuls work in (16-bit only where the device has `f16`).
        let arithmetic: SAM3GPUImagePass.Arithmetic
        private let gpu: GPU

        /// Whether the kernels keep wgpu's runtime checks (`GPU.kernel(checked:)`). They are written
        /// so every index stays in range without them, and are much faster on Metal without them.
        let checked: Bool

        init(gpu: GPU, arithmetic: SAM3GPUImagePass.Arithmetic = .float32, checked: Bool = false) throws {
            self.gpu = gpu
            self.arithmetic = gpu.hasF16 ? arithmetic : .float32
            self.checked = checked
            layerNorm = try gpu.kernel(try Kernels.source("layernorm"), label: "layernorm", checked: checked)
            stamp = try gpu.kernel(try Kernels.source("stamp"), label: "stamp", checked: checked)
            attention = try gpu.kernel(try Kernels.source("attention"), label: "attention", checked: checked)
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
            commands.dispatch(
                attention, width: (window * window + 63) / 64 * attention.workgroupSize.x, height: SAM3Weights.heads, depth: across * across, bindings)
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

        /// The matmul kernel for these modes (gemm_common.wgsl).
        func gemm(a: Int, b: Int, act: Int, out: Int) throws -> Kernel {
            let constants = ["A_MODE": "\(a)", "B_MODE": "\(b)", "ACT": "\(act)", "OUT": "\(out)"]
            // The transformer's matmuls (4-bit weights) in the arithmetic asked for; the patches and
            // the necks always in 32-bit floats (a few percent of the work).
            let name = b == 0 && arithmetic == .float16 ? "gemm16" : "gemm"
            return try gpu.kernel(try Kernels.source(name, constants), label: "\(name)[\(a)\(b)\(act)\(out)]", checked: checked)
        }

        /// Workgroups for an M × N matmul: one a 128 × 128 tile, up to `most`, each then taking
        /// tiles in turn.
        static func groups(m: Int, n: Int, most: Int = 192) -> Int {
            min(most, ((m + 127) / 128) * ((n + 127) / 128))
        }
    }

    init(gpu: GPU, weights: SAM3Weights, arithmetic: SAM3GPUImagePass.Arithmetic) throws {
        self.gpu = gpu
        self.weights = weights
        kernels = try Kernels(gpu: gpu, arithmetic: arithmetic)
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
        stampBuffer = try gpu.buffer(bytes: 64 * 4, label: "stamps")
        let g = weights.grid
        outputs = try [
            ([1, 256, 4 * g, 4 * g], "d0"), ([1, 256, 2 * g, 2 * g], "d1"), ([1, 256, g, g], "d2"),
            ([1, necks[1].conv0.rows, 4 * g, 4 * g], "t0"), ([1, necks[1].conv1.rows, 2 * g, 2 * g], "t1"), ([1, 256, g, g], "t2"),
        ].map { shape, label in (try gpu.buffer(bytes: shape.reduce(1, *) * 4, label: label), shape) }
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
        m: Int, n: Int, k: Int, blocks: Int = 0, bOffset: Int = 0, sOffset: Int = 0, biasOffset: Int = 0, extra: Buffer? = nil,
        using other: Kernels? = nil
    ) throws {
        let kernel = try (other ?? kernels).gemm(a: mode.a, b: mode.b, act: mode.act, out: mode.out)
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

    /// Layers a submission: the pass goes to the device in parts, as one long command buffer can
    /// outlast what a GPU lets one run (on CI's Mac, one of tens of seconds was dropped, and every
    /// command buffer after it with it).
    static let layersAPart = 1

    /// The pass's submissions: the embedding with the first layer, each other layer on its own,
    /// then the necks.
    var parts: Int { (weights.layers.count + Self.layersAPart - 1) / Self.layersAPart + 1 }

    func record(part: Int, _ commands: inout Commands) throws {
        let layerParts = parts - 1
        if part == 0 { try recordEmbedding(&commands) }
        if part < layerParts {
            for index in (part * Self.layersAPart)..<min(weights.layers.count, (part + 1) * Self.layersAPart) { try recordLayer(&commands, index) }
        } else {
            try recordNeck(&commands, 0)
            try recordNeck(&commands, 1)
        }
    }

    /// The whole pass, part by part, each ending with its stamp; the stamps are read back with the
    /// last part and must all be this run's.
    func runParts(_ last: (inout Commands) -> Void = { _ in }) throws {
        runs &+= 1
        var stamps: BufferReadback?
        for part in 0..<parts {
            var commands = Commands()
            try record(part: part, &commands)
            var params = Params()
            for value in [part, Int(runs), 0, 0] { params.uint(value) }
            commands.dispatch(kernels.stamp, width: 1, [.params(params), .buffer(stampBuffer)])
            if part == parts - 1 {
                last(&commands)
                stamps = commands.read(stampBuffer, bytes: parts * 4)
            }
            try gpu.run(commands, label: "SAM 3.1 image pass, part \(part + 1) of \(parts)")
        }
        let seen = stamps?.data.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) } ?? []
        guard seen.count == parts, seen.allSatisfy({ $0 == runs }) else {
            throw GPUError.lost("the graphics processor did not run all of SAM 3.1's image pass (stamps \(seen), wanted \(runs))")
        }
    }

    func run(pixels input: [Float]) throws -> [ONNXModel.Output] {
        try input.withUnsafeBytes { try gpu.write($0, to: pixels) }
        var readbacks: [BufferReadback] = []
        try runParts { commands in readbacks = outputs.map { commands.read($0.buffer, bytes: $0.shape.reduce(1, *) * 4) } }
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
        var lines: [String] = ["\(gpu.name) (\(gpu.backend)), the transformer's matmuls in \(kernels.arithmetic.rawValue)"]
        var samples: [Double] = []
        for _ in 0..<rounds {
            let start = DispatchTime.now().uptimeNanoseconds
            try runParts()
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        lines.append("Image pass without reading back (\(parts) submissions): \(ms(samples.sorted()[samples.count / 2]))")
        let readback = try time { commands in for output in outputs { _ = commands.read(output.buffer, bytes: output.shape.reduce(1, *) * 4) } }
        lines.append("Reading the features back: \(ms(readback))")
        lines.append("Patch embedding: \(ms(try time { try recordEmbedding(&$0) }))")
        let layer = weights.layers[windowed]
        let buffers = layers[windowed]
        func matmul(_ name: String, _ matrix: SAM3Weights.Matrix, _ mode: Gemm, from: Buffer, to: Buffer, using other: Kernels? = nil) throws {
            let duration = try time {
                try gemm(
                    &$0, mode, a: from, weights: buffers.quantised, scales: buffers.scales, bias: buffers.small, out: to, m: tokens, n: matrix.rows,
                    k: matrix.depth, blocks: matrix.blocks, bOffset: matrix.words, sOffset: matrix.scales, biasOffset: matrix.bias, using: other)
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
        // What wgpu's runtime checks cost (bounds clamping, loop counters): the kernels compiled with them.
        let checkedKernels = try Kernels(gpu: gpu, arithmetic: kernels.arithmetic, checked: true)
        try matmul("MLP up (GELU), with wgpu's runtime checks", layer.up, Gemm(act: 1), from: h, to: middle, using: checkedKernels)
        let duration = try time { checkedKernels.attend(&$0, grid: weights.grid, window: weights.grid, qkv: qkv, rope: rope[weights.grid]!, out: attention) }
        lines.append("  attention, global, with wgpu's runtime checks: \(ms(duration))")
        lines.append("Detector neck: \(ms(try time { try recordNeck(&$0, 0) }))")
        lines.append("Tracker neck: \(ms(try time { try recordNeck(&$0, 1) }))")
        return lines.joined(separator: "\n")
    }
}

/// Several accelerators as one: each of SAM 3.1's files runs on the first that runs it (our own
/// kernels for the image pass, say, and Core ML for the detector).
public final class SAM3Accelerators: SAM3Accelerator, @unchecked Sendable {
    let all: [any SAM3Accelerator]

    public init(_ all: [any SAM3Accelerator]) {
        self.all = all
    }

    public func runs(_ file: SAM3Finder.File) -> Bool {
        all.contains { $0.runs(file) }
    }

    public func run(_ file: SAM3Finder.File, _ inputs: [ONNXModel.Input], outputs names: [String]) throws -> [ONNXModel.Output] {
        guard let accelerator = all.first(where: { $0.runs(file) }) else {
            throw GPUError.invalid("no accelerator runs SAM 3.1's \(file.rawValue)")
        }
        return try accelerator.run(file, inputs, outputs: names)
    }

    public func letGo() {
        for accelerator in all { accelerator.letGo() }
    }
}

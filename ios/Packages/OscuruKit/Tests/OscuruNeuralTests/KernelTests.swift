import Foundation
import OscuruGPU
import XCTest

@testable import OscuruNeural

/// Each kernel against plain loops in doubles, on small shapes that leave partial tiles.
final class KernelTests: XCTestCase {
    var gpu: GPU!
    var kernels: Prepared.Kernels!

    override func setUpWithError() throws {
        do { gpu = try GPU.shared() } catch { throw XCTSkip("no graphics processor: \(error)") }
        kernels = try Prepared.Kernels(gpu: gpu)
    }

    struct Random {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        mutating func normal() -> Float { Float((next() + next() + next() - 1.5) * 2) }
        mutating func floats(_ count: Int) -> [Float] { (0..<count).map { _ in normal() } }
    }

    func upload<T>(_ values: [T]) throws -> Buffer {
        try values.withUnsafeBytes { bytes in
            let buffer = try gpu.buffer(bytes: max(16, bytes.count))
            try gpu.write(bytes, to: buffer)
            return buffer
        }
    }

    func assertClose(_ got: [Float], _ want: [Double], _ what: String, relative: Double = 2e-5, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.count, want.count, what, file: file, line: line)
        let scale = max(1e-6, want.map(abs).max() ?? 0)
        let worst = zip(got, want).map { abs(Double($0) - $1) }.max() ?? 0
        XCTAssertLessThan(worst / scale, relative, "\(what): off by \(worst) of \(scale)", file: file, line: line)
    }

    /// A matmul with these modes (a, b, act, out), the output starting as `target`: its output from
    /// one workgroup taking every tile, from one a tile, and from kernels compiled with wgpu's
    /// runtime checks (which must change nothing).
    func gemm(
        _ modes: (Int, Int, Int, Int), m: Int, n: Int, _ values: [Int], a: [Float], b: Buffer, scales: [Float] = [0], bias: [Float], target: [Float],
        extra: [Float] = [0], using kernels: Prepared.Kernels? = nil
    ) throws -> [(String, [Float])] {
        let kernels = kernels ?? self.kernels!
        let checked = try Prepared.Kernels(gpu: gpu, arithmetic: kernels.arithmetic, checked: true)
        var params = Params()
        for value in values + [Int](repeating: 0, count: 12 - values.count) { params.uint(value) }
        let inputs = [try upload(a), b, try upload(scales), try upload(bias)]
        return try [("one workgroup", kernels, 1), ("a workgroup a tile", kernels, 192), ("with runtime checks", checked, 192)].map { name, kernels, most in
            let kernel = try kernels.gemm(a: modes.0, b: modes.1, act: modes.2, out: modes.3)
            let out = try upload(target)
            var commands = Commands()
            commands.dispatch(
                kernel, width: Prepared.Kernels.groups(m: m, n: n, most: most) * kernel.workgroupSize.x,
                [.params(params)] + (inputs + [out, try upload(extra)]).map { .buffer($0) })
            let readback = commands.read(out, bytes: target.count * 4)
            try gpu.run(commands)
            return (name, readback.floats)
        }
    }

    func gelu(_ x: Double) -> Double { 0.5 * x * (1 + erf(x / 2.squareRoot())) }

    func testFourBitMatmulWithEachEnding() throws {
        var random = Random(state: 7)
        let (m, n, k) = (150, 136, 384 + 128)
        let blocks = k / 128
        let x = random.floats(m * k)
        var quantised = [UInt8](repeating: 0, count: n * k / 2)
        var scales: [Float] = []
        var weights = [Double](repeating: 0, count: n * k)
        let values = (0..<(n * k)).map { _ in UInt8(random.next() * 16) & 15 }
        for row in 0..<n {
            for block in 0..<blocks {
                let scale = Float(random.next() * 0.1)
                let zero = Float(Int(random.next() * 16) & 15)
                scales += [scale, zero]
                for index in (block * 128)..<((block + 1) * 128) {
                    weights[row * k + index] = (Double(values[row * k + index]) - Double(zero)) * Double(scale)
                }
            }
            for index in stride(from: 0, to: k, by: 2) {
                quantised[(row * k + index) / 2] = values[row * k + index] | (values[row * k + index + 1] << 4)
            }
        }
        let bias = random.floats(n + 5)
        let residual = random.floats(m * n)
        for (act, out) in [(0, 0), (1, 0), (0, 1), (0, 3)] {
            let got = try gemm(
                (0, 0, act, out), m: m, n: n, [m, n, k, 0, 0, 0, blocks, 0, 0, 5], a: x, b: try upload(quantised), scales: scales, bias: bias,
                target: out == 1 ? residual : [Float](repeating: 0, count: m * n))
            // And in 16-bit arithmetic, where the device has it: about 1e-3 of the largest value.
            let half = try gpu.hasF16
                ? gemm(
                    (0, 0, act, out), m: m, n: n, [m, n, k, 0, 0, 0, blocks, 0, 0, 5], a: x, b: try upload(quantised), scales: scales, bias: bias,
                    target: out == 1 ? residual : [Float](repeating: 0, count: m * n), using: Prepared.Kernels(gpu: gpu, arithmetic: .float16)) : []
            var want = [Double](repeating: 0, count: m * n)
            for row in 0..<m {
                for column in 0..<n {
                    var sum = Double(bias[5 + column])
                    for index in 0..<k { sum += Double(x[row * k + index]) * weights[column * k + index] }
                    if act == 1 { sum = gelu(sum) }
                    if out == 1 { sum += Double(residual[row * n + column]) }
                    want[out == 3 ? column * m + row : row * n + column] = sum
                }
            }
            for (tiles, values) in got { assertClose(values, want, "act \(act), out \(out), \(tiles)") }
            for (tiles, values) in half { assertClose(values, want, "act \(act), out \(out), \(tiles), 16-bit", relative: 5e-3) }
        }
    }

    func testConvolutions() throws {
        var random = Random(state: 11)
        let (height, width, inputs, outputs) = (12, 10, 40, 24)
        let picture = random.floats(height * width * inputs)
        // 3 × 3, rows of (ky, kx, ci), into planes.
        let rows = random.floats(outputs * 9 * inputs)
        let bias = random.floats(outputs)
        let got = try gemm(
            (2, 1, 0, 3), m: height * width, n: outputs, [height * width, outputs, 9 * inputs, width, height, inputs], a: picture, b: try upload(rows),
            bias: bias, target: [Float](repeating: 0, count: outputs * height * width))
        var want = [Double](repeating: 0, count: outputs * height * width)
        for o in 0..<outputs {
            for y in 0..<height {
                for x in 0..<width {
                    var sum = Double(bias[o])
                    for tap in 0..<9 {
                        let (sy, sx) = (y + tap / 3 - 1, x + tap % 3 - 1)
                        guard sy >= 0, sx >= 0, sy < height, sx < width else { continue }
                        for i in 0..<inputs { sum += Double(rows[(o * 9 + tap) * inputs + i]) * Double(picture[(sy * width + sx) * inputs + i]) }
                    }
                    want[(o * height + y) * width + x] = sum
                }
            }
        }
        for (tiles, values) in got { assertClose(values, want, "3 × 3, \(tiles)") }

        // A 2 × 2 transposed convolution: rows n = (dy · 2 + dx) · C + c, into 2H × 2W pixels.
        let transposed = random.floats(4 * outputs * inputs)
        let tiled = random.floats(4 * outputs)
        let up = try gemm(
            (0, 1, 0, 2), m: height * width, n: 4 * outputs, [height * width, 4 * outputs, inputs, width, height, outputs], a: picture,
            b: try upload(transposed), bias: tiled, target: [Float](repeating: 0, count: 4 * height * width * outputs))
        var wantUp = [Double](repeating: 0, count: 4 * height * width * outputs)
        for y in 0..<height {
            for x in 0..<width {
                for sub in 0..<4 {
                    for c in 0..<outputs {
                        let n = sub * outputs + c
                        var sum = Double(tiled[n])
                        for i in 0..<inputs { sum += Double(transposed[n * inputs + i]) * Double(picture[(y * width + x) * inputs + i]) }
                        wantUp[((2 * y + sub / 2) * 2 * width + 2 * x + sub % 2) * outputs + c] = sum
                    }
                }
            }
        }
        for (tiles, values) in up { assertClose(values, wantUp, "transposed, \(tiles)") }
    }

    func testPatchesWithPositions() throws {
        var random = Random(state: 3)
        let side = 56
        let grid = side / 14
        let channels = 32
        let pixels = random.floats(3 * side * side)
        let patch = random.floats(channels * 588)
        let positions = random.floats(576 * channels)
        let got = try gemm(
            (1, 1, 0, 4), m: grid * grid, n: channels, [grid * grid, channels, 588, side, side], a: pixels, b: try upload(patch),
            bias: [Float](repeating: 0, count: channels), target: [Float](repeating: 0, count: grid * grid * channels), extra: positions)
        var want = [Double](repeating: 0, count: grid * grid * channels)
        for py in 0..<grid {
            for px in 0..<grid {
                for c in 0..<channels {
                    var sum = Double(positions[(py * 24 + px) * channels + c])
                    for plane in 0..<3 {
                        for dy in 0..<14 {
                            for dx in 0..<14 {
                                sum += Double(patch[c * 588 + plane * 196 + dy * 14 + dx]) * Double(pixels[(plane * side + py * 14 + dy) * side + px * 14 + dx])
                            }
                        }
                    }
                    want[(py * grid + px) * channels + c] = sum
                }
            }
        }
        for (tiles, values) in got { assertClose(values, want, "patches, \(tiles)") }
    }

    func testLayerNorm() throws {
        var random = Random(state: 5)
        let (rows, channels) = (7, 1024)
        let x = random.floats(rows * channels).map { $0 * 30 + 4 }
        let weights = random.floats(2 * channels + 3)
        let out = try upload([Float](repeating: 0, count: rows * channels))
        var params = Params()
        params.uint(rows)
        params.uint(channels)
        params.float(Float(1e-6))
        params.uint(3)
        var commands = Commands()
        commands.dispatch(kernels.layerNorm, width: rows * kernels.layerNorm.workgroupSize.x, [.params(params), .buffer(try upload(x)), .buffer(try upload(weights)), .buffer(out)])
        let readback = commands.read(out)
        try gpu.run(commands)
        var want: [Double] = []
        for row in 0..<rows {
            let values = x[(row * channels)..<((row + 1) * channels)].map(Double.init)
            let mean = values.reduce(0, +) / Double(channels)
            let variance = values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(channels)
            for c in 0..<channels { want.append((values[c] - mean) / (variance + 1e-6).squareRoot() * Double(weights[3 + c]) + Double(weights[3 + channels + c])) }
        }
        assertClose(readback.floats, want, "layer norm", relative: 1e-5)
    }

    /// Windowed and global attention on a 16 × 16 grid (windows of 8), against softmax(q kᵀ / 8) v
    /// with the rotations applied.
    func testAttention() throws {
        var random = Random(state: 9)
        let grid = 16
        let tokens = grid * grid
        let qkv = random.floats(tokens * 3072)
        for window in [8, 16] {
            let table = Prepared.rope(side: window, window: 8)
            let across = grid / window
            var want = [Double](repeating: 0, count: tokens * 1024)
            func rotated(_ token: Int, _ offset: Int, _ position: Int) -> [Double] {
                var values = [Double](repeating: 0, count: 64)
                for pair in 0..<32 {
                    let c = Double(table[position * 64 + pair])
                    let s = Double(table[position * 64 + 32 + pair])
                    let x0 = Double(qkv[token * 3072 + offset + 2 * pair])
                    let x1 = Double(qkv[token * 3072 + offset + 2 * pair + 1])
                    values[2 * pair] = x0 * c - x1 * s
                    values[2 * pair + 1] = x1 * c + x0 * s
                }
                return values
            }
            for w in 0..<(across * across) {
                let members = (0..<(window * window)).map { index in ((w / across) * window + index / window) * grid + (w % across) * window + index % window }
                for head in 0..<16 {
                    let keys = members.enumerated().map { rotated($1, 1024 + head * 64, $0) }
                    for (position, token) in members.enumerated() {
                        let query = rotated(token, head * 64, position)
                        let scores = keys.map { key in zip(query, key).map { $0 * $1 }.reduce(0, +) / 8 }
                        let top = scores.max()!
                        let weights = scores.map { exp($0 - top) }
                        let total = weights.reduce(0, +)
                        for i in 0..<64 {
                            want[token * 1024 + head * 64 + i] = zip(weights, members).map { $0 * Double(qkv[$1 * 3072 + 2048 + head * 64 + i]) }.reduce(0, +) / total
                        }
                    }
                }
            }
            let out = try upload([Float](repeating: 0, count: tokens * 1024))
            var commands = Commands()
            kernels.attend(&commands, grid: grid, window: window, qkv: try upload(qkv), rope: try upload(table), out: out)
            let readback = commands.read(out)
            try gpu.run(commands)
            assertClose(readback.floats, want, "attention, windows of \(window)", relative: 1e-5)
        }
    }
}

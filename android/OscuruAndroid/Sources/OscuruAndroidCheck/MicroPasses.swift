import Foundation
import OscuruGPU

/// More of OSCURU_MICRO=1 (`Micro.run` calls it last): what a pass costs before it does any work,
/// and what lowers that. Compute passes can only write r32f, rg32f, rgba16f and rgba32f here
/// (r16f and rg16f are not storage formats), so those are the formats priced.
extension Micro {
    static func runPasses(repeats: Int) throws {
        let gpu = try GPU.shared()

        func filled(_ format: PixelFormat, width: Int, height: Int) throws -> Texture {
            let texture = try gpu.texture(width: width, height: height, format: format, label: "micro input")
            let wide = format == .rgba32Float || format == .r32Float || format == .rg32Float
            let channels = format.bytesPerPixel / (wide ? 4 : 2)
            let values = (0..<(width * height * channels)).map { Float(($0 * 7919) % 1000) / 1000 }
            if wide {
                try values.withUnsafeBytes { try gpu.write($0, rowBytes: width * format.bytesPerPixel, to: texture) }
            } else {
                let halves = values.map { Float16($0).bitPattern }
                try halves.withUnsafeBytes { try gpu.write($0, rowBytes: width * format.bytesPerPixel, to: texture) }
            }
            return texture
        }

        /// `source` run `repeats` times: over `size` (the pictures' size), dispatched over `grid`
        /// (the invocations; `size` when nil), writing one texture per entry of `outputs`.
        /// `apart`: each repeat in a submission of its own. The time is per repeat, the
        /// nanoseconds per pixel of `size`.
        func time(
            _ name: String, _ source: String, input format: PixelFormat?, outputs: [PixelFormat], size: (Int, Int) = (width, height),
            grid: (Int, Int)? = nil, apart: Bool = false
        ) {
            do {
                let kernel = try gpu.kernel(source, label: name)
                var params = Params()
                params.ivec2(size.0, size.1)
                params.float(-0.5)
                var bindings: [Binding] = [.params(params)]
                if let format { bindings.append(.texture(try filled(format, width: size.0, height: size.1))) }
                for output in outputs {
                    bindings.append(.storage(try gpu.texture(width: size.0, height: size.1, format: output, label: "micro output")))
                }
                let grid = grid ?? size
                var one = Commands()
                one.dispatch(kernel, width: grid.0, height: grid.1, bindings)
                try gpu.run(one)
                var all = Commands()
                for _ in 0..<repeats { all.dispatch(kernel, width: grid.0, height: grid.1, bindings) }
                var best = Double.infinity
                for _ in 0..<3 {
                    let started = Date()
                    if apart {
                        for _ in 0..<repeats { try gpu.run(one) }
                    } else {
                        try gpu.run(all)
                    }
                    best = min(best, Date().timeIntervalSince(started) / Double(repeats))
                }
                print(String(format: "micro: %-44@ %6.2f ms  %5.2f ns/pixel", name as NSString, best * 1000, best * 1e9 / Double(size.0 * size.1)))
            } catch {
                print("micro: \(name) failed: \(error)")
            }
        }

        let names: [(PixelFormat, String)] = [(.r32Float, "r32float"), (.rg32Float, "rg32float"), (.rgba16Float, "rgba16float"), (.rgba32Float, "rgba32float")]

        // a. A store and nothing else: the floor of an invocation that writes.
        for (format, name) in names { time("constant to \(name)", constant(name), input: nil, outputs: [format]) }
        // b. One load, one store, each format to itself.
        for (format, name) in names { time("copy \(name) to itself", copies([name]), input: format, outputs: [format]) }
        // c. One load, then two and four stores: an output more against a pass more.
        time("copy r32float to 2 × r32float", copies(["r32float", "r32float"]), input: .r32Float, outputs: [.r32Float, .r32Float])
        time("copy r32float to 4 × r32float", copies([String](repeating: "r32float", count: 4)), input: .r32Float, outputs: [PixelFormat](repeating: .r32Float, count: 4))
        time("copy rgba16float to 2 × rgba16float", copies(["rgba16float", "rgba16float"]), input: .rgba16Float, outputs: [.rgba16Float, .rgba16Float])
        time("copy rgba16float to r32f + rg32f + rgba16f", copies(["r32float", "rg32float", "rgba16float"]), input: .rgba16Float, outputs: [.r32Float, .rg32Float, .rgba16Float])
        // d. One invocation for a 2 × 2 block of pixels: a quarter of the invocations. The mean's
        // four windows share their taps (36 loads for four pixels rather than 100).
        let half = ((width + 1) / 2, (height + 1) / 2)
        for (format, name) in [(PixelFormat.r32Float, "r32float"), (.rgba16Float, "rgba16float")] {
            time("copy \(name), 2 × 2 per invocation", copyBlocks(name), input: format, outputs: [format], grid: half)
            time("mean25 \(name) to itself", mean25(name, group: (16, 16)), input: format, outputs: [format])
            time("mean25 \(name), 2 × 2 per invocation", meanBlocks(name), input: format, outputs: [format], grid: half)
        }
        // e. The workgroup's shape (256 invocations at most), for the 25 loads.
        for group in [(32, 8), (64, 4), (8, 8), (8, 4), (4, 4)] {
            time("mean25 r32float wg \(group.0) × \(group.1)", mean25("r32float", group: group), input: .r32Float, outputs: [.r32Float])
        }
        // g. What a pass costs whatever its size, and a submission: the same copies over a quarter
        // of the pixels and over a sixteenth, and each repeat submitted on its own.
        for (format, name) in [(PixelFormat.r32Float, "r32float"), (.rgba16Float, "rgba16float")] {
            time("copy \(name), a quarter of the pixels", copies([name]), input: format, outputs: [format], size: (width / 2, height / 2))
            time("copy \(name), a sixteenth of the pixels", copies([name]), input: format, outputs: [format], size: (width / 4, height / 4))
            time("copy \(name), one submission each", copies([name]), input: format, outputs: [format], apart: true)
            time("copy \(name), a sixteenth, one submission each", copies([name]), input: format, outputs: [format], size: (width / 4, height / 4), apart: true)
        }
    }

    static func constant(_ output: String) -> String {
        """
        struct P { size: vec2i, k: f32, }
        @group(0) @binding(0) var<uniform> params: P;
        @group(0) @binding(1) var dest: texture_storage_2d<\(output), write>;
        @compute @workgroup_size(16, 16)
        fn main(@builtin(global_invocation_id) id: vec3u) {
            let p = vec2i(id.xy);
            if (p.x >= params.size.x || p.y >= params.size.y) { return; }
            textureStore(dest, p, vec4f(params.k));
        }
        """
    }

    /// One load stored to every output.
    static func copies(_ outputs: [String]) -> String {
        let declared = outputs.enumerated().map { "@group(0) @binding(\(2 + $0.offset)) var dest\($0.offset): texture_storage_2d<\($0.element), write>;" }
        let stores = outputs.indices.map { "    textureStore(dest\($0), p, v);" }
        return header + declared.joined(separator: "\n") + """

            @compute @workgroup_size(16, 16)
            fn main(@builtin(global_invocation_id) id: vec3u) {
                let p = vec2i(id.xy);
                if (p.x >= params.size.x || p.y >= params.size.y) { return; }
                let v = textureLoad(source, p, 0);
            \(stores.joined(separator: "\n"))
            }
            """
    }

    /// Each invocation copies a 2 × 2 block.
    static func copyBlocks(_ output: String) -> String {
        header + """
            @group(0) @binding(2) var dest: texture_storage_2d<\(output), write>;
            @compute @workgroup_size(16, 16)
            fn main(@builtin(global_invocation_id) id: vec3u) {
                let first = vec2i(id.xy) * 2;
                if (first.x >= params.size.x || first.y >= params.size.y) { return; }
                for (var j = 0; j < 2; j++) {
                    for (var i = 0; i < 2; i++) {
                        let p = first + vec2i(i, j);
                        if (p.x < params.size.x && p.y < params.size.y) { textureStore(dest, p, textureLoad(source, p, 0)); }
                    }
                }
            }
            """
    }

    /// The 5 × 5 B3 mean, 25 loads, in a workgroup of `group`.
    static func mean25(_ output: String, group: (Int, Int)) -> String {
        header + """
            @group(0) @binding(2) var dest: texture_storage_2d<\(output), write>;
            @compute @workgroup_size(\(group.0), \(group.1))
            fn main(@builtin(global_invocation_id) id: vec3u) {
                let p = vec2i(id.xy);
                if (p.x >= params.size.x || p.y >= params.size.y) { return; }
                var sum = vec4f(0.0);
                for (var ky = 0; ky < 5; ky++) {
                    var row = vec4f(0.0);
                    for (var kx = 0; kx < 5; kx++) { row += b3(kx) * textureLoad(source, at(p, kx - 2, ky - 2), 0); }
                    sum += b3(ky) * row;
                }
                textureStore(dest, p, sum);
            }
            """
    }

    /// The same mean for a 2 × 2 block per invocation: the 6 × 6 pixels around the block loaded
    /// once, summed along rows for each of the block's two columns, then down for its two rows.
    static func meanBlocks(_ output: String) -> String {
        header + """
            @group(0) @binding(2) var dest: texture_storage_2d<\(output), write>;
            @compute @workgroup_size(16, 16)
            fn main(@builtin(global_invocation_id) id: vec3u) {
                let first = vec2i(id.xy) * 2;
                if (first.x >= params.size.x || first.y >= params.size.y) { return; }
                var rows: array<array<vec4f, 2>, 6>;
                for (var ky = 0; ky < 6; ky++) {
                    var taps: array<vec4f, 6>;
                    for (var kx = 0; kx < 6; kx++) { taps[kx] = textureLoad(source, at(first, kx - 2, ky - 2), 0); }
                    for (var i = 0; i < 2; i++) {
                        rows[ky][i] = b3(0) * taps[i] + b3(1) * taps[i + 1] + b3(2) * taps[i + 2] + b3(3) * taps[i + 3] + b3(4) * taps[i + 4];
                    }
                }
                for (var j = 0; j < 2; j++) {
                    for (var i = 0; i < 2; i++) {
                        let p = first + vec2i(i, j);
                        if (p.x < params.size.x && p.y < params.size.y) {
                            textureStore(dest, p, b3(0) * rows[j][i] + b3(1) * rows[j + 1][i] + b3(2) * rows[j + 2][i] + b3(3) * rows[j + 3][i] + b3(4) * rows[j + 4][i]);
                        }
                    }
                }
            }
            """
    }
}

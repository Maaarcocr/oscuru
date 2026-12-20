import Foundation
import OscuruGPU

/// OSCURU_MICRO=1: small kernels timed on a 2.2 MP picture (a work area's size), each repeated
/// inside one submission so a step's own overhead and the clock's ramp drop out. For choosing how
/// the noise reduction reads, sums and writes on a phone's graphics processor.
enum Micro {
    static let width = 1392, height = 1584

    static func run(repeats: Int = 12) throws {
        let gpu = try GPU.shared()
        let sampler = try gpu.linearSampler()
        func filled(_ format: PixelFormat) throws -> Texture {
            let texture = try gpu.texture(width: width, height: height, format: format, label: "micro input")
            var values = [Float](repeating: 0, count: width * height * 4)
            for i in 0..<values.count { values[i] = Float((i * 7919) % 1000) / 1000 }
            let channels = format.bytesPerPixel / (format == .rgba32Float || format == .r32Float || format == .rg32Float ? 4 : 2)
            let kept = (0..<(width * height * channels)).map { values[$0] }
            if format == .rgba32Float || format == .r32Float || format == .rg32Float {
                try kept.withUnsafeBytes { try gpu.write($0, rowBytes: width * format.bytesPerPixel, to: texture) }
            } else {
                let halves = kept.map { Float16($0).bitPattern }
                try halves.withUnsafeBytes { try gpu.write($0, rowBytes: width * format.bytesPerPixel, to: texture) }
            }
            return texture
        }
        let in32 = try filled(.rgba32Float), in16 = try filled(.rgba16Float)
        var params = Params()
        params.ivec2(width, height)
        params.float(-0.5)

        func time(_ name: String, _ source: String, input: Texture, output format: PixelFormat, sampled: Bool = false, second: Bool = false) {
            do {
                let kernel = try gpu.kernel(source, label: name)
                let output = try gpu.texture(width: width, height: height, format: format, label: "micro output")
                var bindings: [Binding] = [.params(params), .texture(input), .storage(output)]
                if sampled { bindings.append(.sampler(sampler)) }
                if second { bindings.append(.storage(try gpu.texture(width: width, height: height, format: format, label: "micro second output"))) }
                var warm = Commands()
                warm.dispatch(kernel, width: width, height: height, bindings)
                try gpu.run(warm)
                var commands = Commands()
                for _ in 0..<repeats { commands.dispatch(kernel, width: width, height: height, bindings) }
                var best = Double.infinity
                for _ in 0..<3 {
                    let started = Date()
                    try gpu.run(commands)
                    best = min(best, Date().timeIntervalSince(started) / Double(repeats))
                }
                print(String(format: "micro: %-34@ %6.2f ms  %5.2f ns/pixel", name as NSString, best * 1000, best * 1e9 / Double(width * height)))
            } catch {
                print("micro: \(name) failed: \(error)")
            }
        }

        // 1–2. A 5 × 5 B3 mean, 25 loads straight from the texture, 32- and 16-bit, 16 × 16 and 8 × 8.
        for wg in [16, 8] {
            time("mean25 load rgba32f wg\(wg)", mean25(wg: wg, output: "rgba32float"), input: in32, output: .rgba32Float)
            time("mean25 load rgba16f wg\(wg)", mean25(wg: wg, output: "rgba16float"), input: in16, output: .rgba16Float)
        }
        // 1b. The same 25 loads from narrow textures (one or two channels), and at taps 2 and 4 apart.
        for (format, name) in [(PixelFormat.r32Float, "r32float"), (.rg32Float, "rg32float"), (.r16Float, "r16float"), (.rg16Float, "rg16float")] {
            let input = try filled(format)
            time("mean25 load \(name) wg16", mean25(wg: 16, output: "rgba32float"), input: input, output: .rgba32Float)
            if format == .r32Float {
                for spacing in [2, 4] {
                    time("mean25 load r32float spacing \(spacing)", mean25(wg: 16, output: "rgba32float", spacing: spacing), input: input, output: .rgba32Float)
                }
            }
        }
        for spacing in [2, 4] {
            time("mean25 load rgba16f spacing \(spacing)", mean25(wg: 16, output: "rgba16float", spacing: spacing), input: in16, output: .rgba16Float)
        }
        // 1c. textureGather: four texels' red per tap, 9 gathers covering a 6 × 6 square.
        time("gather 9 rgba16f wg16", gather, input: in16, output: .r32Float, sampled: true)
        // The same mean from a 20 × 20 workgroup tile (as the noise reduction reads now).
        time("mean25 tile rgba32f wg16", meanTile, input: in32, output: .rgba32Float)
        time("mean25 tile rgba16f wg16", meanTile.replacingOccurrences(of: "rgba32float", with: "rgba16float"), input: in16, output: .rgba16Float)
        // 2c. Nine bilinear taps standing for the 5 × 5 (an approximation, for its price only).
        time("mean9 bilinear rgba16f wg16", bilinear, input: in16, output: .rgba16Float, sampled: true)
        // 3. The luminance edge step's 25 weighted taps, in 32-bit and in 16-bit floats.
        for wg in [16, 8] {
            time("edge25 f32 wg\(wg)", edge(wg: wg, half: false), input: in32, output: .rg32Float)
        }
        if gpu.hasF16 {
            time("edge25 f16 wg16", edge(wg: 16, half: true), input: in32, output: .rg32Float)
        } else {
            print("micro: no 16-bit floats in shaders on this device")
        }
        // 4. One load, one store, to price each format's stores.
        for (format, name) in [(PixelFormat.r32Float, "r32float"), (.rg32Float, "rg32float"), (.rgba16Float, "rgba16float"), (.rgba32Float, "rgba32float")] {
            time("copy to \(name)", copy(name), input: in32, output: format)
        }
        time("copy rgba16f to rgba16float", copy("rgba16float"), input: in16, output: .rgba16Float)

        // 5. The same work drawn (a render pass: one triangle over the picture, the fragment
        // shader writing each pixel to colour targets) against dispatched. On a tile-based
        // graphics processor a fragment's writes may cost less than a compute store.
        func timeDraw(_ name: String, _ source: String, input: Texture, targets: [PixelFormat]) {
            do {
                let kernel = try gpu.drawKernel(source, targets: targets, label: name)
                let outputs = try targets.map { try gpu.texture(width: width, height: height, format: $0, label: "micro target") }
                let bindings: [Binding] = [.params(params), .texture(input)]
                var warm = Commands()
                warm.draw(kernel, into: outputs, bindings)
                try gpu.run(warm)
                var commands = Commands()
                for _ in 0..<repeats { commands.draw(kernel, into: outputs, bindings) }
                var best = Double.infinity
                for _ in 0..<3 {
                    let started = Date()
                    try gpu.run(commands)
                    best = min(best, Date().timeIntervalSince(started) / Double(repeats))
                }
                print(String(format: "micro: %-34@ %6.2f ms  %5.2f ns/pixel", name as NSString, best * 1000, best * 1e9 / Double(width * height)))
            } catch {
                print("micro: \(name) failed: \(error)")
            }
        }
        let in16r = try filled(.r16Float)
        time("compute copy r16f to r32float", copy("r32float"), input: in16r, output: .r32Float)
        timeDraw("draw copy r16f to r16float", drawCopy(1), input: in16r, targets: [.r16Float])
        timeDraw("draw copy r16f to r32float", drawCopy(1), input: in16r, targets: [.r32Float])
        let in16rg = try filled(.rg16Float)
        time("compute copy rg16f to rg32float", copy("rg32float"), input: in16rg, output: .rg32Float)
        timeDraw("draw copy rg16f to rg16float", drawCopy(1), input: in16rg, targets: [.rg16Float])
        time("compute copy rgba16f to rgba16f", copy("rgba16float"), input: in16, output: .rgba16Float)
        timeDraw("draw copy rgba16f to rgba16f", drawCopy(1), input: in16, targets: [.rgba16Float])
        time("compute copy rgba16f to 2 rgba16f", copyTwice, input: in16, output: .rgba16Float, second: true)
        timeDraw("draw copy rgba16f to 2 rgba16f", drawCopy(2), input: in16, targets: [.rgba16Float, .rgba16Float])
        time("compute mean25 r16f to r32float", mean25(wg: 16, output: "r32float"), input: in16r, output: .r32Float)
        timeDraw("draw mean25 r16f to r16float", drawMean25, input: in16r, targets: [.r16Float])
        timeDraw("draw mean25 r16f to r32float", drawMean25, input: in16r, targets: [.r32Float])
        time("compute mean25 rgba16f to rgba16f", mean25(wg: 16, output: "rgba16float"), input: in16, output: .rgba16Float)
        timeDraw("draw mean25 rgba16f to rgba16f", drawMean25, input: in16, targets: [.rgba16Float])
        // 6. What a pass costs before its work, and what lowers it (MicroPasses.swift).
        try runPasses(repeats: repeats)
    }

    static let drawHeader = header + """
        @vertex
        fn vertex(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
            let uv = vec2f(f32((i << 1u) & 2u), f32(i & 2u));
            return vec4f(uv * 2.0 - 1.0, 0.0, 1.0);
        }

        """

    static func drawCopy(_ targets: Int) -> String {
        if targets == 1 {
            return drawHeader + """
                @fragment
                fn fragment(@builtin(position) position: vec4f) -> @location(0) vec4f { return textureLoad(source, at(vec2i(position.xy), 0, 0), 0); }
                """
        }
        return drawHeader + """
            struct Out { @location(0) a: vec4f, @location(1) b: vec4f, }
            @fragment
            fn fragment(@builtin(position) position: vec4f) -> Out {
                let v = textureLoad(source, at(vec2i(position.xy), 0, 0), 0);
                return Out(v, v * 0.5);
            }
            """
    }

    static let drawMean25 = drawHeader + """
        @fragment
        fn fragment(@builtin(position) position: vec4f) -> @location(0) vec4f {
            let p = vec2i(position.xy);
            var sum = vec4f(0.0);
            for (var ky = 0; ky < 5; ky++) {
                var row = vec4f(0.0);
                for (var kx = 0; kx < 5; kx++) { row += b3(kx) * textureLoad(source, at(p, kx - 2, ky - 2), 0); }
                sum += b3(ky) * row;
            }
            return sum;
        }
        """

    static let copyTwice = header + """
        @group(0) @binding(2) var dest: texture_storage_2d<rgba16float, write>;
        @group(0) @binding(3) var dest2: texture_storage_2d<rgba16float, write>;
        @compute @workgroup_size(16, 16)
        fn main(@builtin(global_invocation_id) id: vec3u) {
            let p = vec2i(id.xy);
            if (p.x >= params.size.x || p.y >= params.size.y) { return; }
            let v = textureLoad(source, p, 0);
            textureStore(dest, p, v);
            textureStore(dest2, p, v * 0.5);
        }
        """

    static let header = """
        struct P { size: vec2i, k: f32, }
        @group(0) @binding(0) var<uniform> params: P;
        @group(0) @binding(1) var source: texture_2d<f32>;
        fn b3(k: i32) -> f32 {
            switch k {
                case 0, 4: { return 0.0625; }
                case 1, 3: { return 0.25; }
                default: { return 0.375; }
            }
        }
        fn at(p: vec2i, dx: i32, dy: i32) -> vec2i { return clamp(p + vec2i(dx, dy), vec2i(0), params.size - 1); }

        """

    static func mean25(wg: Int, output: String, spacing: Int = 1) -> String {
        header + """
            @group(0) @binding(2) var dest: texture_storage_2d<\(output), write>;
            @compute @workgroup_size(\(wg), \(wg))
            fn main(@builtin(global_invocation_id) id: vec3u) {
                let p = vec2i(id.xy);
                if (p.x >= params.size.x || p.y >= params.size.y) { return; }
                var sum = vec4f(0.0);
                for (var ky = 0; ky < 5; ky++) {
                    var row = vec4f(0.0);
                    for (var kx = 0; kx < 5; kx++) { row += b3(kx) * textureLoad(source, at(p, (kx - 2) * \(spacing), (ky - 2) * \(spacing)), 0); }
                    sum += b3(ky) * row;
                }
                textureStore(dest, p, sum);
            }
            """
    }

    static let meanTile = header + """
        @group(0) @binding(2) var dest: texture_storage_2d<rgba32float, write>;
        var<workgroup> places: array<vec4f, 400>;
        var<workgroup> rows: array<vec4f, 320>;
        @compute @workgroup_size(16, 16)
        fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
            let first = vec2i(group.xy) * 16;
            for (var i = i32(index); i < 400; i += 256) { places[i] = textureLoad(source, at(first, i % 20 - 2, i / 20 - 2), 0); }
            workgroupBarrier();
            for (var i = i32(index); i < 320; i += 256) {
                let a = i / 16 * 20 + i % 16;
                rows[i] = b3(0) * places[a] + b3(1) * places[a + 1] + b3(2) * places[a + 2] + b3(3) * places[a + 3] + b3(4) * places[a + 4];
            }
            workgroupBarrier();
            let i = i32(index);
            let p = first + vec2i(lid.xy);
            if (p.x >= params.size.x || p.y >= params.size.y) { return; }
            textureStore(dest, p, b3(0) * rows[i] + b3(1) * rows[i + 16] + b3(2) * rows[i + 32] + b3(3) * rows[i + 48] + b3(4) * rows[i + 64]);
        }
        """

    static let bilinear = header + """
        @group(0) @binding(2) var dest: texture_storage_2d<rgba16float, write>;
        @group(0) @binding(3) var bilinear_sampler: sampler;
        @compute @workgroup_size(16, 16)
        fn main(@builtin(global_invocation_id) id: vec3u) {
            let p = vec2i(id.xy);
            if (p.x >= params.size.x || p.y >= params.size.y) { return; }
            let size = vec2f(params.size);
            let o = array<f32, 3>(-1.2, 0.0, 1.2);
            let w = array<f32, 3>(0.3125, 0.375, 0.3125);
            var sum = vec4f(0.0);
            for (var y = 0; y < 3; y++) {
                for (var x = 0; x < 3; x++) {
                    let uv = (vec2f(p) + 0.5 + vec2f(o[x], o[y])) / size;
                    sum += w[x] * w[y] * textureSampleLevel(source, bilinear_sampler, uv, 0.0);
                }
            }
            textureStore(dest, p, sum);
        }
        """

    static let gather = header + """
        @group(0) @binding(2) var dest: texture_storage_2d<r32float, write>;
        @group(0) @binding(3) var bilinear_sampler: sampler;
        @compute @workgroup_size(16, 16)
        fn main(@builtin(global_invocation_id) id: vec3u) {
            let p = vec2i(id.xy);
            if (p.x >= params.size.x || p.y >= params.size.y) { return; }
            let size = vec2f(params.size);
            var sum = vec4f(0.0);
            for (var y = 0; y < 3; y++) {
                for (var x = 0; x < 3; x++) {
                    let uv = (vec2f(p) + vec2f(f32(2 * x - 2), f32(2 * y - 2)) + 1.0) / size;
                    sum += b3(x) * b3(y) * textureGather(0, source, bilinear_sampler, uv);
                }
            }
            textureStore(dest, p, vec4f(sum.x + sum.y + sum.z + sum.w, 0.0, 0.0, 0.0));
        }
        """

    static func edge(wg: Int, half: Bool) -> String {
        let t = half ? "f16" : "f32"
        return (half ? "enable f16;\n" : "") + header + """
            @group(0) @binding(2) var dest: texture_storage_2d<rg32float, write>;
            @compute @workgroup_size(\(wg), \(wg))
            fn main(@builtin(global_invocation_id) id: vec3u) {
                let p = vec2i(id.xy);
                if (p.x >= params.size.x || p.y >= params.size.y) { return; }
                let c0 = \(t)(textureLoad(source, p, 0).x);
                let k = \(t)(params.k);
                var sum = vec2<\(t)>(0.0);
                for (var ky = 0; ky < 5; ky++) {
                    for (var kx = 0; kx < 5; kx++) {
                        let c = \(t)(textureLoad(source, at(p, kx - 2, ky - 2), 0).x);
                        let d = c0 - c;
                        let w = \(t)(b3(kx) * b3(ky)) * exp(k * d * d);
                        sum += vec2<\(t)>(w * c, w);
                    }
                }
                let next = f32(sum.x / sum.y);
                textureStore(dest, p, vec4f(next, f32(c0) - next, 0.0, 0.0));
            }
            """
    }

    static func copy(_ output: String) -> String {
        header + """
            @group(0) @binding(2) var dest: texture_storage_2d<\(output), write>;
            @compute @workgroup_size(16, 16)
            fn main(@builtin(global_invocation_id) id: vec3u) {
                let p = vec2i(id.xy);
                if (p.x >= params.size.x || p.y >= params.size.y) { return; }
                textureStore(dest, p, textureLoad(source, p, 0));
            }
            """
    }
}

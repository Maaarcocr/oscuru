import Foundation
import OscuruCore
import OscuruGPU

/// OSCURU_MICRO_BLOCKED=1: the demosaic's last step (demosaic_rgb.wgsl, the app's own file) timed
/// alone on a work area's size, at working scales 1, 2 and 4 and each block origin, to find why
/// scale 4 (a 480 thumbnail) costs the Pixel 10 Pro three to four times scale 1.
enum MicroBlocked {
    static let width = 1424, height = 1600, reach = 8

    static func source() throws -> String {
        func file(_ name: String) throws -> String {
            guard let url = Resources.url(module: "OscuruRaw", name: "\(name).wgsl", subdirectory: "Kernels", bundled: {
                // Beside the tool, as SwiftPM builds it.
                let here = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                return here.appending(path: "OscuruKit_OscuruRaw.bundle/Kernels/\(name).wgsl")
            }) else {
                throw GPUError.invalid("no \(name).wgsl")
            }
            return try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.hasPrefix("//! raw") }.joined(separator: "\n")
        }
        return try [file("raw"), file("demosaic_params"), file("demosaic_rgb")].joined(separator: "\n")
            .replacingOccurrences(of: "{{FORMAT}}", with: "rgba32float")
    }

    static func run(repeats: Int = 8) throws {
        let gpu = try GPU.shared()
        let text = try source()
        let blocked = try gpu.kernel(text, entry: "blocked", label: "blocked")
        // The same sums with loops of a length the compiler knows (at most 4 × 4).
        let fixed = try gpu.kernel(text.replacingOccurrences(of: loop, with: fixedLoop), entry: "blocked", label: "blocked fixed")
        // One pixel a block instead of its sum (for where the time goes only).
        let one = try gpu.kernel(text.replacingOccurrences(of: loop, with: "    sum = developed_here[(low.y - corner.y) * 16 + low.x - corner.x];\n"), entry: "blocked", label: "blocked one")
        // Each row summed by its own invocation, then the rows (other sums: for its price only).
        let rows = try gpu.kernel(text.replacingOccurrences(of: blockedEntry(text), with: rowsEntry), entry: "blocked", label: "blocked rows")
        let plain = try gpu.kernel(text, entry: "main", label: "rgb")
        let mw = width + 2 * reach, mh = height + 2 * reach
        func filled(_ format: PixelFormat, channels: Int) throws -> Texture {
            let texture = try gpu.texture(width: mw, height: mh, format: format, label: "micro input")
            let values = (0..<(mw * mh * channels)).map { Float(($0 * 7919) % 1000) / 1000 + 0.01 }
            try values.withUnsafeBytes { try gpu.write($0, rowBytes: mw * format.bytesPerPixel, to: texture) }
            return texture
        }
        let mosaic = try filled(.r32Float, channels: 1), green = try filled(.r32Float, channels: 1)
        let colours = try filled(.rg32Float, channels: 2), sums = try filled(.rg32Float, channels: 2)
        let picture = try gpu.texture(width: width, height: height, format: .rgba32Float, label: "micro picture")
        let start = try gpu.texture(width: width, height: height, format: .rgba32Float, label: "micro start")
        var d = Params()
        d.ivec2(mw, mh)
        d.ivec2(0, 0)
        d.ivec4(0, 1, 1, 2)
        d.vec2(0.01, 0.1)
        d.vec2(0.5, 0.5)
        d.vec4(0.001, 0.0001, 0.001, 0.0001)
        d.ivec4(reach, reach, width, height)

        func time(_ name: String, _ build: (inout Commands) -> Void) {
            do {
                var warm = Commands()
                build(&warm)
                try gpu.run(warm)
                var commands = Commands()
                for _ in 0..<repeats { build(&commands) }
                var best = Double.infinity
                for _ in 0..<3 {
                    let started = Date()
                    try gpu.run(commands)
                    best = min(best, Date().timeIntervalSince(started) / Double(repeats))
                }
                print(String(format: "micro blocked: %-28@ %6.2f ms", name as NSString, best * 1000))
            } catch {
                print("micro blocked: \(name) failed: \(error)")
            }
        }
        time("main (per pixel, stores)") { c in
            c.dispatch(plain, width: width, height: height, [.params(d), .texture(mosaic), .texture(green), .texture(colours), .texture(sums), .storage(picture)])
        }
        for w in [1, 2, 4] {
            for offset in Set([0, 1 - w, -1]).sorted() where offset > -w {
                for keep in [0, 1] {
                    let blocks = ((width - offset + w - 1) / w, (height - offset + w - 1) / w)
                    var b = Params()
                    b.ivec4(w, offset, offset, keep)
                    b.ivec2(blocks.0, blocks.1)
                    b.ivec2(width, height)
                    b.float(Float(0))
                    var k = Params()
                    k.ivec2(0, 0)
                    k.ivec2(blocks.0, blocks.1)
                    k.ivec2(0, 0)
                    for (name, kernel) in [("", blocked), (" fixed", fixed), (" rows", rows), (" one", one)] {
                        time("w \(w) origin \(offset) keep \(keep)\(name)") { c in
                            c.dispatch(
                                kernel, width: blocks.0 * w, height: blocks.1 * w,
                                [.params(d), .texture(mosaic), .texture(green), .texture(colours), .texture(sums), .storage(picture), .storage(start), .params(b), .params(k)])
                        }
                    }
                }
            }
        }
    }

    static let loop = """
    for (var y = low.y; y < high.y; y++) {
        for (var x = low.x; x < high.x; x++) {
            sum += developed_here[(y - corner.y) * 16 + x - corner.x];
        }
    }
"""
    static let fixedLoop = """
    let extent = high - low;
    for (var dy = 0; dy < 4; dy++) {
        if (dy >= extent.y) { break; }
        for (var dx = 0; dx < 4; dx++) {
            if (dx >= extent.x) { break; }
            sum += developed_here[(low.y + dy - corner.y) * 16 + low.x + dx - corner.x];
        }
    }
"""
    /// The kernel's blocked entry, from its workgroup array to the end.
    static func blockedEntry(_ text: String) -> String {
        String(text[text.range(of: "var<workgroup> developed_here")!.lowerBound...])
    }
    static let rowsEntry = """
struct Kept {
    first: vec2i,
    last: vec2i,
    at: vec2i,
}

@group(0) @binding(8) var<uniform> kept: Kept;

var<workgroup> developed_here: array<vec3f, 256>;
var<workgroup> row_sums: array<vec3f, 256>;

@compute @workgroup_size(16, 16)
fn blocked(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let w = blocks.blocks.x;
    let side = 16 / w;
    let first_block = vec2i(group.xy) * side;
    let corner = blocks.blocks.yz + first_block * w;
    let local = vec2i(lid.xy);
    let q = corner + local;
    let block = first_block + local / w;
    var rgb = vec3f(0.0);
    if (all(q >= vec2i(0)) && all(q < blocks.pixels) && all(block < blocks.size)) {
        rgb = developed(q);
        if (blocks.blocks.w != 0) { textureStore(output, q, vec4f(rgb, 0.0)); }
    }
    developed_here[index] = rgb;
    workgroupBarrier();
    // Invocations at a block's first column sum their row of it.
    if (local.x % w == 0) {
        var row = vec3f(0.0);
        for (var dx = 0; dx < w; dx++) { row += developed_here[index + u32(dx)]; }
        row_sums[index] = row;
    }
    workgroupBarrier();
    if (any(local % w != vec2i(0)) || any(block >= blocks.size)) { return; }
    var sum = vec3f(0.0);
    for (var dy = 0; dy < w; dy++) { sum += row_sums[index + u32(dy * 16)]; }
    let low = max(blocks.blocks.yz + block * w, vec2i(0));
    let high = min(blocks.blocks.yz + (block + 1) * w, blocks.pixels);
    let mean = sum / f32((high.x - low.x) * (high.y - low.y));
    if (any(block < kept.first) || any(block >= kept.last)) { return; }
    textureStore(start, block + kept.at, vec4f((mean.r + 2.0 * mean.g + mean.b) / 4.0, mean.r - mean.g, mean.b - mean.g, 0.0));
}
"""
}

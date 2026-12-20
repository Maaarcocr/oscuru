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
                    time("w \(w) origin \(offset) keep \(keep)") { c in
                        c.dispatch(
                            blocked, width: blocks.0 * w, height: blocks.1 * w,
                            [.params(d), .texture(mosaic), .texture(green), .texture(colours), .texture(sums), .storage(picture), .storage(start), .params(b)])
                    }
                }
            }
        }
    }
}

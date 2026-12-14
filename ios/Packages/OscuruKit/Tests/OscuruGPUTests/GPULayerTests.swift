import Foundation
import Testing

@testable import OscuruGPU

/// The GPU layer itself: kernels, bindings, parameters, textures, copies and readback, run on
/// whatever graphics processor the machine has (Mesa's software Vulkan on Linux).
@Suite(.serialized)
struct GPULayerTests {
    let gpu: GPU

    init() throws {
        gpu = try GPU.shared()
    }

    @Test func opensADevice() {
        #expect(!gpu.name.isEmpty)
        #expect(["Metal", "Vulkan"].contains(gpu.backend))
        #expect(gpu.limits.maxTextureDimension2D >= 8192)
    }

    @Test func namedKernelsReuseOnlyTheSameVariantAndDevice() throws {
        let file = UUID().uuidString
        let source = "@compute @workgroup_size(1) fn main() {}"
        var loads = 0
        func variant(_ device: GPU, _ first: PixelFormat?, _ second: PixelFormat?) throws -> Kernel {
            try device.rawKernel(file, entry: "main", format: first, second: second) {
                loads += 1
                return (source, file)
            }
        }
        let first = try variant(gpu, .rg32Float, .rgba16Float)
        let again = try variant(gpu, .rg32Float, .rgba16Float)
        #expect(first.pipeline === again.pipeline)
        #expect(loads == 1)
        let changed = try variant(gpu, .rgba32Float, .rgba16Float)
        let omitted = try variant(gpu, .rg32Float, nil)
        let otherDevice = try GPU.open()
        let separate = try variant(otherDevice, .rg32Float, .rgba16Float)
        #expect(loads == 4)
        #expect(changed.pipeline !== first.pipeline)
        #expect(omitted.pipeline !== first.pipeline)
        #expect(separate.pipeline !== first.pipeline)
        #expect(throws: GPUError.self) {
            _ = try gpu.rawKernel(file, entry: "main", format: nil, second: nil) { throw GPUError.invalid("failed to load") }
        }
        _ = try variant(gpu, nil, nil)
        #expect(loads == 5)
    }

    @Test func invalidKernelsThrowInsteadOfCrashing() {
        #expect(throws: GPUError.self) {
            _ = try gpu.kernel("@compute @workgroup_size(8) fn main() { let x: f32 = undefined_thing; }")
        }
        // The device still works afterwards.
        #expect(gpu.lostReason == nil)
        #expect(throws: GPUError.self) { _ = try gpu.kernel("fn helper() {}", entry: "main") }
    }

    @Test func readsTheWorkgroupSize() throws {
        let source = """
            @compute @workgroup_size(4, 2) fn first() {}
            @compute @workgroup_size( 16 ,16 ) fn second() {}
            """
        #expect(try KernelLibrary.workgroupSize(of: "first", in: source) == (4, 2, 1))
        #expect(try KernelLibrary.workgroupSize(of: "second", in: source) == (16, 16, 1))
    }

    @Test func includesSharedWGSLOnce() throws {
        let resolved = try KernelLibrary.resolveIncludes("//! include \"common\"\r\n//! include \"common\"\nfn x() {}")
        #expect(resolved.components(separatedBy: "fn in_rect(").count == 2)
        #expect(resolved.hasSuffix("fn x() {}"))
    }

    /// Each pixel of a rectangle written with values from its parameters, in every writable format.
    @Test(arguments: [PixelFormat.rgba16Float, .rgba32Float, .rgba8Unorm])
    func writesARectangleFromParameters(format: PixelFormat) throws {
        let storage = format == .rgba8Unorm ? "rgba8unorm" : format == .rgba16Float ? "rgba16float" : "rgba32float"
        let kernel = try gpu.kernel(
            """
            //! include "common"
            struct Params { rect: vec4i, scale: f32, offset: f32, color: vec4f }
            @group(0) @binding(0) var<uniform> p: Params;
            @group(0) @binding(1) var out: texture_storage_2d<\(storage), write>;
            @compute @workgroup_size(8, 8) fn main(@builtin(global_invocation_id) id: vec3u) {
                if (!in_rect(id.xy, p.rect)) { return; }
                let q = rect_pixel(id.xy, p.rect);
                textureStore(out, q, vec4f(f32(q.x) * p.scale + p.offset, f32(q.y) * p.scale, p.color.b, p.color.a));
            }
            """, label: "pattern-\(storage)")
        let texture = try gpu.texture(width: 37, height: 21, format: format)
        let rect = PixelRect(x: 3, y: 5, width: 30, height: 13)
        var params = Params()
        params.rect(rect)
        params.float(0.01)
        params.float(0.125)
        params.vec4(0, 0, 0.5, 1)
        var readback: Readback?
        try gpu.run("pattern") { commands in
            commands.dispatch(kernel, over: rect, [.params(params), .storage(texture)])
            readback = commands.read(texture, rect)
        }
        let pixels = try #require(readback).floats
        #expect(pixels.count == rect.width * rect.height * 4)
        let tolerance: Float = format == .rgba8Unorm ? 0.5 / 255 + 1e-6 : format == .rgba16Float ? 1e-3 : 1e-6
        for y in 0..<rect.height {
            for x in 0..<rect.width {
                let index = (y * rect.width + x) * 4
                let px = Float(rect.x + x)
                let py = Float(rect.y + y)
                #expect(abs(pixels[index] - (px * 0.01 + 0.125)) <= tolerance)
                #expect(abs(pixels[index + 1] - py * 0.01) <= tolerance)
                #expect(abs(pixels[index + 2] - 0.5) <= tolerance)
                #expect(abs(pixels[index + 3] - 1) <= tolerance)
            }
        }
    }

    /// Parameters land where WGSL expects them: scalars, vec2, vec4 and a padded mat3x3.
    @Test func laysOutParametersAsWGSLDoes() throws {
        let kernel = try gpu.kernel(
            """
            struct Params { a: f32, b: i32, c: vec2f, d: vec4f, m: mat3x3<f32>, e: u32 }
            @group(0) @binding(0) var<uniform> p: Params;
            @group(0) @binding(1) var<storage, read_write> out: array<f32>;
            @compute @workgroup_size(1) fn main() {
                out[0] = p.a; out[1] = f32(p.b); out[2] = p.c.x; out[3] = p.c.y;
                out[4] = p.d.x; out[5] = p.d.w;
                let v = p.m * vec3f(1.0, 2.0, 3.0);
                out[6] = v.x; out[7] = v.y; out[8] = v.z; out[9] = f32(p.e);
            }
            """)
        var params = Params()
        params.float(1.5)
        params.int(-7)
        params.vec2(2, 3)
        params.vec4(4, 0, 0, 5)
        params.mat3([1, 0, 0, 0, 2, 0, 1, 1, 1])
        params.uint(9)
        let buffer = try gpu.buffer(bytes: 10 * 4)
        let staging = try gpu.texture(width: 1, height: 1, format: .r32Float)
        _ = staging
        try gpu.run { commands in
            commands.dispatch(kernel, width: 1, [.params(params), .buffer(buffer)])
        }
        let values = try read(buffer, count: 10)
        // The matrix is row-major in Swift: rows (1,0,0), (0,2,0), (1,1,1) times (1,2,3).
        #expect(values == [1.5, -7, 2, 3, 4, 5, 1, 4, 6, 9])
    }

    /// A rectangle copied between textures, and a sub-rectangle read back.
    @Test func copiesAndReadsRegions() throws {
        let source = try gpu.texture(width: 8, height: 8, format: .rgba32Float)
        var values: [Float] = []
        for index in 0..<64 { values += [Float(index), 0, 0, 1] }
        try values.withUnsafeBytes { try gpu.write($0, rowBytes: 8 * 16, to: source) }
        let destination = try gpu.texture(width: 4, height: 4, format: .rgba32Float)
        var readback: Readback?
        try gpu.run { commands in
            commands.copy(source, PixelRect(x: 2, y: 3, width: 4, height: 4), to: destination)
            readback = commands.read(destination, PixelRect(x: 1, y: 1, width: 2, height: 2))
        }
        let reds = try #require(readback).floats.enumerated().filter { $0.offset % 4 == 0 }.map(\.element)
        // Destination (1,1) is source (3,4) = 35; (2,1) = 36; (1,2) = 43; (2,2) = 44.
        #expect(reds == [35, 36, 43, 44])
    }

    /// Pictures come back the same from kept buffers as from new ones: 8-bit pictures whole, in
    /// regions and one pixel, with other formats in the same run, run after run.
    @Test func readsBackRegionsRunAfterRun() throws {
        let (width, height) = (37, 23)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for index in bytes.indices { bytes[index] = UInt8((index * 7919 + index / 5) % 251) }
        let picture = try gpu.texture(width: width, height: height, format: .rgba8Unorm)
        try bytes.withUnsafeBytes { try gpu.write($0, rowBytes: width * 4, to: picture) }
        let floats = try gpu.texture(width: 5, height: 3, format: .rgba16Float)
        let halves = (0..<60).map { Half.bits(Float($0) / 8) }
        try halves.withUnsafeBytes { try gpu.write($0, rowBytes: 5 * 8, to: floats) }
        func expected(_ rect: PixelRect) -> [UInt8] {
            (rect.y..<rect.y + rect.height).flatMap { y in bytes[(y * width + rect.x) * 4..<(y * width + rect.x + rect.width) * 4] }
        }
        let regions = [
            PixelRect(x: 0, y: 0, width: width, height: height), PixelRect(x: 5, y: 3, width: 17, height: 11), PixelRect(x: 36, y: 22, width: 1, height: 1),
        ]
        for _ in 0..<3 {
            var readbacks: [Readback] = []
            var floatsBack: Readback?
            try gpu.run { commands in
                readbacks = regions.map { commands.read(picture, $0) }
                floatsBack = commands.read(floats)
            }
            for (region, readback) in zip(regions, readbacks) {
                #expect([UInt8](readback.data) == expected(region), "\(region)")
            }
            #expect(try #require(floatsBack).floats.map { $0 * 8 } == (0..<60).map(Float.init))
        }
    }

    /// The buffers pictures come back in are kept for the runs after, and let go of with the rest
    /// of what is kept.
    @Test func keepsTheBuffersPicturesComeBackIn() throws {
        let gpu = try GPU.open()
        let picture = try gpu.texture(width: 16, height: 8, format: .rgba8Unorm)
        let floats = try gpu.texture(width: 4, height: 4, format: .rgba32Float)
        func readBoth() throws {
            try gpu.run { commands in
                _ = commands.read(picture)
                _ = commands.read(floats)
            }
        }
        #expect(gpu.readables.count == 0)
        try readBoth()
        #expect(gpu.readables.count == 2)
        // Taken again, not made: still two.
        try readBoth()
        #expect(gpu.readables.count == 2)
        gpu.letGo()
        #expect(gpu.readables.count == 0 && gpu.readables.bytes == 0)
    }

    /// Exercise count and bytes independently of expiry. Allocating a GPU buffer
    /// can take longer than the short lifetime used by the expiry test.
    @Test func keptBuffersStayWithinBounds() throws {
        let readables = ReadableBuffers(most: 2, budget: 4096, keptFor: .infinity)
        func buffer(_ bytes: Int) throws -> Buffer { try gpu.buffer(bytes: bytes) }
        let first = try buffer(1024)
        let second = try buffer(1024)
        readables.give(first)
        readables.give(second)
        readables.give(try buffer(512))
        #expect(readables.count == 2)
        #expect(readables.take(bytes: 1024) === second, "the longest unused went first")
        #expect(readables.take(bytes: 1024) == nil)
        readables.give(try buffer(4000))
        #expect(readables.count == 1 && readables.bytes == 4000, "the budget let the smaller one go")
        // Only one at most twice the size asked for fits.
        #expect(readables.take(bytes: 1000) == nil)
        #expect(readables.take(bytes: 2500)?.size == 4000)
    }

    @Test func unusedReadbackBuffersExpire() throws {
        let readables = ReadableBuffers(keptFor: 0.2)
        readables.give(try gpu.buffer(bytes: 512))
        Thread.sleep(forTimeInterval: 0.3)
        #expect(readables.take(bytes: 512) == nil, "unused too long")
        #expect(readables.count == 0)
    }

    /// A 3D table written from floats, red fastest, reads back by (r, g, b) index.
    @Test func writesThreeDimensionalTables() throws {
        let size = 5
        var table: [Float] = []
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size { table += [Float(r), Float(g) * 10, Float(b) * 100, 1] }
            }
        }
        let cube = try gpu.texture3D(size: size)
        try gpu.write(table: table, to: cube)
        let kernel = try gpu.kernel(
            """
            @group(0) @binding(0) var cube: texture_3d<f32>;
            @group(0) @binding(1) var<storage, read_write> out: array<f32>;
            @compute @workgroup_size(1) fn main() {
                let v = textureLoad(cube, vec3i(1, 2, 3), 0);
                out[0] = v.r; out[1] = v.g; out[2] = v.b;
            }
            """)
        let buffer = try gpu.buffer(bytes: 12)
        try gpu.run { commands in commands.dispatch(kernel, width: 1, [.texture(cube), .buffer(buffer)]) }
        #expect(try read(buffer, count: 3) == [1, 20, 300])
    }

    @Test func roundsHalfFloats() {
        for value: Float in [0, 1, -2.5, 0.1, 65504, 6.1e-5, 1e-7, 3.14159] {
            let back = Half.float(Half.bits(value))
            #expect(abs(back - value) <= max(abs(value) * 0.001, 6e-8), "\(value) → \(back)")
        }
        #expect(Half.float(Half.bits(1e6)) == .infinity)
    }

    /// Reads a storage buffer back through a texture-free kernel copy.
    private func read(_ buffer: Buffer, count: Int) throws -> [Float] {
        let width = count
        let texture = try gpu.texture(width: width, height: 1, format: .r32Float)
        let copy = try gpu.kernel(
            """
            @group(0) @binding(0) var<storage, read> data: array<f32>;
            @group(0) @binding(1) var out: texture_storage_2d<r32float, write>;
            @compute @workgroup_size(64) fn main(@builtin(global_invocation_id) id: vec3u) {
                if (id.x >= arrayLength(&data) || id.x >= textureDimensions(out).x) { return; }
                textureStore(out, vec2i(i32(id.x), 0), vec4f(data[id.x], 0.0, 0.0, 1.0));
            }
            """, label: "buffer-to-texture")
        var readback: Readback?
        try gpu.run { commands in
            commands.dispatch(copy, width: width, [.buffer(buffer), .storage(texture)])
            readback = commands.read(texture)
        }
        return try #require(readback).floats
    }
}

import Foundation
import Testing

@testable import OscuruGPU

/// Compiled pipelines kept in a file between devices (as between launches), where the wgpu-native
/// build has pipeline caches (Oscuru's own build for Android; the official builds skip this).
@Suite(.serialized)
struct PipelineCacheTests {
    @Test(.enabled(if: GPU.canKeepPipelines)) func keepsTheRenderersKernelForTheNextDevice() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pipeline-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        GPU.pipelineCacheFile = folder.appending(path: "cache.bin")
        defer { GPU.pipelineCacheFile = nil }

        func compile() throws -> Double {
            let gpu = try GPU.open()
            let started = DispatchTime.now().uptimeNanoseconds
            _ = try gpu.kernel(file: "render", entry: "run", constants: ["FORMAT": PixelFormat.rgba32Float.wgsl])
            let spent = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
            gpu.savePipelineCacheNow()
            return spent
        }
        let cold = try compile()
        let kept = try Data(contentsOf: GPU.pipelineCacheFile!)
        #expect(kept.count > 0)
        let warm = try compile()
        // How much faster depends on the driver: Mesa's software Vulkan keeps almost nothing.
        print("Pipeline cache: render.run cold \(cold) s, from the kept file \(warm) s, \(kept.count) bytes")
    }
}

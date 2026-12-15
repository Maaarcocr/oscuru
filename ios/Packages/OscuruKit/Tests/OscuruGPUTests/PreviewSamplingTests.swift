import Foundation
import Testing

@testable import OscuruCore
@testable import OscuruGPU

@Suite(.serialized)
struct PreviewSamplingTests {
    typealias Sampling = ReferenceRenderer.PreviewSampling
    let identity = RenderPlan.Geometry(outputAspect: 4.0 / 3, homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])

    @Test func phasesAndConstantLight() throws {
        for r in stride(from: 1.0, through: 2, by: 0.125) {
            for t in stride(from: 0.0, through: 1, by: 0.03125) {
                let w = Sampling.weights(t, r)
                let moment = w.enumerated().reduce(0.0) { $0 + Double($1.offset - 1) * $1.element }
                #expect(abs(w.reduce(0, +) - 1) < 1e-12)
                #expect(abs(moment - t) < 1e-12)
                var spread = 0.0
                for i in 0..<4 {
                    let offset = Double(i - 1) - t
                    spread += offset * offset * w[i]
                }
                #expect(abs(spread - (r * r - 1) / 16) < 1e-12)
            }
        }
        let p = try #require(Sampling(identity, sourceWidth: 120, sourceHeight: 90, width: 64, height: 48, k: 1, exposure: 0))
        let flat = ReferenceImage(width: 3, height: 2) { _, _ in [-0.125, 0, 2] }
        for u in [-10.0, 0.375, 4] {
            let z = ReferenceRenderer.catmullRom(flat, u, u, sampling: p)
            #expect(abs(z[0] + 0.125) < 1e-12)
            #expect(abs(z[1]) < 1e-12)
            #expect(abs(z[2] - 2.0) < 1e-12)
        }
    }

    @Test func nativeZoomAndCrop() {
        let zoom = RenderPlan.Geometry(outputAspect: 4.0 / 3, homography: [0.5, 0, 0.2, 0, 0.5, 0.3, 0, 0, 1])
        #expect(Sampling(identity, sourceWidth: 400, sourceHeight: 300, width: 400, height: 300, k: 1, exposure: 0) == nil)
        #expect(Sampling(zoom, sourceWidth: 400, sourceHeight: 300, width: 240, height: 180, k: 1, exposure: 0) == nil)
        #expect(Sampling(zoom, sourceWidth: 400, sourceHeight: 300, width: 128, height: 96, k: 1, exposure: 0) != nil)
    }

    @Test func metersAndOutputAlpha() throws {
        let gpu = try GPU.shared(), source = chart(width: 192, height: 144)
        let renderer = try Renderer(gpu: gpu)
        var tone = RenderPlan.AdaptiveTone(amounts: .init(highlights: -0.68, shadows: 0.35))
        tone.shadowExposureEV = 1.25
        var profile = RenderPlan.Profile(shadowTint: 0.2)
        profile.blackFloorWeight = 1
        for shared in [false, true] {
            let curve = RenderPlan.Table(encoding: .sRGB, values: [0, 0.35, 1])
            let levels = RenderPlan.Levels(whites: -8, blacks: -10, contrast: 0)
            var p = plan([.exposure(.init(gain: 1.7)), .profile(profile), .adaptiveTone(tone),
                          .toneCurve(.init(curve: curve, levels: shared ? levels : nil))], proxyEdge: 80)
            for active in [false, true] {
                p.previewExposure = active ? 1.25 : nil
                let sampling = Sampling(p, geometry: identity, sourceWidth: 192, sourceHeight: 144,
                                        width: 112, height: 84, k: 1)
                #expect((sampling?.meter == true) == active)
                let d = try compare(renderer, p, developed: source, width: 112, height: 84)
                #expect(d.meetsSpatial, "\(d)")
                let t = try renderer.render(p, source: ImageSource(source), width: 112, height: 84, output: .linear)
                var readback: Readback?
                try gpu.run("preview alpha") { readback = $0.read(t) }
                let rgba = try #require(readback).floats
                #expect(stride(from: 3, to: rgba.count, by: 4).allSatisfy { rgba[$0] == 1 })
            }
        }
    }

    @Test func rotatedTileUsesItsFullFrameFootprint() throws {
        let gpu = try GPU.shared(), source = chart(width: 284, height: 206)
        let renderer = try Renderer(gpu: gpu)
        let g = RenderPlan.Geometry(outputAspect: 4.0 / 3, homography: [-0.92, 0.06, 0.93, 0.08, 0.92, 0, 0, 0, 1])
        var p = plan([.geometry(g)], proxyEdge: 32)
        p.previewExposure = 0
        let frame = try FrameRender(renderer: renderer, plan: p, source: ImageSource(source), width: 140, height: 105, output: .linear)
        let whole = try rgb(of: try frame.render(frame.bounds), gpu: gpu)
        for rect in [PixelRect(x: 0, y: 1, width: 71, height: 47), PixelRect(x: 113, y: 89, width: 27, height: 16)] {
            let region = try rgb(of: try frame.render(rect), gpu: gpu)
            for y in 0..<rect.height {
                let start = ((y + rect.y) * 140 + rect.x) * 3
                let j = y * rect.width * 3
                #expect(whole[start..<(start + rect.width * 3)].elementsEqual(region[j..<(j + rect.width * 3)]))
            }
        }
    }
}

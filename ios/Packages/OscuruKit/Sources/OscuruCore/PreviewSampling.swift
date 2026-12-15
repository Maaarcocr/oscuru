import Foundation

extension ReferenceRenderer {
    package struct PreviewSampling {
        package var radius: SIMD2<Double>
        package var knee: Double
        package var meter = false

        /// The detail tier alone owns the footprint. A native render must also retain
        /// its original first pass, even when that pass happens to be preview sized.
        package init?(_ plan: RenderPlan, geometry: RenderPlan.Geometry, sourceWidth: Int,
                      sourceHeight: Int, width: Int, height: Int, k: Int) {
            guard let ev = plan.previewExposure, plan.areas.isEmpty else { return nil }
            self.init(geometry, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                      width: width, height: height, k: k, exposure: ev)
            guard max(width, height) <= 2 * plan.proxyEdge else { return }
            // A shared framed picture cannot use a local exposure before its masks exist.
            for stage in plan.stages {
                switch stage {
                case .geometry, .profile: break
                case .exposure(let e): if !e.local.isEmpty { return }
                case .adaptiveTone(let t):
                    meter = t.amounts.highlights != 0 || t.amounts.shadows != 0
                    return
                default: return
                }
            }
        }

        package init?(_ geometry: RenderPlan.Geometry, sourceWidth: Int, sourceHeight: Int,
                      width: Int, height: Int, k: Int, exposure: Double) {
            guard exposure.isFinite, k > 0, width > 0, height > 0 else { return nil }
            var g = geometry
            g.lens = nil
            func at(_ u: Double, _ v: Double) -> SIMD2<Double> {
                let (x, y) = ReferenceRenderer.place(g, u, v, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
                return SIMD2(x * Double(sourceWidth), y * Double(sourceHeight))
            }
            let p = at(0.5, 0.5)
            let dx = at(0.5 + 1 / Double(width), 0.5) - p
            let dy = at(0.5, 0.5 + 1 / Double(height)) - p
            let x = hypot(dx.x, dy.x) / Double(k)
            let y = hypot(dx.y, dy.y) / Double(k)
            guard x.isFinite, y.isFinite, max(x, y) > 1.000001 else { return nil }
            radius = SIMD2(min(2, max(1, x)), min(2, max(1, y)))
            knee = exp2(-5 - max(0, exposure))
            guard Float(knee).isNormal else { return nil }
        }

        /// Widen each axis without moving the centre or adding texture reads.
        /// Add a zero-sum second difference on each side of the fractional centre.
        /// The moment added is 3/4 of the variance of a box wider by this factor.
        static func weights(_ t: Double, _ r: Double) -> [Double] {
            let w = ReferenceRenderer.cubicWeights(t)
            let a = (r * r - 1) / 32
            return [w[0] + a * (1 - t), w[1] + a * (3 * t - 2),
                    w[2] + a * (1 - 3 * t), w[3] + a * t]
        }

        /// Average in both scene light and a quadratic toe. Inverting the latter
        /// keeps isolated points of light visible in very dark reductions.
        func combine(_ linear: [Double], toe: [Double], original: [Double]) -> [Double] {
            let amount = max(radius.x, radius.y) - 1
            var lifted = linear
            for c in 0..<3 {
                let m = max(0, toe[c])
                let raised = (m + sqrt(m * (m + 4 * knee))) / 2
                lifted[c] += amount * max(0, raised - max(linear[c], 0))
            }
            let level = max(ReferenceRenderer.prophotoLuminance(lifted), ReferenceRenderer.prophotoLuminance(original))
            let fade = ColorPipeline.smoothstep(0.5 * knee, 4 * knee, level)
            return (0..<3).map { lifted[$0] * (1 - fade) + original[$0] * fade }
        }
    }
}

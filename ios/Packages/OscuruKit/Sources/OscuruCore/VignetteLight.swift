import Foundation

extension RenderPlan.Vignette {
    /// The bright edge in a RAW is a blend toward a neutral in the camera's
    /// scene light. The last channel to saturate sets that neutral.
    package struct Light: Codable, Equatable, Sendable {
        package let white: Double
        let roundness: Double

        static func resolve(facts: RawFacts?, raw: RenderPlan.RawDevelopment, exposure: Double, roundness: Double) -> Self? {
            guard let facts, let color = facts.cameraColor, let transform = try? color.transform(raw),
                  let weakest = transform.cameraWhite.min(), weakest > 0 else { return nil }
            let white = exp2(facts.baselineExposure + exposure) / weakest
            guard Float(white).isNormal else { return nil }
            return Self(white: white, roundness: roundness)
        }

        /// The axis scales remove the straight part of each side for a rectangular
        /// vignette. Positive roundness takes the ellipse toward a circle in pixels.
        package func axes(width: Int, height: Int) -> SIMD3<Double> {
            let w = Double(width), h = Double(height)
            let span = max(w, h) * (1 + 0.9 * min(0, roundness))
            let aspect = pow(w / h, 2 * max(0, roundness))
            return SIMD3(max(1, w / span), max(1, h / span), aspect / (1 + aspect))
        }

        /// Inverse measurements on neutral ramps give a midpoint in radius,
        /// a rational shift of squared distance and a symmetric power on either side.
        static func falloff(amount: Double, midpoint: Double, feather: Double) -> RenderPlan.Table {
            let u = midpoint - 0.5
            let radius = sqrt(0.5) + (0.967 - sqrt(0.5)) * (1.75 + 0.5 * u) * u
            let centre = radius * radius
            let slope = 4 * (2 + feather) / (1 + 11 * feather)
            let strength = FittedModel.srgbDecode(amount)
            return RenderPlan.table(.linear(min: 0, max: 1), count: 4097) { d in
                let t = d * (1 - centre) / (centre + (1 - 2 * centre) * d)
                let v = t < 0.5 ? t : 1 - t
                let side = 0.5 * pow(max(0, 2 * v), slope * slope)
                return strength * FittedModel.srgbDecode(t < 0.5 ? side : 1 - side)
            }
        }
    }
}

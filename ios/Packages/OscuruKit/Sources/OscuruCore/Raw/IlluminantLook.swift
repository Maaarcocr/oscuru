import Foundation

extension FittedModel {
    /// A second illuminant for the Apple RAW colour look. Interpolate in reciprocal
    /// temperature, on the same grid as the daylight fit. Blending the coefficients
    /// once per plan leaves the per-pixel work unchanged.
    static func tungstenWeight(make: String, kelvin: Double, strength: Double) -> Double {
        guard strength > 0, make.trimmingCharacters(in: .whitespaces).lowercased() == "apple",
              kelvin > 0, kelvin < 3600 else { return 0 }
        return min(strength, 1) * min(1, (3600 / kelvin - 1) / (3600.0 / 2856 - 1))
    }

    static func colorLook(make: String, kelvin: Double, strength: Double = 1) -> FittedModelParameters.ProfileMap {
        colorLook(tungstenWeight: tungstenWeight(make: make, kelvin: kelvin, strength: strength))
    }

    static func colorLook(tungstenWeight weight: Double) -> FittedModelParameters.ProfileMap {
        let daylight = FittedModelParameters.fitted.profile.colorLook
        guard weight > 0 else { return daylight }
        let warm = tungsten
        guard daylight.hueNodes == warm.hueNodes, daylight.satNodes == warm.satNodes,
              daylight.curve.count == warm.curve.count else { return daylight }
        if weight == 1 { return warm }
        func blend(_ a: [Double], _ b: [Double]) -> [Double] {
            zip(a, b).map { $0 + weight * ($1 - $0) }
        }
        var look = daylight
        look.map = zip(daylight.map, warm.map).map(blend)
        look.curve = blend(daylight.curve, warm.curve)
        return look
    }

    /// Fitted from warm-light DNG charts and low-light captures rendered in
    /// Lightroom Classic. Rows are hue shift, log saturation gain and log value gain.
    /// The curve uses the fitted profile's scene-light knots after make exposure.
    private static let tungsten = FittedModelParameters.ProfileMap(
        hueNodes: 12, satNodes: 4,
        map: [
            [
                7.490786, 7.246481, 8.632166, 3.118755, 3.397705, 1.888629, -0.877899, -5.329877,
                -1.173517, -1.893092, -2.177667, -2.13057, -3.578774, -4.958228, -3.761259, 0.081102,
                -3.529126, -3.483411, -4.143777, -2.386637, -0.794708, 1.222247, -0.527053, -2.195403,
                1.761928, 4.112014, 4.116826, 2.02484, 1.356509, 2.611645, 6.041974, 3.370686,
                0.893486, 1.69963, 2.138677, -1.518952, 1.364256, -0.522218, -3.201192, -5.288342,
                2.223111, -1.273946, -2.478492, -2.363939, 5.31242, 2.685869, 2.939644, 6.035595,
            ],
            [
                -0.008896, -0.082129, 0.034616, 0.022535, 0.11876, 0.052369, 0.005486, -0.051849,
                0.122877, 0.090558, -0.073892, -0.116678, 0.05094, 0.06844, 0.06972, -0.104658,
                -0.039617, -0.055853, -0.030146, -0.077841, -0.102522, -0.136764, -0.131397, -0.09827,
                -0.096246, -0.098657, -0.098574, -0.078555, -0.070385, -0.065276, 0.023671, -0.015805,
                -0.00859, 0.058235, 0.059997, 0.006808, -0.051567, -0.032649, 0.012656, -0.012717,
                -0.101364, -0.125586, -0.042529, -0.089752, -0.086152, -0.12953, -0.053903, -0.036295,
            ],
            [
                0, -0.039412, -0.175659, -0.188308, 0, 0.043016, -0.002481, -0.066856,
                0, 0.066008, 0.137124, 0.058325, 0, 0.077285, 0.025921, 0.041978,
                0, 0.081535, 0.040753, 0.017203, 0, 0.035573, 0.016484, -0.029278,
                0, 0.031508, 0.010589, -0.040053, 0, -0.028823, 0.033521, -0.045168,
                0, -0.021124, -0.056731, -0.08049, 0, 0.020032, -0.08957, -0.132277,
                0, -0.024805, -0.13618, -0.222846, 0, -0.028255, -0.157902, -0.256598,
            ],
        ],
        curve: [
            0, 0.00051947, 0.00095992, 0.00143647, 0.00205705, 0.00292201, 0.00408502, 0.00598073,
            0.00970747, 0.01624192, 0.02629795, 0.04273693, 0.06706625, 0.1008229, 0.14884006, 0.21476518,
            0.30577442, 0.40919743, 0.52678383, 0.64783779, 0.77070996, 0.87113068, 0.94399601, 0.97880817,
            0.9924401, 1.00920432, 1.03304907, 1.10178564, 1.18,
        ])
}

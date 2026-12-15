import Foundation

extension RenderPlan {
    /// A processed photo already has its tone curve baked in. Estimate the
    /// light before that curve, adjust the primaries and exposure, then
    /// return to the original display scale. A RAW already supplies light.
    package struct RenderedExposure: Codable, Equatable, Sendable {
        package let calibration: [Double]?
        package let positive: Table?
        package let display: Table

        init?(_ develop: Develop, ev: Double) {
            let hue = SIMD3(develop["RedHue"], develop["GreenHue"], develop["BlueHue"])
            let saturation = SIMD3(develop["RedSaturation"], develop["GreenSaturation"], develop["BlueSaturation"])
            calibration = Self.primaries(hue: hue, saturation: saturation)
            guard calibration != nil || ev != 0 else { return nil }

            // Positive exposure rolls off the extreme channels directly.
            // Negative exposure and the display curve use the same pair of
            // interior points, so they can be tabulated together.
            let response = Response(ev)
            positive = ev > 0 ? RenderPlan.table(.sRGB) { response.apply($0) } : nil
            display = ev < 0 ? RenderPlan.table(.sRGB) { Self.toDisplay.evaluate(response.apply($0)) } : Self.toDisplay
        }

        /// The two neighbours of each primary move with opposite weights for hue
        /// and equal weights for saturation. Lightroom ramps give 0.33 and 0.40
        /// of the channel difference at full strength. Resolve the three hues
        /// together, then use their result for all three saturation changes.
        /// Greys stay neutral. Use the result only in the forward direction.
        /// Three negative saturation edits together can cancel or reverse chroma.
        private static func primaries(hue: SIMD3<Double>, saturation: SIMD3<Double>) -> [Double]? {
            guard hue != .zero || saturation != .zero else { return nil }
            func adjust(_ input: [Double], by values: SIMD3<Double>, next: Double, previous: Double) -> [Double] {
                var result = input
                for i in 0..<3 where values[i] != 0 {
                    for step in 1...2 {
                        let j = (i + step) % 3
                        let weight = (step == 1 ? next : previous) * values[i] / 100
                        for c in 0..<3 {
                            result[j * 3 + c] += weight * (input[i * 3 + c] - input[j * 3 + c])
                        }
                    }
                }
                return result
            }
            let shifted = adjust(Matrix3.identity.m, by: hue, next: 0.33, previous: -0.33)
            return adjust(shifted, by: saturation, next: -0.40, previous: -0.40)
        }

        /// Colour ramps with equal extremes and different middle channels
        /// follow different parts of the curve. Evaluate at two interior
        /// points, extend the line to the endpoints and clip those before
        /// restoring the hue. Tied channels give the ordinary RGB tone rule.
        private func curve(_ rgb: [Double], through table: Table) -> [Double] {
            let lo = rgb.min()!, hi = rgb.max()!
            if hi == lo { return [Double](repeating: table.evaluate(lo), count: 3) }
            let h = rgb.map { ($0 - lo) / (hi - lo) }
            let f = h.reduce(0, +) - 1
            let s = 0.5 * f * (1 - f)
            let a = s * (1 - f), b = s * f
            let left = table.evaluate(lo + (hi - lo) * a)
            let right = table.evaluate(hi - (hi - lo) * b)
            let slope = (right - left) / (1 - s)
            let low = Swift.max(0, left - a * slope)
            let high = Swift.min(1, right + b * slope)
            return h.map { low + (high - low) * $0 }
        }

        func apply(_ rgb: [Double]) -> [Double] {
            var light = curve(rgb, through: Self.toScene)
            if let calibration {
                let p = Matrix3(calibration) * SIMD3(light[0], light[1], light[2])
                light = (0..<3).map { Swift.min(1, Swift.max(0, p[$0])) }
            }
            if let positive { light = ReferenceRenderer.rgbTone(light, positive.evaluate) }
            return curve(light, through: display)
        }

        /// One step is linear up to a half in gamma 2.2, then a cubic
        /// joining that line to white at the measured endpoint slope.
        private struct Shoulder {
            let gain, span, quadratic, cubic: Double

            init(_ stops: Double) {
                gain = exp2(stops / 2.2)
                span = gain - 0.5
                let slope = Swift.max(0.1, 1 / (1 + 12 * (gain - 1)))
                let a = 1 - gain
                let b = (gain - slope) * (1 - 0.5 / gain)
                quadratic = 3 * a + b
                cubic = -2 * a - b
            }

            func lift(_ x: Double) -> Double {
                let y = gain * x
                let u = Swift.max(0, (y - 0.5) / span)
                return y + u * u * (quadratic + u * cubic)
            }

            func lower(_ y: Double) -> Double {
                if y <= 0.5 { return y / gain }
                // Invert the monotone cubic on its own unit interval.
                let z = y - 0.5
                var u = 2 * z
                for _ in 0..<8 {
                    let error = ((cubic * u + quadratic) * u + span) * u - z
                    let slope = (3 * cubic * u + 2 * quadratic) * u + span
                    u = Swift.max(0, Swift.min(1, u - error / slope))
                }
                return (0.5 + span * u) / gain
            }
        }

        private enum Response {
            case raise([Shoulder])
            case lower(Double, Shoulder)

            init(_ ev: Double) {
                if ev < 0 {
                    let t = Swift.min(-ev, 1)
                    self = .lower(exp2((ev + t) / 2.2), Shoulder(t))
                } else {
                    var steps: [Shoulder] = []
                    var remaining = ev
                    while remaining > 0 {
                        steps.append(Shoulder(Swift.min(remaining, 2)))
                        remaining -= 2
                    }
                    self = .raise(steps)
                }
            }

            func apply(_ value: Double) -> Double {
                var x = pow(value, 1 / 2.2)
                switch self {
                case .raise(let steps):
                    for step in steps { x = step.lift(x) }
                case .lower(let scale, let step):
                    x = step.lower(x * scale)
                }
                return pow(Swift.min(1, x), 2.2)
            }
        }

        // Fit from synthetic colour and neutral TIFF ramps exported by
        // Lightroom. Simultaneously solve the channel differences under
        // primary adjustments and the response at −1, −0.5, +1 and +2 EV.
        // Closer samples at either end resolve deep shadows and white.
        private static let knots = (0...256).map { i in
            let x = sin(Double(i) * .pi / 512)
            return x * x
        }
        private static let measured: [Double] = [
            0.0000000000, 0.0001500044, 0.0003288352, 0.0005375594, 0.0008099511, 0.0011792516, 0.0016683354,
            0.0022481629, 0.0029233854, 0.0037822368, 0.0047590804, 0.0057916161, 0.0068574212, 0.0079446622,
            0.0090407659, 0.0101476002, 0.0112500126, 0.0123610606, 0.0134786637, 0.0145977702, 0.0157243741,
            0.0168571436, 0.0180035021, 0.0191602677, 0.0203300642, 0.0215064638, 0.0227022160, 0.0239026869,
            0.0251271408, 0.0263622850, 0.0276122109, 0.0288835334, 0.0301731629, 0.0314818289, 0.0328130467,
            0.0341615652, 0.0355253118, 0.0369177638, 0.0383260763, 0.0397480995, 0.0411956760, 0.0426590319,
            0.0441362586, 0.0456335384, 0.0471488776, 0.0486811361, 0.0502276302, 0.0517932382, 0.0533722247,
            0.0549686654, 0.0565818049, 0.0582036290, 0.0598444175, 0.0614980322, 0.0631680629, 0.0648513885,
            0.0665448879, 0.0682559767, 0.0699756733, 0.0717111252, 0.0734581831, 0.0752138807, 0.0769833628,
            0.0787617351, 0.0805562590, 0.0823596821, 0.0841740519, 0.0859952324, 0.0878267220, 0.0896687182,
            0.0915238190, 0.0933855496, 0.0952504680, 0.0971304980, 0.0990152459, 0.1009112436, 0.1028100119,
            0.1047209540, 0.1066355968, 0.1085560829, 0.1104931666, 0.1124517346, 0.1144365744, 0.1164426138,
            0.1184771276, 0.1205329613, 0.1226173924, 0.1247240898, 0.1268595429, 0.1290206656, 0.1312076705,
            0.1334249867, 0.1356659747, 0.1379373600, 0.1402354251, 0.1425624675, 0.1449170016, 0.1473002740,
            0.1497137234, 0.1521570400, 0.1546299217, 0.1571351221, 0.1596676971, 0.1622347015, 0.1648346961,
            0.1674640915, 0.1701251565, 0.1728217943, 0.1755542601, 0.1783150392, 0.1811124116, 0.1839431124,
            0.1868110245, 0.1897152139, 0.1926545373, 0.1956305994, 0.1986419710, 0.2016942612, 0.2047825681,
            0.2079066638, 0.2110776846, 0.2142807295, 0.2175249747, 0.2208121583, 0.2241406996, 0.2275077343,
            0.2309188337, 0.2343743398, 0.2378751801, 0.2414159680, 0.2450006843, 0.2486362374, 0.2523145705,
            0.2560343256, 0.2598083821, 0.2636290858, 0.2674947996, 0.2714129502, 0.2753797917, 0.2793958631,
            0.2834673817, 0.2875826440, 0.2917495448, 0.2959703117, 0.3002444717, 0.3045661417, 0.3089440674,
            0.3133740813, 0.3178570027, 0.3223943321, 0.3269856926, 0.3316314640, 0.3363294430, 0.3410825034,
            0.3458920834, 0.3507548839, 0.3556733521, 0.3606504844, 0.3656804425, 0.3707673148, 0.3759096444,
            0.3811122157, 0.3863681420, 0.3916867766, 0.3970557890, 0.4024816036, 0.4079715834, 0.4135172584,
            0.4191184534, 0.4247776805, 0.4304971744, 0.4362743604, 0.4421056130, 0.4480004038, 0.4539537930,
            0.4599611710, 0.4660315744, 0.4721548053, 0.4783391133, 0.4845870808, 0.4908818541, 0.4972405758,
            0.5036578825, 0.5101357744, 0.5166627790, 0.5232551876, 0.5299009605, 0.5366062186, 0.5433677729,
            0.5501872047, 0.5570605651, 0.5639823893, 0.5709746818, 0.5780047808, 0.5851037495, 0.5922461080,
            0.5994507432, 0.6067022022, 0.6140005630, 0.6213554295, 0.6287640031, 0.6362136621, 0.6437171364,
            0.6512667013, 0.6588641336, 0.6665033577, 0.6741886799, 0.6819181700, 0.6896828225, 0.6974917535,
            0.7053367797, 0.7132117144, 0.7211256044, 0.7290719125, 0.7370457756, 0.7450448233, 0.7530598807,
            0.7611057055, 0.7691667835, 0.7772410116, 0.7853209000, 0.7934171691, 0.8015130953, 0.8096018006,
            0.8176804188, 0.8257495816, 0.8337828914, 0.8417988887, 0.8497810592, 0.8577266662, 0.8656164290,
            0.8734456446, 0.8812008463, 0.8888745367, 0.8964597614, 0.9039306017, 0.9112966570, 0.9185084348,
            0.9255573194, 0.9324469265, 0.9391436748, 0.9456227068, 0.9518661127, 0.9578510327, 0.9635589678,
            0.9689353588, 0.9739717404, 0.9786599133, 0.9829573344, 0.9868147227, 0.9902159535, 0.9931465512,
            0.9955805754, 0.9974955071, 0.9988751497, 0.9997110362, 1.0000000000,
        ]

        private static func responseTable(_ x: [Double], _ y: [Double]) -> Table {
            let curve = FittedModel.NaturalSpline(xs: x, ys: y)
            return RenderPlan.table(.sRGB) { curve($0) }
        }

        package static let toScene = responseTable(knots, measured)
        private static let toDisplay = responseTable(measured, knots)
    }
}

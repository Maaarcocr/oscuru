import Foundation

/// A measured correction to the guided Highlights and Shadows gain. The six global
/// controls determine a 22 × 7 matrix. Whole-frame statistics reduce it to seven
/// coefficients, once per frame. The GPU does the second step next to the histogram.
package struct ShadowResponse {
    package let rows: [SIMD8<Double>]
    package let taper: Double
    package let sharedScale: Double
    package let amplification: Double
    let exposure: Double
    let amount: Double

    package init?(_ tone: RenderPlan.AdaptiveTone) {
        guard let levels = tone.shadowLevels, let e = tone.shadowExposureEV, tone.amounts.shadows > 0 else { return nil }
        exposure = e
        amount = tone.amounts.shadows
        taper = tone.shadowTaper
        let h = tone.amounts.highlights, s = tone.amounts.shadows
        let x = min(0, h)
        sharedScale = Self.sharedScale(highlights: h, shadows: s)
        amplification = tone.shadowAmplification
        let whites = levels.whites / 100, blacks = levels.blacks / 100
        var rows = [SIMD8<Double>](repeating: .zero, count: 22)
        var start = 0
        func add(_ scale: Double, count: Int) {
            for i in 0..<count {
                for j in 0..<7 { rows[i][j] += scale * Self.fit[start + j] }
                start += 7
            }
        }
        add(x, count: 22)
        add(s, count: 22)
        add(0.23 * max(h, 0), count: 4)
        for value in [0.5 * e, levels.contrast / 100, whites, blacks] {
            add(0.16 * max(value, 0), count: 3)
            add(0.16 * min(value, 0), count: 3)
        }
        for cross in [x * s, 0.4 * e * x, 0.4 * e * s, 0.25 * blacks * whites,
                      0.42 * x * (1 + x), 0.42 * s * (1 - s)] {
            add(cross, count: 1)
        }
        precondition(start == Self.fit.count)
        self.rows = rows.map { $0 * tone.shadowCorrectionWeight }
    }

    /// The fit becomes unreliable when the capture needs several stops of
    /// amplification. Fade the correction while keeping the constraint on
    /// the combined Highlights and Shadows response.
    static func weight(baselineEV: Double) -> Double {
        baselineEV.isFinite ? 1 - ColorPipeline.smoothstep(1.5, 2.5, baselineEV) : 0
    }

    /// The bright and dark spans are the arithmetic and harmonic means relative
    /// to the key in stops. All inputs come from the same whole-frame proxy.
    func coefficients(key: Double, p90: Double, p99: Double, bright: Double, dark: Double, saturation: Double) -> SIMD8<Double> {
        let span = max(p90 - key, 0)
        let d = exposure - key, scale = max(1, span)
        let hi = min(6, max(0, bright)), lo = min(6, max(0, dark))
        func unit(_ value: Double, _ center: Double, _ scale: Double) -> Double {
            min(1, max(-1, (value - center) / scale))
        }
        let ramp = ColorPipeline.smoothstep
        let light: [Double] = [
            1, unit(d, 4, 3), unit(span, 2, 2), unit(hi, 1, 2), unit(lo, 1, 2),
            unit(p99 - p90, 1, 2), unit(p90 - exposure, -1.5, 2.5), unit(saturation, 0.35, 0.4), unit(exposure, 0, 2),
            ramp(-1.75, 0, p99) * ramp(0, 7.25, p99 - key), ramp(-1.5, 0.5, p90 - exposure),
            ramp(3.2, 5.5, p99 - key) * ramp(4.5, 7, d),
            ramp(0.4, 2, hi), ramp(0.6, 2, lo), ramp(2, 6, p99 - key),
            ramp(-2, 0.5, p90), ramp(0.5, 3, exposure - p99), ramp(3, 6, d),
            ramp(2, 4, hi) * ramp(4, 8, d), ramp(0, 2, lo) * ramp(3, 6, d),
            ramp(0.5, 2, span) * ramp(1, 3, exposure - p90), ramp(-0.2, 0.8, lo - 0.42 * scale * scale),
        ]
        var response = SIMD8<Double>.zero
        for i in rows.indices { response += light[i] * rows[i] }
        return response
    }

    /// The upper part of the lift falls away in low-contrast colour photos.
    /// Lowering Exposure already narrows this part of the shadow curve.
    static func taper(highlights: Double, shadows: Double, exposure: Double) -> Double {
        0.3 * ColorPipeline.smoothstep(0, 1, shadows - abs(highlights)) * ColorPipeline.smoothstep(-1, 0, exposure)
    }

    /// Each positive control also lifts the global part of the other's
    /// response. Interpolate the two halves in proportion to their amounts.
    /// The measured shared gain is in stops at 35 on both controls.
    static func sharedScale(highlights: Double, shadows: Double) -> Double {
        let smaller = min(highlights, shadows)
        guard smaller > 0 else { return 0 }
        return smaller * (1 + smaller / max(highlights, shadows)) / 0.7
    }

    /// The shared part is nearly uniform across the unclipped range. Estimate it
    /// once from the same meter as the rest of the curve. A compact midtone
    /// distribution with a dark tail and a dim scene with a bright tail can
    /// both have a large response. Saturated points alone are poor evidence.
    func sharedGain(key: Double, p90: Double, bright: Double, dark: Double, saturation: Double,
                    recovery: Double) -> Double {
        guard sharedScale > 0 else { return 0 }
        let ramp = ColorPipeline.smoothstep
        let depth = exposure - key
        let dim = ramp(2.5, 5.5, depth)
        let compact = (1 - ramp(0, 0.875, bright)) * ramp(0.1, 0.3, dark - 0.85 * bright)
        let flat = compact * ramp(1, 1.5, exposure - p90)
        let broad = dim * (1 - ramp(0.5, 0.82, saturation)) * ramp(1.5, 2.25, p90 - key) * ramp(0.5, 0.8, bright)
        let skew = min(0.75, 0.35 * max(0, bright - dark))
        let tail = 0.1875 * min(4, max(0, depth - 6.5))
        let base = 0.022 * dim + max(0.375 * flat, broad * (skew + tail))
        let lift = amount * (1 + 0.55 * amount * amount)
        let noisy = min(1, max(0, recovery) / max(0.001, lift))
        let under = ramp(0, 5, -exposure)
        let weight = max(noisy, compact * ramp(0, 1.5, exposure - p90))
        let normal = base + 0.12 * under * (1 + weight)
        let amplified = 0.8125 + 0.375 * under
        return sharedScale * (normal + (amplified - normal) * amplification)
    }

    /// Test the upper tenth of the scene before camera gain and Exposure.
    /// If even that is near the noise floor, the warm colour of the noise
    /// should not trigger a second drop across the whole picture.
    static func recordedLight(p90: Double, exposure: Double, baselineEV: Double) -> Double {
        ColorPipeline.smoothstep(-7, -6, p90 - exposure - baselineEV)
    }

    /// Both directions lose strength on an almost uniform, dark subject.
    static func flatWeight(spread: Double, headroom: Double) -> Double {
        ColorPipeline.smoothstep(3.75, 4.75, headroom) * (1 - ColorPipeline.smoothstep(0.25, 0.6, spread))
    }

    /// The positive response can reach the midtones when a dim scene has a
    /// fine dark tail. Count samples at least three stops below the key in all
    /// channels, then measure how much they differ from adjacent light. A solid
    /// dark area contributes to the count but gives little evidence of noise.
    static func darkResponse(_ image: ReferenceImage, key: Double, p90: Double, p99: Double,
                             spread: Double, exposure: Double, balance: Double) -> Double {
        guard balance > 0, image.width * image.height > 2 else { return 0 }
        let ramp = ColorPipeline.smoothstep
        // Reducing Exposure already moves a flat scene onto a narrower
        // knee. Do not remove the same lift from that response a second time.
        let flat = flatWeight(spread: spread, headroom: exposure - p90)
            * ramp(-1, 0, exposure) * ramp(0.375, 0.875, balance)
        let dim = ramp(0.40, 0.65, spread) * (1 - ramp(1.125, 1.625, spread))
        let quiet = ramp(0.5, 1.75, exposure - p90)
        guard dim * quiet > 0 else { return -0.875 * flat * balance }
        func peak(_ index: Int) -> Double {
            let at = 3 * index
            let value = max(image.pixels[at], image.pixels[at + 1], image.pixels[at + 2])
            return log2(max(0x1p-20, Double(value)))
        }
        let count = image.width * image.height
        var area = 0.0, difference = 0.0
        for i in 0..<count {
            let light = peak(i)
            let weight = min(1, key - 3 - light)
            guard weight > 0 else { continue }
            let x = i % image.width, y = i / image.width
            let left = max(0, x - 1), right = min(image.width - 1, x + 1)
            let top = max(0, y - 1) * image.width, bottom = min(image.height - 1, y + 1) * image.width
            func contrast(_ index: Int) -> Double {
                min(3.5, max(0, abs(light - peak(index)) - 0.5))
            }
            // Pair opposite corners so the response is unchanged by a quarter turn.
            let diagonal = contrast(top + left) + contrast(bottom + right)
            let opposite = contrast(top + right) + contrast(bottom + left)
            area += weight
            difference += 0.25 * weight * (diagonal + opposite)
        }
        area /= Double(count)
        difference /= Double(count)
        let noise = ramp(0.25, 0.75, difference / max(0.001, area))
        let sparse = ramp(1, 2.5, p99 - p90)
        let tail = ramp(0.004, 0.030 - 0.012 * sparse, area) * ramp(0.004, 0.022, difference)
        let amount = 0.875 + 0.75 * ramp(-4, -2.5, p90 - exposure)
        return (amount * tail * noise * dim * quiet - 0.875 * flat) * balance
    }

    /// Sample every eighth of a stop, starting at the log-light floor. Constrain
    /// the *combined* neutral curve. Constraining the correction alone can still
    /// reverse gradients when Highlights and Shadows overlap.
    func curve(_ response: SIMD8<Double>, key: Double, p90: Double, midH: Double, midS: Double,
               extra: Double = 0, recovery: Double = 0, p99: Double = 0,
               spread: Double = 0, dark: Double = 0, saturation: Double = 0,
               neutral: (Double, Double) -> Double) -> Curve {
        let ramp = ColorPipeline.smoothstep
        let weight = ramp(0, 0.5, amount)
        let shared = sharedGain(key: key, p90: p90, bright: spread, dark: dark,
                                saturation: saturation, recovery: recovery)
        // A bright upper tenth signals a backlit scene, where the normal
        // response must carry further up the scale to reach the subject.
        let falloff = taper * ramp(0.18, 0.32, saturation) * (1 - ramp(0.875, 1.5, spread))
            * ramp(1.25, 2.75, exposure - p90)
        // The frame recovery and the dark samples measure overlapping light.
        // Count only the part of the lift that recovery has not already supplied.
        let residual = max(0, extra - max(0, recovery))
        var original = [Double](), upper = [Double]()
        for i in 0...256 {
            let g = Double(i) * 0.125 - 20
            let x = g - key
            let rise = 0.5 * log1p(exp(min(14, max(-20, 2 * (x - 1.32)))))
            let fall = log1p(exp(min(30, max(-20, 1.5 * (0.634 * (p90 - key) - 0.81 - x))))) / 1.5
            var delta = response[0] + response[1] * ramp(midH - 2, midH + 5, g)
            delta += response[2] * (1 - ramp(midS - 3, midS + 0.375, g))
            delta += 0.4 * (response[3] * min(7, rise) + response[4] * min(7, fall))
            delta += response[5] * ramp(-8, -3, g) + response[6] * ramp(-2, 0.5, g)
            let stock = neutral(g, amount)
            original.append(stock)
            let keep = 1 - falloff * ramp(p99 - 6.5, p99 - 3.5, g)
            let value = keep == 1 ? stock : neutral(g, amount * keep)
            var corrected = weight * delta * keep
            if extra < 0 {
                let ordinary = 1.5 * (1 - ramp(midS - 3, midS + 0.375, g))
                corrected += extra * (ordinary + max(0, recovery))
            } else if residual > 0 {
                let white = max(key + 2.5, p99 + 0.5)
                let scale = min(1, max(0, (white - g) / (white - key - 0.5)))
                let lift = residual * (scale + 0.18 * min(4, max(0, -x)))
                corrected += lift * ramp(-16, -12, g)
            }
            upper.append(0.97 * g + value + corrected)
        }
        // Keep 0.03 stops per stop even in the steepest parts. Average the
        // least nondecreasing upper bound and the greatest lower bound.
        var lower = upper
        for i in 1...256 {
            upper[i] = max(upper[i - 1], upper[i])
            lower[256 - i] = min(lower[257 - i], lower[256 - i])
        }
        return Curve(knots: (0..<256).map { i in
            let gain = 0.5 * (upper[i] + lower[i]) - 0.97 * (Double(i) * 0.125 - 20)
            return SIMD2(gain + shared, gain - original[i])
        }, shared: shared)
    }

    struct Curve {
        let knots: [SIMD2<Double>]

        let shared: Double

        /// X is the full gain in stops. Y excludes the shared lift so that a
        /// mask cancelling either control can also cancel the shared part.
        func sample(_ light: Double) -> SIMD2<Double> {
            let u = min(255, max(0, (light + 20) * 8))
            let i = min(254, Int(u))
            return knots[i] + (u - Double(i)) * (knots[i + 1] - knots[i])
        }
    }

    // Measured on public RAW pairs grouped by scene. Seven columns for the
    // intercept, shoulder, shadow knee, two log tails and two absolute ramps.
    private static let fit: [Double] = [
        -0.01529183, -0.00216693045, 0.0493397273, 0.00595176108, 0.012387501, -0.0312395046, 0.00746182171,
        -0.00818386997, 0.0259671428, -0.0275799387, 0.010262854, -0.0353194219, 0.0193037507, 0.000666395011,
        0.00223971233, 0.0312499517, -0.0068000738, -0.0479308343, -0.0431832772, -0.00449875426, -0.0113319795,
        0.0635991923, 0.0358165454, 0.039449783, -0.0120931112, 0.0345013944, 0.0595123313, 0.0126392425,
        0.0327840206, 0.0329959695, -0.0159262652, -0.0203459897, 0.0108876575, 0.0506674221, -0.0203780834,
        -0.0019197859, -0.00747912046, 0.047020218, 0.0201282786, 0.0175696859, 0.0112051516, -0.00330880842,
        0.0158150157, 0.00866230605, -0.0211677468, -0.0277892177, -0.0129490426, 0.0283805799, -0.00151240023,
        0.0176891553, -0.00826569178, 0.0365876924, -0.021237668, -0.0491628476, 0.0411721531, -0.00649231759,
        0.0208640481, 0.00167534784, 0.0137849329, 0.00844894042, 0.0109062758, -0.0528932503, 0.0427570429,
        -0.0059798614, 0.00572878809, 0.0392897646, -0.000300790527, -0.0016670902, -0.0136884308, 0.00583505597,
        -0.0163760035, -0.0134237528, 0.00213705887, -0.00683794558, -0.00724268853, -0.0326457714, -0.0272841203,
        -0.0529539478, -0.0203315577, 0.00942128621, -0.0450940454, 0.017304574, 0.00850176577, 0.0211324234,
        -0.00169843638, 0.0259075145, -0.00866611929, -0.0526445618, -0.0208985787, 0.042326948, -0.00722357883,
        -0.0478974433, 0.0245418517, -0.034897539, -0.060353033, -0.019349633, -0.000893530483, -0.0195072955,
        -0.0145883624, 0.00876923928, 0.0151405329, -0.0298643879, -0.0182065418, 0.0156119885, 0.00515294389,
        0.0177819529, 0.0133427692, -0.00662547378, -0.016000074, 0.011007212, 0.0273670755, 0.0527366481,
        0.0341130447, -0.0126061946, 0.0437494698, 0.0370435319, 0.00059483327, -0.0618359751, -0.0387853594,
        -0.0363467763, 0.00910564366, -0.013022927, 0.0110680553, -0.0588418021, -0.0375513856, -0.0130449436,
        0.00281748107, 0.0107144592, 0.0153030483, 0.0217572726, 0.015987657, 0.00331151569, 0.0172429692,
        0.0407520734, 0.0317847338, -0.0329574651, -0.0389171261, 0.00902937114, 0.0996829052, -0.0144749055,
        0.0527027699, 0.0281949905, -0.000913697932, 0.0155242354, -0.021278082, 0.0407144973, -0.0277052964,
        0.087489531, 0.010073967, 0.0163293728, 0.00165324121, 0.0174588126, 0.0834199508, -0.00848178515,
        -0.0713207724, 0.0295972362, -0.206465351, 0.0256370016, 0.0560796122, 0.0387642528, -0.0305447938,
        -0.033591608, 0.0128688324, -0.00508531053, -0.0204954496, -0.0168703014, -0.0596563741, -0.0155613346,
        0.0131384867, 0.0094725222, 0.0332810685, 0.0116648392, -0.0914449683, -0.00226511755, 0.0120697344,
        0.0407487174, -0.0131390459, 0.0963017154, 0.00233586895, -0.0328596658, -0.02136903, 0.00481858894,
        -0.0173859972, -0.0281353562, 0.0476550397, -0.0472077187, 0.0235563921, 0.0015376949, 0.00229215069,
        0.00679052216, 0.0126808374, -0.00201043475, -0.0135937273, -0.00240465762, 0.0173472964, 0.00885993002,
        -0.00631654099, -0.0352787177, 0.0673746111, 0.00433376972, -0.00451531753, 0.00227631436, 0.0320958797,
        -0.0171548407, 0.0345802009, -0.0314823681, 0.0268377944, -0.00267779488, -0.0216609759, 0.0125206304,
        0.0503091077, -0.0207506701, 0.0570317859, 0.0190157714, -0.0601139509, -0.0402091906, -0.0251004843,
        0.0256326222, -0.000220036623, 0.0136840104, -0.00091849062, -0.0369829214, 0.0201949514, -0.000922645259,
        -0.0944353443, -0.00258440944, -0.0514092925, 0.000858666093, -0.0506121757, -0.0418093491, 0.0357960392,
        -0.0135256041, -0.00709025927, 0.00123568799, -0.0107188985, -0.0120756618, -0.0134354757, -0.000443049167,
        0.0649140924, -0.00419033512, 0.073071144, 0.0024445133, 0.0353802936, 0.0123149603, -0.00534107225,
        0.0543961196, -0.0022276738, 0.0489281482, -0.0222565555, 0.0779220959, 0.0489054403, -0.00522844051,
        -0.0133492603, -0.00437431771, -0.00168497294, -0.00359615706, 0.0125332346, -0.0111039438, -0.005288082,
        0.0146002465, -0.0247109377, 0.000297128065, -0.00901944291, 0.042794655, 0.0385810293, -0.00113873016,
        0.0315005201, 0.0325162896, -0.0458308318, 0.0208311022, 0.077720488, -0.0152299604, -0.00459575172,
        0.0201201824, 0.0261114988, -0.034547081, 0.0145469323, 0.0922198331, 0.0103650711, -0.00879047184,
        0.0295392893, 0.00756140872, 0.0269431671, 0.0141120675, -0.0369471448, 0.0109568928, 0.00238917644,
        -0.0441050985, -0.00938660111, -0.00575080911, -0.0169175587, 0.0404940153, -0.0256996224, -0.00420166145,
        0.0262003566, 0.0401410407, -0.0383096236, 0.0116350689, 0.0228329537, 0.00191669448, -0.011349453,
        0.103609551, 0.00328273235, 0.0472327294, 0.00285267406, 0.0550988464, 0.05274996, -0.00758422443,
        -0.0158721978, -0.00859762001, 0.00286809911, 0.00480632842, 0.0065392, -0.0202489824, -0.00247962408,
        0.0243656753, 0.00747263321, 0.00351875151, 0.00524605846, 0.00105503929, 0.0190060168, 0.00263017414,
        0.0389034184, 0.00594859109, 0.00940765548, 0.00401294639, 0.0167379048, 0.0347640072, 0.00136047069,
        0.0275684363, 0.00540265112, 0.00655811427, 0.00402948736, 0.00874254499, 0.0229187835, 0.00159722942,
        0.0470003191, -0.00279621593, 0.0172572402, -0.00213425321, 0.0245317366, 0.0332067066, -0.0229892017,
        0.0281252575, 0.00667522692, 0.0101152269, 0.00236667455, 0.0229976592, 0.0212124264, 0.00926149203,
        0.00462025059, -0.00339007049, 0.0118447783, 0.0038923406, 0.0268494446, -0.00324577228, 0.00547164012,
        -0.0552456899, -0.01217904, -0.0127662944, -0.0309836724, -0.0188129508, -0.0294888663, -0.00336198143,
        -0.077385204, -0.0152987076, -0.0262993451, -0.0129288829, -0.0150948065, -0.0485163464, 0.00273816807,
        -0.050489208, -0.0115003948, -0.00648149048, -0.0165179683, -0.00376918359, -0.0447083746, -0.000506222514,
        -0.00554832484, -0.00251448513, -0.00853136688, 0.0026145911, -0.0052175906, -0.00181243987, -0.00128345652,
        0.0086095191, 0.00281663337, 0.00383608132, 0.00280119607, 0.00376495817, 0.00635848891, 0.00175312743,
        0.0194886262, 0.0035459975, 0.00227408486, 0.00199086585, 0.00585204563, 0.0189603032, 0.000681951022,
        0.0130054794, 0.0027266394, 0.00240927852, 0.00191341351, -0.000650974059, 0.0116567124, -0.00142350567,
        -0.00274507632, 0.000179053808, -0.000664095119, 0.00107587457, 0.000622501501, -0.00165615775, 0.00113308171,
        -0.00937890865, 0.000487737593, -0.0055833418, 0.000504744945, -0.00976227529, -0.00736962602, -5.31856632e-05,
        -0.104348881, -0.0213675595, -0.037616589, -0.00287456868, -0.025168822, -0.0790831769, 0.00859820704,
        -0.0053266458, 0.00156923158, -0.0039749283, -0.000207968941, -0.00847421793, -0.00114171277, -0.00569336329,
        0.0501024143, 0.0101351706, 0.00886839159, 0.00331363771, 0.0151928772, 0.0485928209, 0.000256012322,
        -0.0403770764, -0.0017881251, -0.0114774256, 0.000338238555, -0.0130240559, -0.0340726784, 0.0196217778,
        -0.0345561258, -0.00924554992, -0.00731515127, -0.00427931049, -0.00875596793, -0.0285918573, -0.00672458759,
        0.00258404887, 0.00376486842, -0.00362540271, 0.000911662873, -0.0085894442, 0.0045985806, 9.78179391e-05,
        -0.0968581093, -0.0121395197, -0.0565464688, -0.00744858087, -0.0364709234, -0.0428965271, 0.00217440023,
        -0.00729152202, 0.00257842339, -0.0148624374, -0.00407497752, -0.00686114156, 0.0157126701, -0.0016753143,
        0.0202871893, 0.00350805852, 0.000442499459, 0.000107009155, 0.00826493146, 0.0277302401, 0.000927348624,
        -0.0118277179, -0.00137970527, 0.00653711446, -0.00316456974, -0.00741344997, -0.0184573802, -0.00471706274,
        0.0271556799, 0.00436970795, 0.0038134381, -0.00178251495, 0.0110511922, 0.0273298343, 0.00276568439,
        -0.017954077, -0.00215834867, -0.00326443865, -0.00305377731, -0.00733107564, -0.0167991718, 0.000358269332,
        0.0503990172, -0.0185831925, 0.0757661145, -0.0218360515, -0.0280939884, -0.0134047273, -0.0105650554,
        0.0166912275, 0.00134027614, 0.0110279416, 0.0067591522, 0.00872501727, -0.0423146088, 0.0342056343,
        0.0372010152, -0.0169613018, 0.04370807, 0.0148067496, -0.0501769386, -0.03428913, -0.0204195045,
        -0.0211242135, -0.00171417939, -0.00946597857, -0.000715284266, -0.0112190954, -0.0142300573, -0.00150721572,
        0.0276259943, 0.00812763576, 0.00681561748, -0.0156321862, 0.0136375101, 0.0518135084, 0.00303501,
        -0.00338648085, 0.00359722378, -0.0177419414, 0.0197021857, -0.0247060539, -0.0233910771, -0.0055463069,
    ]
}

import Foundation

extension FittedModel {
    /// `point` with everything that depends only on the settings worked out once, for filling a
    /// table with thousands of colours. `apply` gives exactly what `point` gives.
    public struct PointModel: Sendable {
        struct GradeTone: Sendable {
            var sig: Double
            var weights: [Double]
            var direction: RGB
        }

        struct GradeTint: Sendable {
            /// f · p per channel.
            var scale: RGB
            var weights: [Double]
        }

        /// One HSL slider, with what depends only on it worked out.
        struct HSLStep: Sendable {
            var colour: Int
            var kind: HSLKind
            var amount: Double
            /// The hue window's own start and span, and the previous one's (mod 360).
            var start: Double, span: Double, previousStart: Double, previousSpan: Double
            var shift: Double
            var saturation: [Double], value: [Double]
        }

        let P: Parameters
        let grey: Bool
        let raw: Bool
        let saturation: Double
        let hslSteps: [HSLStep]
        let mixer: [(Int, Double)]
        // Monochrome (raw grey).
        let monoBase: [Double]
        let monoCurve: [Double]
        // Vibrance: the fitted maps either side, and the blend.
        let vibranceHi: Parameters.VibranceMap?
        let vibranceLo: Parameters.VibranceMap?
        let vibranceF: Double
        // Curves.
        let parametricOffset: [Double]?
        let master: NaturalSpline?
        let channels: [(Int, NaturalSpline)]
        // Grading.
        let tones: [GradeTone]
        let tints: [GradeTint]
        let luminance: [(weights: [Double], scale: Double)]

        public init(_ st: Settings, raw: Bool = false, look: String? = nil, lookAmount: Double = 1, _ P: Parameters = .fitted) {
            self.P = P
            self.raw = raw
            grey = st["ConvertToGrayscale"] != 0
            saturation = st["Saturation"]

            var steps: [(Int, HSLKind, Double)] = []
            for (kind, key) in [(HSLKind.hue, "HueAdjustment"), (.saturation, "SaturationAdjustment"), (.luminance, "LuminanceAdjustment")] {
                for (ci, name) in colourNames.enumerated() {
                    let a = st[key + name]
                    if a != 0 { steps.append((ci, kind, a)) }
                }
            }
            let win = P.hsl.windows
            let centres = win.centres.map { mod($0, 360) }
            func span(_ i: Int) -> Double { mod(centres[(i + 1) % 8] - centres[i], 360) }
            func shift(_ i: Int) -> Double { max(win.shiftMinimum, win.shiftFraction * mod(win.centres[(i + 1) % 8] - win.centres[i], 360)) }
            hslSteps = steps.map { ci, kind, a in
                let colour = P.hsl.colours[ci]
                let previous = (ci + 7) % 8
                let pair: ([Double], [Double])
                switch kind {
                case .hue: pair = a > 0 ? (colour.huePositive.saturation, colour.huePositive.value) : (colour.hueNegative.saturation, colour.hueNegative.value)
                case .saturation: pair = a < 0 ? (colour.saturationNegative.k, colour.saturationNegative.t) : (colour.saturationPositive.power, colour.saturationPositive.value)
                case .luminance:
                    pair = a > 0 ? (colour.luminancePositive.saturation, colour.luminancePositive.value) : (colour.luminanceNegative.saturation, colour.luminanceNegative.value)
                }
                return HSLStep(
                    colour: ci, kind: kind, amount: a, start: centres[ci], span: span(ci), previousStart: centres[previous], previousSpan: span(previous),
                    shift: a > 0 ? shift(ci) : shift(previous), saturation: pair.0, value: pair.1)
            }
            mixer = colourNames.enumerated().compactMap { ci, name in
                let a = st["GrayMixer" + name]
                return a != 0 ? (ci, a) : nil
            }

            var M = (base: P.monochrome.base, curve: P.monochrome.curve)
            if let look, let L = P.monochrome.looks[look] { M = (L.base, L.curve) }
            // Amount blends from Adobe Monochrome to the look, extrapolated past 1 (as FittedModel.monochrome)
            let w = clip(lookAmount, 0, 2), mono = P.monochrome
            monoBase = (0..<M.base.count).map { mono.base[$0] + w * (M.base[$0] - mono.base[$0]) }
            monoCurve = (0..<M.curve.count).map { mono.curve[$0] + w * (M.curve[$0] - mono.curve[$0]) }

            let a = st["Vibrance"]
            if a != 0 {
                let presence = P.presence
                let pts = presence.vibrance.keys.sorted().map(Double.init)
                let lo: Double, hi: Double
                if a > 0 {
                    lo = (pts.filter { $0 <= a } + [0]).max()!
                    hi = pts.filter { $0 >= a }.min()!
                } else {
                    lo = (pts.filter { $0 >= a } + [0]).min()!
                    hi = pts.filter { $0 <= a }.max()!
                }
                vibranceHi = presence.vibrance[Int(hi)]!
                vibranceLo = lo == 0 ? nil : presence.vibrance[Int(lo)]!
                vibranceF = hi == lo ? 1.0 : (a - lo) / (hi - lo)
            } else {
                vibranceHi = nil
                vibranceLo = nil
                vibranceF = 0
            }

            let parametric = P.parametric
            let sliders = parametricRegions.compactMap { key, region -> (String, Double)? in
                let v = st[key]
                return v != 0 ? (region, v) : nil
            }
            if sliders.isEmpty {
                parametricOffset = nil
            } else {
                var splits: [String: Double] = [:]
                for (key, name) in parametricSplits where st.has(key) { splits[name] = st[key] }
                var off = [Double](repeating: 0, count: parametric.knots.count)
                for (region, v) in sliders {
                    let o = regionOffset(parametric, region, v, splits)
                    for i in 0..<off.count { off[i] += o[i] }
                }
                parametricOffset = off
            }
            func spline(_ points: [Double]) -> NaturalSpline {
                var xs: [Double] = [], ys: [Double] = []
                for i in stride(from: 0, to: points.count - 1, by: 2) {
                    xs.append(points[i] / 255)
                    ys.append(points[i + 1] / 255)
                }
                return NaturalSpline(xs: xs, ys: ys)
            }
            master = st.curves["ToneCurvePV2012"].flatMap { $0.isEmpty ? nil : spline($0) }
            channels = ["ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"].enumerated().compactMap { ch, key in
                st.curves[key].flatMap { $0.isEmpty ? nil : (ch, spline($0)) }
            }

            let G = P.grade
            var tones: [GradeTone] = []
            for (R, hk, sk, mid) in [(G.global, "ColorGradeGlobalHue", "ColorGradeGlobalSat", false), (G.midtone, "ColorGradeMidtoneHue", "ColorGradeMidtoneSat", true)] {
                let sat = st[sk]
                guard sat != 0 else { continue }
                tones.append(GradeTone(sig: pow(sat / 50, R.q), weights: mid ? shaped(R, st) : R.base, direction: 2 * rgb(st[hk], 1, 1) - RGB(repeating: 1)))
            }
            self.tones = tones
            var tints: [GradeTint] = []
            for (R, hk, sk) in [(G.shadow, "SplitToningShadowHue", "SplitToningShadowSaturation"), (G.highlight, "SplitToningHighlightHue", "SplitToningHighlightSaturation")] {
                let sat = st[sk]
                guard sat != 0 else { continue }
                let shapedW = shaped(R, st)
                let harm = harmonics(st[hk])
                for (level, f) in satLevels(R, sat) {
                    let L = R.levels[level]!
                    let W = (0..<L.W.count).map { L.W[$0] + shapedW[$0] - R.base[$0] }
                    tints.append(GradeTint(scale: RGB(f * dot(harm, L.P[0]), f * dot(harm, L.P[1]), f * dot(harm, L.P[2])), weights: W))
                }
            }
            self.tints = tints
            luminance = [(G.global, "ColorGradeGlobalLum"), (G.midtone, "ColorGradeMidtoneLum"), (G.shadow, "ColorGradeShadowLum"), (G.highlight, "ColorGradeHighlightLum")]
                .compactMap { R, lk in
                    let v = st[lk]
                    guard v != 0 else { return nil }
                    let s = v > 0 ? 1 : -1
                    let c50 = R.luminance[50 * s]!, c100 = R.luminance[100 * s]!
                    return (abs(v) <= 50 ? c50 : lerp(c50, c100, (abs(v) - 50) / 50), v / 100)
                }
        }

        /// The same as `FittedModel.point` with these settings.
        public func apply(_ input: RGB) -> RGB {
            var lin = input
            if saturation != 0 { lin = FittedModel.saturation(lin, P.presence, saturation) }
            if !grey && !hslSteps.isEmpty {
                // All ranges select the original colour. A hue change cannot move a
                // pixel into a different range, and greys belong to none of them.
                let original = hsv(lin)
                if original.s > 0 {
                    for step in hslSteps { lin = hsl(lin, step, inputHue: original.h) }
                }
            }
            if grey { lin = raw ? monochrome(lin) : blackAndWhite(lin) }
            if let vibranceHi {
                let presence = P.presence
                let (h, s, v) = hsv(toScene(lin, presence))
                let outHi = vibrance(presence, vibranceHi, h, s, v)
                let outLo = vibranceLo.map { vibrance(presence, $0, h, s, v) } ?? lin
                lin = outLo + vibranceF * (outHi - outLo)
            }
            lin = curves(lin)
            return grade(lin)
        }

        /// `hslOne` for one prepared slider, without building arrays per colour.
        func hsl(_ lin: RGB, _ step: HSLStep, inputHue: Double) -> RGB {
            let win = P.hsl.windows
            func part(_ start: Double, _ span: Double, own: Bool) -> Double {
                let t = mod(inputHue - start, 360) / span
                guard t < 1 else { return 0 }
                let tt = clip(t, 0, 1)
                let a = pow(tt, win.power), b = pow(1 - tt, win.power)
                let sb = a / (a + b)
                return own ? 1 - sb : sb
            }
            let w = part(step.previousStart, step.previousSpan, own: false) + part(step.start, step.span, own: true)
            guard w != 0 else { return lin }
            let (h, s, v) = hsv(lin)
            let a = step.amount
            let e = w * a / 100
            let q = s.squareRoot(), u = v.squareRoot()
            let F = (1.0, s, s * s, q, u, v, s * u, s * v, q * u, s * s * s)
            func dotF(_ c: [Double], _ k: Double, from: Int = 0, _ initial: Double = 0) -> Double {
                var r = initial
                r += F.0 * k * c[from]
                r += F.1 * k * c[from + 1]
                r += F.2 * k * c[from + 2]
                r += F.3 * k * c[from + 3]
                r += F.4 * k * c[from + 4]
                r += F.5 * k * c[from + 5]
                r += F.6 * k * c[from + 6]
                r += F.7 * k * c[from + 7]
                r += F.8 * k * c[from + 8]
                r += F.9 * k * c[from + 9]
                return r
            }
            /// dot(A, c) with A = F·e followed by F·e².
            func dotA(_ c: [Double]) -> Double { dotF(c, e * e, from: 10, dotF(c, e)) }
            switch step.kind {
            case .hue:
                let hp = h + e * step.shift
                let s2 = s * exp(roundChroma(h, win.roundChroma) - roundChroma(hp, win.roundChroma)) * (1 + dotA(step.saturation))
                return rgb(hp, clip(s2, 0, 1), max(v * (1 + dotA(step.value)), 0))
            case .saturation where a < 0:
                let m = (1.0, s, v, s * v, v * v, s * s)
                func dotM(_ c: [Double]) -> Double {
                    var r = 0.0
                    r += m.0 * c[0]
                    r += m.1 * c[1]
                    r += m.2 * c[2]
                    r += m.3 * c[3]
                    r += m.4 * c[4]
                    r += m.5 * c[5]
                    return r
                }
                let k = 1 + e * dotM(step.saturation)
                let t = dotM(step.value)
                let mx = max(lin.x, lin.y, lin.z), mn = min(lin.x, lin.y, lin.z)
                let g = mx - t * (mx - mn)
                return RGB(repeating: g) + k * (lin - RGB(repeating: g))
            case .saturation:
                let G = 1 / max(1 - e * dotF(step.saturation, 1), 0.05)
                let s2 = 1 - pow(1 - clip(s, 0, 1), G)
                return rgb(h, clip(s2, 0, 1), max(v * (1 + e * dotF(step.value, 1)), 0))
            case .luminance:
                return rgb(h, clip(s * (1 + dotA(step.saturation)), 0, 1), max(v * (1 + dotA(step.value)), 0))
            }
        }

        /// `vibranceMap` on a colour already in scene space as HSV, without building arrays.
        func vibrance(_ presence: Parameters.Presence, _ coef: Parameters.VibranceMap, _ h: Double, _ s: Double, _ v: Double) -> RGB {
            let r = h * .pi / 180
            let hue = SIMD8<Double>(1, cos(r), sin(r), cos(2 * r), sin(2 * r), cos(3 * r), sin(3 * r), 0)
            let q = s.squareRoot()
            let sv = SIMD8<Double>(1, q, s, s * s, v, s * v, v * v, q * v)
            var ds = 0.0, dv = 0.0
            coef.ds.withUnsafeBufferPointer { cs in
                coef.dv.withUnsafeBufferPointer { cv in
                    for i in 0..<8 {
                        for j in 0..<7 {
                            let basis = sv[i] * hue[j]
                            ds += basis * cs[i * 7 + j]
                            dv += basis * cv[i * 7 + j]
                        }
                    }
                }
            }
            let s2 = clip(s + s * ds, 0, 1)
            return fromScene(rgb(h, s2, v * (1 + s * dv)), presence)
        }

        /// `mixerPairs`: BlackAndWhite.mixer for the non-raw mixer, Monochrome.mixer for the raw treatment.
        func greyMix(_ lin: RGB, base: [Double], mixerPairs: [FittedModelParameters.MixerPair], _ h: Double, _ s: Double, _ v: Double) -> Double {
            let B = P.blackAndWhite
            let hue = harmonics(h)
            let q = s.squareRoot()
            let sv = [q, s, s * s, s * v, q * v]
            var logg = 0.0
            for i in 0..<sv.count { for j in 0..<hue.count { logg += sv[i] * hue[j] * base[i * hue.count + j] } }
            if !mixer.isEmpty {
                let w = windowWeights(h, B.windows)
                let mf = [s, s * s, s.squareRoot(), s * v]
                for (ci, a) in mixer { logg += w[ci] * (a / 100) * dot(mf, a > 0 ? mixerPairs[ci].positive : mixerPairs[ci].negative) }
            }
            return logg
        }

        func blackAndWhite(_ lin: RGB) -> RGB {
            let (h, s, v) = hsv(lin)
            return RGB(repeating: (lin * prophotoY).sum() * exp(greyMix(lin, base: P.blackAndWhite.base, mixerPairs: P.blackAndWhite.mixer, h, s, v)))
        }

        func monochrome(_ lin: RGB) -> RGB {
            let (h, s, v) = hsv(lin)
            let g = clip((lin * prophotoY).sum() * exp(greyMix(lin, base: monoBase, mixerPairs: P.monochrome.mixer, h, s, v)), 0, 1)
            return RGB(repeating: srgbDecode(interp(srgbEncode(g), P.monochrome.curveKnots, monoCurve)))
        }

        func curves(_ x: RGB) -> RGB {
            var lin = x
            if let off = parametricOffset {
                let knots = P.parametric.knots
                lin = decode(rgbTone(encode(lin)) { clip($0 + interp($0, knots, off), 0, 1) })
            }
            if let master { lin = decode(rgbTone(encode(lin)) { clip(master($0), 0, 1) }) }
            for (channel, spline) in channels {
                var E = encode(lin)
                E[channel] = clip(spline(E[channel]), 0, 1)
                lin = decode(E)
            }
            return lin
        }

        func grade(_ lin: RGB) -> RGB {
            if tones.isEmpty && tints.isEmpty && luminance.isEmpty { return lin }
            let x = encode(lin)
            var logg = RGB()
            var gain = RGB(repeating: 1)
            for tone in tones { for c in 0..<3 { logg[c] += tone.sig * hat(x[c], tone.weights) * tone.direction[c] } }
            for tint in tints { for c in 0..<3 { gain[c] += hat(x[c], tint.weights) * tint.scale[c] } }
            for (weights, scale) in luminance { for c in 0..<3 { logg[c] += hat(x[c], weights) * scale } }
            return RGB(lin.x * exp(logg.x) * max(gain.x, 0), lin.y * exp(logg.y) * max(gain.y, 0), lin.z * exp(logg.z) * max(gain.z, 0))
        }
    }
}

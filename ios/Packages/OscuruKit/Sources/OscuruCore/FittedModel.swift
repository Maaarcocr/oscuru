import Foundation

/// Oscuru's fitted colour model: closed-form functions with fitted parameters that reproduce the
/// look of the reference raw editor's develop controls, so that imported presets render the same
/// here. Every stage is an analytic formula; the numbers live in `FittedModelParameters`. No
/// sampled tables or cubes from any other product are used.
///
/// The functions mirror the reference implementation (`model.py` in the calibration tools) one to
/// one, in plain Double maths, so the two agree to rounding (see FittedModelTests):
///
///     point(settings, rgb)          Saturation → HSL (or the B&W mixer) → Vibrance → curves
///                                   (parametric, RGB hue-preserving, R/G/B) → colour grading,
///                                   on linear ProPhoto RGB (D50)
///     exposure(rgb, ev)             exposure on a rendered image (display-referred)
///     profile(settings, cameraRGB)  camera RGB → linear ProPhoto: the camera matrices, a hue /
///                                   saturation map, a tone curve (standard or colour look)
///     vignetteGain, distortionSource, perspectiveMatrix
///                                   the lens corrections and transform, on normalised coordinates
///
/// Colour spaces: linear ProPhoto RGB is the working space between stages. HSL, Saturation and
/// Vibrance use HSV of it; Saturation and Vibrance first move to a "scene" space (an inverse tone
/// curve, applied hue-preserving) and back. Curves and colour grading use ProPhoto primaries with
/// the sRGB transfer curve.
public enum FittedModel {
    public typealias Parameters = FittedModelParameters
    public typealias Settings = FittedSettings
    public typealias RGB = SIMD3<Double>

    static let colourNames = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]
    static let prophotoY = RGB(0.2880402, 0.7118741, 0.0000857)

    /// Sharpening fitted on the same scenes exported at 1024 pixels and at native size. Between
    /// them interpolate in stops of resolution. The gain falls off with edge contrast, and the
    /// mask halves it at the threshold in local standard deviation of encoded luminance.
    /// Local softening and smoothing retain their own radius without global sharpening.
    package static func sharpening(_ d: RenderPlan.Detail, longEdge: Double, _ P: Parameters = .fitted)
        -> (sigma: Double, gain: Double, rolloff: Double, threshold: Double, nativeWeight: Double)
    {
        guard d.sharpen > 0 else { return (d.radius * longEdge, d.sharpen, 0, 0, 0) }
        let p = P.sharpening
        let a = d.sharpen * 150, r = d.sharpenRadius, t = d.sharpenDetail, m = d.edgeMasking
        let scale = clip(log2(longEdge / 1024) / 2, 0, 1)
        func mix(_ preview: Double, _ full: Double) -> Double { preview + scale * (full - preview) }
        let gain = interp(a, p.amount, p.gain) * interp(r, p.radius, p.radiusGain)
            * interp(t, p.detail, p.detailGain) * interp(m, p.masking, p.maskGain)
        let rolloff = interp(a, p.amount, p.rolloff) * interp(r, p.radius, p.radiusRolloff) * interp(t, p.detail, p.detailRolloff)
        // Paired native Lightroom exports show that increasing Detail moves
        // the response toward finer features. Keep the radius independent of
        // Amount and scale the rolloff with it so a stronger setting never
        // sharpens a strong edge less at full size.
        let amount = interp(a, p.fullAmount, p.fullGain)
        let fullGain = amount * interp(r, p.fullRadius, p.fullRadiusGain) * interp(t, p.fullDetail, p.fullDetailGain)
        let fullRolloff = 5 * amount * interp(r, p.fullRadius, p.fullRadiusRolloff)
            * interp(t, p.fullDetail, p.fullDetailRolloff)
        let fullSigma = interp(r, p.fullRadius, p.fullSigma) * interp(t, p.fullDetail, p.fullDetailSigma)
        let sigma = mix(max(0.35, d.radius * min(longEdge, 1024)), clip(fullSigma, 0.45, 2.6))
        let threshold = mix(interp(m, p.masking, p.threshold), interp(m, p.fullMasking, p.fullThreshold))
        // A standard 12 MP camera frame is 4032 px wide. Finish fading out
        // the untapered preview response by 4,000 px to protect its shadows.
        let lightWeight = clip(log2(longEdge / 1024) / log2(4000.0 / 1024), 0, 1)
        return (sigma, mix(gain, fullGain), mix(rolloff, fullRolloff), threshold, lightWeight)
    }

    /// Grain measured by its spread in L* bands and correlation between adjacent pixels.
    /// Both size and frequency change the spread. Roughness is the share of the finer layer.
    static func grain(amount: Double, size: Double, frequency: Double) -> RenderPlan.Grain {
        let sizes: [Double] = [0, 10, 25, 40, 50, 75, 100]
        let frequencies: [Double] = [0, 25, 50, 75, 100]
        let spread = interp(size, sizes, [0.84, 0.89, 1, 1.15, 1.35, 1.73, 2.11])
            * interp(frequency, frequencies, [0.54, 0.63, 1, 1.45, 1.92])
            * interp(amount, [25, 50, 100], [0.98, 1, 1.09])
        let cell = interp(size, sizes, [1.50, 1.52, 1.58, 1.64, 1.69, 1.85, 2.04])
        var grain = RenderPlan.Grain(strength: 0.031 * amount / 100 * spread, size: cell / 1024,
                                     roughness: interp(frequency, frequencies, [1, 0.80, 0.61, 0.59, 0.58]))
        // Full-size crops preserve the fine grain that a reduced export averages away.
        let nativeSpread = interp(size, [0, 25, 50, 100], [2.15, 1, 1, 1.05]) * interp(frequency, [0, 50, 100], [1.55, 1, 1.22])
        grain.native = .init(strength: 0.11 * amount / 100 * nativeSpread,
                             cell: interp(size, [0, 25, 50, 100], [0.75, 2.25, 3.5, 6]),
                             roughness: interp(frequency, [0, 50, 100], [0.84, 0.56, 0.32]))
        return grain
    }

    // MARK: - Helpers

    /// Python's / numpy's float modulo: the result takes the sign of the divisor.
    @inline(__always) static func mod(_ a: Double, _ m: Double) -> Double { a - m * (a / m).rounded(.down) }

    @inline(__always) static func clip(_ x: Double, _ lo: Double, _ hi: Double) -> Double { x < lo ? lo : (x > hi ? hi : x) }

    static func srgbDecode(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }

    static func srgbEncode(_ v: Double) -> Double { v <= 0.0031308 ? v * 12.92 : 1.055 * pow(max(v, 0), 1 / 2.4) - 0.055 }

    /// Linear ProPhoto → ProPhoto primaries with the sRGB transfer curve.
    static func encode(_ lin: RGB) -> RGB {
        RGB(srgbEncode(max(lin.x, 0)), srgbEncode(max(lin.y, 0)), srgbEncode(max(lin.z, 0)))
    }

    static func decode(_ e: RGB) -> RGB {
        RGB(srgbDecode(clip(e.x, 0, 1)), srgbDecode(clip(e.y, 0, 1)), srgbDecode(clip(e.z, 0, 1)))
    }

    /// numpy's `interp`: piecewise linear through (xp, fp), constant beyond the ends.
    static func interp(_ x: Double, _ xp: [Double], _ fp: [Double]) -> Double {
        let n = xp.count
        if x <= xp[0] { return x == xp[0] || n == 1 ? fp[0] : fp[0] }
        if x >= xp[n - 1] { return fp[n - 1] }
        var lo = 0
        var hi = n - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if xp[mid] <= x { lo = mid } else { hi = mid }
        }
        let slope = (fp[hi] - fp[lo]) / (xp[hi] - xp[lo])
        return slope * (x - xp[lo]) + fp[lo]
    }

    /// a + (b - a) * t, element by element.
    static func lerp(_ a: [Double], _ b: [Double], _ t: Double) -> [Double] {
        var out = a
        for i in 0..<a.count { out[i] = a[i] + (b[i] - a[i]) * t }
        return out
    }

    static func dot(_ a: [Double], _ b: [Double]) -> Double {
        var s = 0.0
        for i in 0..<a.count { s += a[i] * b[i] }
        return s
    }

    /// HSV of an RGB triple, hue in degrees.
    static func hsv(_ x: RGB) -> (h: Double, s: Double, v: Double) {
        let r = x.x, g = x.y, b = x.z
        let mx = max(r, g, b)
        let mn = min(r, g, b)
        let c = mx - mn
        let safe = c > 1e-12 ? c : 1
        var h: Double
        if mx == r {
            h = mod((g - b) / safe, 6)
        } else if mx == g {
            h = (b - r) / safe + 2
        } else {
            h = (r - g) / safe + 4
        }
        h *= 60
        if !(c > 1e-12) { h = 0 }
        let s = mx > 1e-12 ? c / max(mx, 1e-12) : 0
        return (h, s, mx)
    }

    static func rgb(_ hue: Double, _ s: Double, _ v: Double) -> RGB {
        let h = mod(hue, 360) / 60
        let fl = h.rounded(.down)
        let i = Int(mod(fl, 6))
        let f = h - fl
        let p = v * (1 - s)
        let q = v * (1 - s * f)
        let t = v * (1 - s * (1 - f))
        switch i {
        case 0: return RGB(v, t, p)
        case 1: return RGB(q, v, p)
        case 2: return RGB(p, v, t)
        case 3: return RGB(p, q, v)
        case 4: return RGB(t, p, v)
        default: return RGB(v, p, q)
        }
    }

    /// `f` applied hue-preserving: on the largest and smallest channel, the middle one kept at its
    /// fraction between them.
    @inline(__always) static func rgbTone(_ x: RGB, _ f: (Double) -> Double) -> RGB {
        // The channels sorted ascending, ties kept in channel order (a stable sort of three).
        var i0 = 0, i1 = 1, i2 = 2
        if x[i1] < x[i0] { swap(&i0, &i1) }
        if x[i2] < x[i1] {
            swap(&i1, &i2)
            if x[i1] < x[i0] { swap(&i0, &i1) }
        }
        let lo = x[i0], mid = x[i1], hi = x[i2]
        let tl = f(lo), th = f(hi)
        let fr = hi > lo ? (mid - lo) / (hi - lo) : 0
        var out = RGB()
        out[i0] = tl
        out[i1] = tl + fr * (th - tl)
        out[i2] = th
        return out
    }

    /// The piecewise-linear interpolation of `values` on uniform knots over [0, 1].
    static func hat(_ x: Double, _ values: [Double]) -> Double {
        let n = values.count
        let step = 1.0 / Double(n - 1)
        var s = 0.0
        // Only knots within one step of x weigh anything; the same sum, in the same order.
        let near = x * Double(n - 1)
        guard near.isFinite, near > -2 else { return s }
        let first = Swift.max(0, Int(Swift.min(near, Double(n)).rounded(.down)) - 1)
        guard first < n else { return s }
        for j in first..<Swift.min(n, first + 4) {
            let k = Double(j) / Double(n - 1)
            let w = 1 - abs(x - k) / step
            if w > 0 { s += w * values[j] }
        }
        return s
    }

    /// [1, cos h, sin h, cos 2h, sin 2h, cos 3h, sin 3h].
    static func harmonics(_ h: Double) -> [Double] {
        let r = h * .pi / 180
        return [1, cos(r), sin(r), cos(2 * r), sin(2 * r), cos(3 * r), sin(3 * r)]
    }

    /// Resolve exactly one adjacent pair in a single turn of the colour wheel.
    /// Two independent modulo tests can both miss a hue one ulp below a centre.
    static func windowWeights(_ hue: Double, _ w: Parameters.HueWindows) -> SIMD8<Double> {
        let start = w.centres[0]
        let h = mod(hue - start, 360)
        var weights = SIMD8<Double>.zero
        var lower = 0.0
        for i in 0..<8 {
            let upper = i == 7 ? 360 : w.centres[i + 1] - start
            if h <= upper {
                let t = clip((h - lower) / (upper - lower), 0, 1)
                let a = pow(t, w.power), b = pow(1 - t, w.power)
                let mix = a / (a + b)
                weights[i] = 1 - mix
                weights[(i + 1) % 8] = mix
                break
            }
            lower = upper
        }
        return weights
    }

    static func roundChroma(_ h: Double, _ amp: Double) -> Double {
        let x = (mod(h, 60) - 30) * .pi / 180
        return amp * log(cos(30 * Double.pi / 180) / cos(x))
    }

    // MARK: - HSL

    static func feat(_ s: Double, _ v: Double) -> [Double] {
        let q = s.squareRoot(), u = v.squareRoot()
        return [1, s, s * s, q, u, v, s * u, s * v, q * u, s * s * s]
    }

    static func mixFeat(_ s: Double, _ v: Double) -> [Double] { [1, s, v, s * v, v * v, s * s] }

    enum HSLKind { case hue, saturation, luminance }

    /// Camera Raw's luminance adjustment keeps hue. Fit the logarithms of the
    /// saturation and value ratios to keep both positive at the gamut boundary.
    /// Each half holds the 15 terms s^i sqrt(v)^j, i + j ≤ 4, ordered by i then j.
    /// Evaluate by Horner's rule without allocating a feature array per cube node.
    static func rangeLuminance(_ h: Double, _ s: Double, _ v: Double, _ e: Double,
                               saturation: [Double], value: [Double]) -> RGB {
        let u = max(0, v).squareRoot()
        func ratio(_ coefficients: [Double]) -> Double {
            var k = 15
            var polynomial = 0.0
            for degree in 0...4 {
                var row = 0.0
                for _ in 0...degree {
                    k -= 1
                    row = row * u + (coefficients[k] + e * coefficients[k + 15])
                }
                polynomial = polynomial * s + row
            }
            return exp(clip(e * polynomial, -20, 20))
        }
        return rgb(h, clip(s * ratio(saturation), 0, 1), clip(v * ratio(value), 0, 1))
    }

    static func hslOne(_ lin: RGB, _ P: Parameters.HSL, _ ci: Int, _ kind: HSLKind, _ a: Double, weight: Double) -> RGB {
        let win = P.windows
        let colour = P.colours[ci]
        let (h, s, v) = hsv(lin)
        let e = weight * a / 100
        let F = feat(s, v)
        let A = F.map { $0 * e } + F.map { $0 * (e * e) }
        switch kind {
        case .hue:
            let coef = a > 0 ? colour.huePositive : colour.hueNegative
            let cen = win.centres
            let gap = { (i: Int) in mod(cen[(i + 1) % 8] - cen[i], 360) }
            let shift = { (i: Int) in max(win.shiftMinimum, win.shiftFraction * gap(i)) }
            let hp = h + e * (a > 0 ? shift(ci) : shift((ci + 7) % 8))
            let s2 = s * exp(roundChroma(h, win.roundChroma) - roundChroma(hp, win.roundChroma)) * (1 + dot(A, coef.saturation))
            return rgb(hp, clip(s2, 0, 1), max(v * (1 + dot(A, coef.value)), 0))
        case .saturation where a < 0:
            let coef = colour.saturationNegative
            let m = mixFeat(s, v)
            let k = 1 + e * dot(m, coef.k)
            let t = dot(m, coef.t)
            let mx = max(lin.x, lin.y, lin.z), mn = min(lin.x, lin.y, lin.z)
            let g = mx - t * (mx - mn)
            return RGB(repeating: g) + k * (lin - RGB(repeating: g))
        case .saturation:
            let coef = colour.saturationPositive
            let G = 1 / max(1 - e * dot(F, coef.power), 0.05)
            let s2 = 1 - pow(1 - clip(s, 0, 1), G)
            return rgb(h, clip(s2, 0, 1), max(v * (1 + e * dot(F, coef.value)), 0))
        case .luminance:
            let coef = a > 0 ? colour.luminancePositive : colour.luminanceNegative
            return rangeLuminance(h, s, v, e, saturation: coef.saturation, value: coef.value)
        }
    }

    static func hsl(_ x: RGB, _ P: Parameters.HSL, _ st: Settings) -> RGB {
        // A neutral has no hue. The zero returned by hsv must not select reds.
        let input = hsv(x)
        guard input.s > 0 else { return x }
        let weights = windowWeights(input.h, P.windows)
        var lin = x
        for (kind, key) in [(HSLKind.hue, "HueAdjustment"), (.saturation, "SaturationAdjustment"), (.luminance, "LuminanceAdjustment")] {
            for (ci, name) in colourNames.enumerated() {
                let a = st[key + name]
                if a != 0 && weights[ci] != 0 { lin = hslOne(lin, P, ci, kind, a, weight: weights[ci]) }
            }
        }
        return lin
    }

    // MARK: - Saturation and Vibrance (scene space)

    static func toScene(_ x: RGB, _ P: Parameters.Presence) -> RGB {
        rgbTone(x) { interp($0, P.sceneKnots, P.sceneCurve) }
    }

    static func fromScene(_ x: RGB, _ P: Parameters.Presence) -> RGB {
        rgbTone(RGB(max(x.x, 0), max(x.y, 0), max(x.z, 0))) { interp($0, P.sceneCurve, P.sceneKnots) }
    }

    static func saturation(_ lin: RGB, _ P: Parameters.Presence, _ a: Double) -> RGB {
        let X = toScene(lin, P)
        let (_, s, v) = hsv(X)
        let e = a / 100
        let kf = [1, s, s * s, v, s * v, v * v]
        let k = 1 + e * dot(kf, e > 0 ? P.saturationPositive : P.saturationNegative)
        let g = (X * P.greyWeights).sum()
        return fromScene(RGB(repeating: g) + k * (X - RGB(repeating: g)), P)
    }

    static func vibranceBasis(_ h: Double, _ s: Double, _ v: Double) -> [Double] {
        let hue = harmonics(h)
        let q = s.squareRoot()
        let sv = [1, q, s, s * s, v, s * v, v * v, q * v]
        var out: [Double] = []
        out.reserveCapacity(56)
        for a in sv { for b in hue { out.append(a * b) } }
        return out
    }

    static func vibranceMap(_ lin: RGB, _ P: Parameters.Presence, _ coef: Parameters.VibranceMap) -> RGB {
        let (h, s, v) = hsv(toScene(lin, P))
        let B = vibranceBasis(h, s, v)
        let s2 = clip(s + s * dot(B, coef.ds), 0, 1)
        return fromScene(rgb(h, s2, v * (1 + s * dot(B, coef.dv))), P)
    }

    /// The fitted maps at the measured values either side of `a`, blended linearly (0: no change).
    static func vibrance(_ lin: RGB, _ P: Parameters.Presence, _ a: Double) -> RGB {
        let pts = P.vibrance.keys.sorted().map(Double.init)
        let lo: Double, hi: Double
        if a > 0 {
            lo = (pts.filter { $0 <= a } + [0]).max()!
            hi = pts.filter { $0 >= a }.min()!
        } else {
            lo = (pts.filter { $0 >= a } + [0]).min()!
            hi = pts.filter { $0 <= a }.max()!
        }
        let outHi = vibranceMap(lin, P, P.vibrance[Int(hi)]!)
        let outLo = lo == 0 ? lin : vibranceMap(lin, P, P.vibrance[Int(lo)]!)
        let f = hi == lo ? 1.0 : (a - lo) / (hi - lo)
        return outLo + f * (outHi - outLo)
    }

    // MARK: - Curves

    /// A natural cubic spline through the points (flat beyond the ends).
    public struct NaturalSpline: Sendable {
        let xs: [Double], ys: [Double], c: [Double]

        public init(xs: [Double], ys: [Double]) {
            self.xs = xs
            self.ys = ys
            let n = xs.count
            guard n > 2 else { c = []; return }
            var h = [Double](repeating: 0, count: n - 1)
            for i in 0..<(n - 1) { h[i] = xs[i + 1] - xs[i] }
            // Tridiagonal system with natural ends (c0 = c(n-1) = 0), solved by elimination.
            var diag = [Double](repeating: 1, count: n)
            var upper = [Double](repeating: 0, count: n)
            var lower = [Double](repeating: 0, count: n)
            var r = [Double](repeating: 0, count: n)
            for i in 1..<(n - 1) {
                lower[i] = h[i - 1]
                diag[i] = 2 * (h[i - 1] + h[i])
                upper[i] = h[i]
                r[i] = 3 * ((ys[i + 1] - ys[i]) / h[i] - (ys[i] - ys[i - 1]) / h[i - 1])
            }
            for i in 1..<n {
                let m = lower[i] / diag[i - 1]
                diag[i] -= m * upper[i - 1]
                r[i] -= m * r[i - 1]
            }
            var cc = [Double](repeating: 0, count: n)
            cc[n - 1] = r[n - 1] / diag[n - 1]
            for i in stride(from: n - 2, through: 0, by: -1) {
                cc[i] = (r[i] - upper[i] * cc[i + 1]) / diag[i]
            }
            c = cc
        }

        public func callAsFunction(_ x: Double) -> Double {
            let n = xs.count
            if n == 2 { return FittedModel.interp(x, xs, ys) }
            if x <= xs[0] { return ys[0] }
            if x >= xs[n - 1] { return ys[n - 1] }
            var idx = 0  // numpy searchsorted (left) - 1, clipped to [0, n - 2]
            while idx < n && xs[idx] < x { idx += 1 }
            let i = min(max(idx - 1, 0), n - 2)
            let h = xs[i + 1] - xs[i]
            let t = x - xs[i]
            let b = (ys[i + 1] - ys[i]) / h - h * (2 * c[i] + c[i + 1]) / 3
            let d = (c[i + 1] - c[i]) / (3 * h)
            return ys[i] + b * t + c[i] * t * t + d * t * t * t
        }
    }

    /// A point curve (pairs 0...255, flattened) on all channels hue-preserving (`channel` nil) or on one.
    static func pointCurve(_ lin: RGB, _ points: [Double], channel: Int? = nil) -> RGB {
        var xs: [Double] = [], ys: [Double] = []
        for i in stride(from: 0, to: points.count - 1, by: 2) {
            xs.append(points[i] / 255)
            ys.append(points[i + 1] / 255)
        }
        let spline = NaturalSpline(xs: xs, ys: ys)
        let f = { (e: Double) in clip(spline(e), 0, 1) }
        var E = encode(lin)
        if let channel {
            E[channel] = f(E[channel])
            return decode(E)
        }
        return decode(rgbTone(E, f))
    }

    static let parametricRegions: [(String, String)] = [
        ("ParametricShadows", "shadows"), ("ParametricDarks", "darks"), ("ParametricLights", "lights"), ("ParametricHighlights", "highlights"),
    ]
    static let parametricSplits: [(String, String)] = [
        ("ParametricShadowSplit", "shadow"), ("ParametricMidtoneSplit", "midtone"), ("ParametricHighlightSplit", "highlight"),
    ]
    static let defaultSplits: [String: Double] = ["shadow": 25, "midtone": 50, "highlight": 75]

    static func regionOffset(_ P: Parameters.Parametric, _ region: String, _ value: Double, _ splits: [String: Double]) -> [Double] {
        let n = P.knots.count
        if value == 0 { return [Double](repeating: 0, count: n) }
        let sign = value > 0 ? 1 : -1
        let a = abs(value)
        let c50 = P.curves["\(region) \(50 * sign)"]!
        let c100 = P.curves["\(region) \(100 * sign)"]!
        let base: [Double] = a <= 50 ? c50.map { $0 * a / 50 } : lerp(c50, c100, (a - 50) / 50)
        let key = ["shadows": "shadow", "highlights": "highlight", "darks": "midtone", "lights": "midtone"][region]!
        let split = splits[key] ?? defaultSplits[key]!
        if split == defaultSplits[key]! { return base }
        let ref = region == "shadows" || region == "highlights" ? 50 * sign : 50
        let prefix = "\(region) \(ref) \(key)"
        var names: [Int: String] = [:]
        for name in P.splitCurves.keys where name.hasPrefix(prefix) {
            if let range = name.range(of: key, options: .backwards), let u = Int(name[range.upperBound...]) { names[u] = name }
        }
        if names.isEmpty { return base }
        let m = names.keys.sorted()
        let s = clip(split, Double(m.first!), Double(m.last!))
        let lo = m.filter { Double($0) <= s }.max()!
        let hi = m.filter { Double($0) >= s }.min()!
        let get = { (u: Int) in P.splitCurves[names[u]!]! }
        let shape: [Double] = lo == hi ? get(lo) : lerp(get(lo), get(hi), (s - Double(lo)) / Double(hi - lo))
        let defaultSplit = Int(defaultSplits[key]!)
        let reference = names[defaultSplit] != nil ? get(defaultSplit) : c50
        var out = base
        for i in 0..<n { out[i] += (shape[i] - reference[i]) * (a / 50) }
        return out
    }

    static func parametric(_ lin: RGB, _ P: Parameters.Parametric, _ st: Settings) -> RGB {
        let sliders = parametricRegions.compactMap { key, region -> (String, Double)? in
            let v = st[key]
            return v != 0 ? (region, v) : nil
        }
        if sliders.isEmpty { return lin }
        var splits: [String: Double] = [:]
        for (key, name) in parametricSplits where st.has(key) { splits[name] = st[key] }
        var off = [Double](repeating: 0, count: P.knots.count)
        for (region, v) in sliders {
            let o = regionOffset(P, region, v, splits)
            for i in 0..<off.count { off[i] += o[i] }
        }
        return decode(rgbTone(encode(lin)) { clip($0 + interp($0, P.knots, off), 0, 1) })
    }

    static func curves(_ x: RGB, _ P: Parameters.Parametric, _ st: Settings) -> RGB {
        var lin = parametric(x, P, st)
        if let points = st.curves["ToneCurvePV2012"], !points.isEmpty { lin = pointCurve(lin, points) }
        for (ch, key) in ["ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"].enumerated() {
            if let points = st.curves[key], !points.isEmpty { lin = pointCurve(lin, points, channel: ch) }
        }
        return lin
    }

    // MARK: - Colour grading

    /// The range's curve with the Blending and Balance changes (measured values, interpolated, the
    /// two changes added).
    static func shaped(_ R: Parameters.GradeRange, _ st: Settings) -> [Double] {
        var W = R.base
        for (key, table) in [("ColorGradeBlending", R.blending), ("SplitToningBalance", R.balance)] {
            guard st.has(key), !table.isEmpty else { continue }
            let vals = table.keys.sorted()
            let v = clip(st[key], vals.first!, vals.last!)
            let lo = vals.filter { $0 <= v }.max()!
            let hi = vals.filter { $0 >= v }.min()!
            let a = table[lo]!, b = table[hi]!
            for i in 0..<W.count {
                let wv = lo == hi ? a[i] : a[i] + (b[i] - a[i]) * (v - lo) / (hi - lo)
                W[i] += wv - R.base[i]
            }
        }
        return W
    }

    /// The tint at a saturation as a blend of the fitted levels, linear to 0 below the first.
    static func satLevels(_ R: Parameters.GradeRange, _ sat: Double) -> [(Int, Double)] {
        let lv = R.levels.keys.sorted()
        if sat <= Double(lv.first!) { return [(lv.first!, sat / Double(lv.first!))] }
        if sat >= Double(lv.last!) { return [(lv.last!, sat / Double(lv.last!))] }
        let hi = lv.filter { Double($0) >= sat }.min()!
        let lo = lv.filter { Double($0) <= sat }.max()!
        if hi == lo { return [(lo, 1)] }
        let f = (sat - Double(lo)) / Double(hi - lo)
        return [(lo, 1 - f), (hi, f)]
    }

    static func grade(_ lin: RGB, _ P: Parameters.Grade, _ st: Settings) -> RGB {
        let x = encode(lin)
        var logg = RGB()
        var gain = RGB(repeating: 1)
        for (R, hk, sk, mid) in [(P.global, "ColorGradeGlobalHue", "ColorGradeGlobalSat", false), (P.midtone, "ColorGradeMidtoneHue", "ColorGradeMidtoneSat", true)] {
            let sat = st[sk]
            guard sat != 0 else { continue }
            let d = 2 * rgb(st[hk], 1, 1) - RGB(repeating: 1)
            let sig = pow(sat / 50, R.q)
            let A = mid ? shaped(R, st) : R.base
            for c in 0..<3 { logg[c] += sig * hat(x[c], A) * d[c] }
        }
        for (R, hk, sk) in [(P.shadow, "SplitToningShadowHue", "SplitToningShadowSaturation"), (P.highlight, "SplitToningHighlightHue", "SplitToningHighlightSaturation")] {
            let sat = st[sk]
            guard sat != 0 else { continue }
            let shapedW = shaped(R, st)
            let harm = harmonics(st[hk])
            for (level, f) in satLevels(R, sat) {
                let L = R.levels[level]!
                for c in 0..<3 {
                    let p = dot(harm, L.P[c])
                    let W = (0..<L.W.count).map { L.W[$0] + shapedW[$0] - R.base[$0] }
                    gain[c] += f * hat(x[c], W) * p
                }
            }
        }
        for (R, lk) in [(P.global, "ColorGradeGlobalLum"), (P.midtone, "ColorGradeMidtoneLum"), (P.shadow, "ColorGradeShadowLum"), (P.highlight, "ColorGradeHighlightLum")] {
            let v = st[lk]
            guard v != 0 else { continue }
            let s = v > 0 ? 1 : -1
            let c50 = R.luminance[50 * s]!, c100 = R.luminance[100 * s]!
            let L: [Double] = abs(v) <= 50 ? c50 : lerp(c50, c100, (abs(v) - 50) / 50)
            for c in 0..<3 { logg[c] += hat(x[c], L) * v / 100 }
        }
        return RGB(lin.x * exp(logg.x) * max(gain.x, 0), lin.y * exp(logg.y) * max(gain.y, 0), lin.z * exp(logg.z) * max(gain.z, 0))
    }

    // MARK: - Black & white

    static func blackAndWhite(_ lin: RGB, _ P: Parameters.BlackAndWhite, _ st: Settings) -> RGB {
        let (h, s, v) = hsv(lin)
        let hue = harmonics(h)
        let q = s.squareRoot()
        let sv = [q, s, s * s, s * v, q * v]
        var logg = 0.0
        for i in 0..<sv.count { for j in 0..<hue.count { logg += sv[i] * hue[j] * P.base[i * hue.count + j] } }
        let w = windowWeights(h, P.windows)
        let mf = [s, s * s, s.squareRoot(), s * v]
        for (ci, name) in colourNames.enumerated() {
            let a = st["GrayMixer" + name]
            if a != 0 {
                logg += w[ci] * (a / 100) * dot(mf, a > 0 ? P.mixer[ci].positive : P.mixer[ci].negative)
            }
        }
        let g = (lin * prophotoY).sum() * exp(logg)
        return RGB(repeating: g)
    }

    /// ConvertToGrayscale on a raw photo, where Lightroom also swaps in its monochrome look: the
    /// fitted default grey mix, the B&W mixer (GrayMixer*) on top as in `blackAndWhite`, then the
    /// look's tone curve on the sRGB-encoded grey. Input: the colour render (linear ProPhoto,
    /// display-referred, as `point` takes it). Takes the place of `blackAndWhite` for raw photos.
    /// `look`: one of Lightroom's B&W profiles by name ("B&W 11", "B&W Red Filter v2"), fitted as its
    /// own grey mix and curve; nil or a name not fitted gives Adobe Monochrome. `amount`: the
    /// profile's Amount (0...2): a blend from Adobe Monochrome to the look, extrapolated past 1. The
    /// look's own sliders (`Monochrome.Look.settings`) are the plan's, added to the photo's at the amount.
    public static func monochrome(_ lin: RGB, _ st: Settings, look: String? = nil, amount: Double = 1, _ P: Parameters = .fitted) -> RGB {
        let B = P.blackAndWhite
        var M = (base: P.monochrome.base, curve: P.monochrome.curve)
        if let look, let L = P.monochrome.looks[look] { M = (L.base, L.curve) }
        let knots = P.monochrome.curveKnots, mono = P.monochrome
        // Amount blends from Adobe Monochrome to the look and extrapolates past 1: with the look's
        // sliders fitted out (the plan adds them at the amount), this is closest to Camera Raw
        let la = clip(amount, 0, 2)
        let base = (0..<M.base.count).map { mono.base[$0] + la * (M.base[$0] - mono.base[$0]) }
        let curve = (0..<M.curve.count).map { mono.curve[$0] + la * (M.curve[$0] - mono.curve[$0]) }
        let (h, s, v) = hsv(lin)
        let hue = harmonics(h)
        let q = s.squareRoot()
        let sv = [q, s, s * s, s * v, q * v]
        var logg = 0.0
        for i in 0..<sv.count { for j in 0..<hue.count { logg += sv[i] * hue[j] * base[i * hue.count + j] } }
        let w = windowWeights(h, B.windows)
        let mf = [s, s * s, s.squareRoot(), s * v]
        for (ci, name) in colourNames.enumerated() {
            let a = st["GrayMixer" + name]
            if a != 0 {
                logg += w[ci] * (a / 100) * dot(mf, a > 0 ? mono.mixer[ci].positive : mono.mixer[ci].negative)
            }
        }
        let g = clip((lin * prophotoY).sum() * exp(logg), 0, 1)
        return RGB(repeating: srgbDecode(interp(srgbEncode(g), knots, curve)))
    }

    // MARK: - Mask geometry

    /// A linear gradient's alpha at `t`: 0 at its Zero point, 1 at Full (the pixel's projection on
    /// Zero → Full, in pixels). One measured profile for every direction and length.
    public static func linearMask(_ t: Double, _ P: Parameters = .fitted) -> Double {
        interp(clip(t, 0, 1), P.masks.t, P.masks.linear)
    }

    /// A CircularGradient's ellipse as the symmetric matrix C, the mask being p·C⁻¹·p ≤ 1 about the
    /// box centre; `halfWidth`, `halfHeight` the box half-sizes in pixels ((Right − Left)/2 · width,
    /// (Bottom − Top)/2 · height), `angle` its Angle in degrees (clockwise on screen, y down). Not a
    /// rotated box: Lightroom keeps C's trace and turns its anisotropy by twice the angle, with a
    /// cross term from the box, so Angle 90 equals 0 and ±45 are the same (exact on an Angle sweep).
    public static func radialEllipse(halfWidth wx: Double, halfHeight wy: Double, angle: Double) -> (xx: Double, xy: Double, yy: Double) {
        let s = wx * wx + wy * wy, d = wx * wx - wy * wy, e = 2 * wx * wy
        let phi = 2 * angle * .pi / 180
        let m = d * cos(phi) + e * sin(phi)
        return (s / 2 + m / 2 * cos(phi), m / 2 * sin(phi), s / 2 - m / 2 * cos(phi))
    }

    // MARK: - Whites, Blacks and Contrast, relative to the image

    /// The image statistics Whites, Blacks and Contrast follow, from the encoded luminance
    /// (`srgbEncode` of ProPhoto Y) of the picture before them.
    public struct ImageLevels: Equatable, Sendable {
        public var p1: Double
        public var p50: Double
        public var p999: Double
        public var mean: Double
        /// The frame's white that raised Whites on a colour mosaic follows (`RenderPlan.SceneLevels`):
        /// log2 of scene-linear luminance, not encoded (`ReferenceRenderer.frameWhite`); nil when not measured.
        public var white: Double?

        public init(p1: Double, p50: Double, p999: Double, mean: Double) {
            self.p1 = p1
            self.p50 = p50
            self.p999 = p999
            self.mean = mean
        }
    }

    /// `ImageLevels` of a picture's encoded luminance (`width` × `height`, row by row):
    /// box-averaged to about 64 pixels on its long edge (whole blocks only), then the 1st, 50th
    /// and 99.9th percentiles (linear between ranks) and the mean.
    public static func imageLevels(encodedLuminance E: [Double], width: Int, height: Int) -> ImageLevels {
        // Never coarser than the short side, so a thin picture keeps at least one row.
        let f = max(1, min(Int((Double(max(width, height)) / 64).rounded()), min(width, height)))
        let w = width / f, h = height / f
        var s = [Double](repeating: 0, count: w * h)
        for y in 0..<(h * f) {
            for x in 0..<(w * f) { s[(y / f) * w + x / f] += E[y * width + x] }
        }
        let n = Double(f * f)
        for i in s.indices { s[i] /= n }
        let mean = s.reduce(0, +) / Double(s.count)
        s.sort()
        func percentile(_ q: Double) -> Double {
            let r = q / 100 * Double(s.count - 1)
            let i = Int(r.rounded(.down)), j = min(i + 1, s.count - 1)
            return s[i] + (r - Double(i)) * (s[j] - s[i])
        }
        return ImageLevels(p1: percentile(1), p50: percentile(50), p999: percentile(99.9), mean: mean)
    }

    public enum ToneSlider: Sendable { case whites, blacks, contrast }

    /// Whites2012, Blacks2012 or Contrast2012 at `value` (-100...100) on encoded input `E`, for
    /// an image with `levels`. Whites and Blacks move a curve placed between the image's black and
    /// white levels; Contrast turns about a pivot set by the image's median and mean. Fitted at
    /// -100, -50, 50 and 100 on single-slider renders; between those (and 0, no change) the
    /// outputs blend linearly. Returns an encoded value in 0...1. Each was fitted alone: applied
    /// together, they are applied one after another.
    public static func toneLevel(_ E: Double, _ slider: ToneSlider, _ value: Double, levels L: ImageLevels, _ P: Parameters = .fitted) -> Double {
        if value == 0 { return E }
        let T = P.toneLevels
        let rows: [[Double]]
        switch slider {
        case .whites: rows = T.whites
        case .blacks: rows = T.blacks
        case .contrast: rows = T.contrast
        }
        func at(_ i: Int) -> Double {
            if i == 2 { return E }
            let x = rows[i < 2 ? i : i - 1]
            if slider == .contrast {
                let p = x[17] + x[18] * L.p50 + x[19] * L.mean
                return E + interp(clip(E - p, -1, 1), T.contrastKnots, Array(x[0..<17]))
            }
            let g = Array(x[0..<17])
            let t = interp(L.p1, T.blackKnots, Array(x[17..<23]))
            let s = interp(L.p999, T.whiteKnots, Array(x[23..<33]))
            let u = clip((E - t) / max(s - t, 0.05), -1, 2)
            var y = interp(clip(u, 0, 1), T.knots, g)
            if u > 1 { y += (u - 1) * (g[16] - g[15]) * 16 }
            if u < 0 { y += u * (g[1] - g[0]) * 16 }
            return clip(y, -0.1, 1.1)
        }
        let values = [-100.0, -50, 0, 50, 100]
        let v = clip(value, -100, 100)
        var i = 0
        while i < 3 && v >= values[i + 1] { i += 1 }
        let w = (v - values[i]) / (values[i + 1] - values[i])
        return clip((1 - w) * at(i) + w * at(i + 1), 0, 1)
    }

    /// Where a luminance range's value lies in luminance rank (the pixel's quantile in the image's
    /// luminance): values strictly between 0 and 1 move by the fitted shift (about −0.05), 0 and 1
    /// stay. Fitted on luminance-range renders of darks, mids and lights and on 14 photos.
    public static func luminanceRangeRank(_ value: Double, _ P: Parameters = .fitted) -> Double {
        value <= 0 || value >= 1 ? value : clip(value + P.masks.rankShift, 0, 1)
    }

    // MARK: Local adjustments
    // Fitted on full-frame masks at v = −1, −0.5, 0.5 and 1 (v as stored in XMP, −1…1), linear to
    // identity at 0.

    /// Rows fitted at v = −1, −0.5, 0.5, 1, with `zero` at 0, linearly interpolated at `v`.
    static func localRows(_ rows: [[Double]], _ v: Double, zero: [Double]) -> [Double] {
        let xs = [-1.0, -0.5, 0, 0.5, 1]
        let ys = [rows[0], rows[1], zero, rows[2], rows[3]]
        let v = clip(v, -1, 1)
        var i = 0
        while i < 3 && v >= xs[i + 1] { i += 1 }
        return lerp(ys[i], ys[i + 1], (v - xs[i]) / (xs[i + 1] - xs[i]))
    }

    /// A local Whites, Blacks or Contrast (LocalWhites2012 …, v in −1…1) on an sRGB-encoded value:
    /// e + D_v(e), clipped to 0…1. These are fixed curves, unlike the global sliders, which follow
    /// the image's levels. Whites and Blacks act on each channel (R, G, B encoded separately);
    /// Contrast is hue-preserving (`rgbTone` of the curve). Apply by mask before the global
    /// Whites/Blacks/Contrast.
    public static func localTone(_ e: Double, _ slider: ToneSlider, _ v: Double, _ P: Parameters = .fitted) -> Double {
        if v == 0 { return e }
        let L = P.locals
        let rows: [[Double]]
        switch slider {
        case .whites: rows = L.whites
        case .blacks: rows = L.blacks
        case .contrast: rows = L.contrast
        }
        let d = localRows(rows, v, zero: [Double](repeating: 0, count: L.knots.count))
        return clip(e + interp(e, L.knots, d), 0, 1)
    }

    /// LocalTemperature and LocalTint (each −1…1) as R, G, B log2 gains on scene-referred linear
    /// light (where Exposure multiplies); the two add in the log.
    public static func localWhiteBalanceGains(temperature: Double, tint: Double, _ P: Parameters = .fitted) -> [Double] {
        let z = [0.0, 0, 0]
        let a = localRows(P.locals.temperatureLog2Gains, temperature, zero: z)
        let b = localRows(P.locals.tintLog2Gains, tint, zero: z)
        return [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
    }

    /// LocalExposure2012 (−1…1) in EV of the global Exposure: fitted at −1, −0.5, 0.5 and 1
    /// (−5, −2, +2, +4.75 EV), linear between them and to 0.
    public static func localExposureEV(_ v: Double) -> Double {
        interp(clip(v, -1, 1), [-1, -0.5, 0, 0.5, 1], [-5, -2, 0, 2, 4.75])
    }

    /// LocalSaturation (−1…1) as the global Saturation value it renders as.
    public static func localSaturation(_ v: Double, _ P: Parameters = .fitted) -> Double {
        localRows(P.locals.saturation.map { [$0] }, v, zero: [0])[0]
    }

    /// Global Dehaze per unit of local Dehaze (local 0.3 ≈ global Dehaze 0.3 × 100 × this).
    public static func localDehazeScale(_ P: Parameters = .fitted) -> Double { P.locals.dehazeScale }

    /// A CircularGradient's alpha at normalised radius `distance` (√(p·C⁻¹·p), 1 on the ellipse):
    /// measured profiles at Feather 0, 25, 50 and 100 (0 a step at 1), linear in Feather between
    /// them. Midpoint, Roundness and Flipped change nothing in Version 2 masks.
    public static func radialMask(distance d: Double, feather: Double, _ P: Parameters = .fitted) -> Double {
        let fs = P.masks.feathers
        let f = clip(feather, fs.first!, fs.last!)
        var i = 0
        while i < fs.count - 2 && f >= fs[i + 1] { i += 1 }
        let w = (f - fs[i]) / (fs[i + 1] - fs[i])
        func profile(_ k: Int) -> Double { d > P.masks.d.last! ? 0 : interp(d, P.masks.d, P.masks.radial[k]) }
        return (1 - w) * profile(i) + w * profile(i + 1)
    }

    /// The exposure Lightroom adds for a camera make (EXIF Make; prefix match, case ignored), in EV,
    /// on top of the file's BaselineExposure: fitted per make (leave-one-photo-out error 0.12 EV
    /// rms); makes not fitted get the overall value. Image statistics did not predict it.
    public static func defaultExposure(make: String, _ P: Parameters = .fitted) -> Double {
        let m = make.trimmingCharacters(in: .whitespaces).lowercased()
        for (key, value) in P.defaultExposure.byMake.sorted(by: { $0.key < $1.key }) where m.hasPrefix(key.lowercased()) {
            return value
        }
        return P.defaultExposure.other
    }

    // MARK: - Composition

    public static let order = ["saturation", "hsl", "bw", "vibrance", "curves", "grade"]

    /// All point colour controls in `settings` on one linear ProPhoto RGB colour. `raw`: the photo
    /// is a RAW, whose black and white uses the fitted monochrome treatment (`monochrome`).
    public static func point(_ st: Settings, _ input: RGB, raw: Bool = false, look: String? = nil, lookAmount: Double = 1, _ P: Parameters = .fitted) -> RGB {
        PointModel(st, raw: raw, look: look, lookAmount: lookAmount, P).apply(input)
    }

    /// `point` stage by stage, as fitted: the definition `PointModel` is checked against.
    static func pointByStage(_ st: Settings, _ input: RGB, raw: Bool = false, look: String? = nil, lookAmount: Double = 1, _ P: Parameters = .fitted) -> RGB {
        var lin = input
        let grey = st["ConvertToGrayscale"] != 0
        for stage in order {
            switch stage {
            case "hsl" where !grey: lin = hsl(lin, P.hsl, st)
            case "bw" where grey: lin = raw ? monochrome(lin, st, look: look, amount: lookAmount, P) : blackAndWhite(lin, P.blackAndWhite, st)
            case "vibrance" where st["Vibrance"] != 0: lin = vibrance(lin, P.presence, st["Vibrance"])
            case "saturation" where st["Saturation"] != 0: lin = saturation(lin, P.presence, st["Saturation"])
            case "curves": lin = curves(lin, P.parametric, st)
            case "grade": lin = grade(lin, P.grade, st)
            default: break
            }
        }
        return lin
    }

    /// Exposure on a rendered image: out = T(2^ev · U(lin)), U the fitted display → scene curve and
    /// T its inverse, both hue-preserving.
    public static func exposure(_ lin: RGB, _ ev: Double, _ P: Parameters = .fitted) -> RGB {
        let kn = P.exposure.knots, U = P.exposure.displayToScene
        let X = rgbTone(lin) { interp($0, kn, U) } * pow(2, ev)
        let top = U[U.count - 1]
        return rgbTone(RGB(clip(X.x, 0, top), clip(X.y, 0, top), clip(X.z, 0, top))) { interp($0, U, kn) }
    }

    // MARK: - Profile (camera RGB → linear ProPhoto)

    static let illuminantKelvin: [Int: Double] = [
        17: 2856, 21: 6504, 20: 5503, 23: 5003, 1: 5500, 2: 4200, 3: 2850, 10: 6000, 11: 7500, 12: 6400, 13: 5000, 14: 4150, 15: 3450,
    ]
    static let prophotoToXYZ = Matrix3([0.7976749, 0.1351917, 0.0313534, 0.2880402, 0.7118741, 0.0000857, 0.0, 0.0, 0.8252100])
    static let bradford = Matrix3([0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296])
    static let d50 = RGB(0.9642, 1.0, 0.8249)

    /// Camera RGB → linear ProPhoto (D50): the colour matrices interpolated at the as-shot white by
    /// inverse colour temperature, the white mapped to D50 (Bradford), the neutral landing at Y = 1.
    public static func cameraToProPhoto(_ tags: FittedCameraTags) -> Matrix3 {
        let cm1 = Matrix3(tags.colorMatrix1)
        let cm2 = tags.colorMatrix2.map(Matrix3.init) ?? cm1
        let t1 = illuminantKelvin[tags.calibrationIlluminant1 ?? 17] ?? 2856
        let t2 = illuminantKelvin[tags.calibrationIlluminant2 ?? 21] ?? 6504
        let n = RGB(tags.asShotNeutral[0], tags.asShotNeutral[1], tags.asShotNeutral[2])
        var cm = cm2
        for _ in 0..<6 {
            let white = cm.inverse * n
            let sum = white.sum()
            let x = white.x / sum, y = white.y / sum
            let k = (x - 0.3320) / (y - 0.1858)
            let t = clip(-449 * k * k * k + 3525 * k * k - 6823.3 * k + 5520.33, min(t1, t2), max(t1, t2))
            let w = t1 != t2 ? (1 / t - 1 / t2) / (1 / t1 - 1 / t2) : 1
            cm = cm1 * w + cm2 * (1 - w)
        }
        let camToXYZ = cm.inverse
        let white = camToXYZ * n
        let s = bradford * (white / white.y), d = bradford * d50
        let M = prophotoToXYZ.inverse * bradford.inverse * Matrix3.diagonal(d / s) * bradford * camToXYZ
        return M * (1 / (M * n).y)
    }

    /// Bilinear over hue nodes (periodic) × saturation nodes: hue shift, log saturation scale, log
    /// value scale per node.
    static func hueSatMap(_ lin: RGB, _ M: Parameters.ProfileMap) -> RGB {
        let (h, s, v) = hsv(lin)
        let nh = M.hueNodes, ns = M.satNodes
        let fh = mod(h, 360) / 360 * Double(nh)
        let i0 = Int(mod(fh.rounded(.down), Double(nh)))
        let a = fh - fh.rounded(.down)
        let fs = clip(s, 0, 1) * Double(ns - 1)
        let j0 = Int(clip(fs.rounded(.down), 0, Double(ns - 2)))
        let b = fs - Double(j0)
        var acc = RGB()
        for (di, wa) in [(0, 1 - a), (1, a)] {
            for (dj, wb) in [(0, 1 - b), (1, b)] {
                let node = ((i0 + di) % nh) * ns + (j0 + dj)
                for c in 0..<3 { acc[c] += wa * wb * M.map[c][node] }
            }
        }
        return rgb(h + acc.x, clip(s * exp(acc.y), 0, 1), v * exp(acc.z))
    }

    /// Camera RGB (highlights already reconstructed by the RAW developer) → linear ProPhoto,
    /// display-referred, with exposure before the profile.
    public static func profile(_ settings: FittedProfileSettings, _ cameraRGB: RGB, _ P: Parameters = .fitted) -> RGB {
        let M = cameraToProPhoto(settings.tags)
        var lin = M * cameraRGB
        let ev = (settings.tags.baselineExposure ?? 0) + settings.exposure + settings.offset
        lin = hueSatMap(lin, P.profile.standard) * pow(2, ev)
        let curve: [Double]
        switch settings.look {
        case .standard:
            curve = P.profile.standard.curve
        case .color:
            lin = hueSatMap(lin, P.profile.colorLook)
            curve = P.profile.colorLook.curve
        }
        return rgbTone(RGB(max(lin.x, 0), max(lin.y, 0), max(lin.z, 0))) { interp($0, P.profile.curveKnots, curve) }
    }

    // MARK: - Lens corrections and transform
    // Coordinates are normalised: (pixel − centre) / half-diagonal, centre = ((W − 1) / 2, (H − 1) / 2).

    /// Manual lens vignetting: the gain in scene-linear light at normalised radius r.
    public static func vignetteGain(radius r: Double, amount: Double, midpoint: Double, _ P: Parameters = .fitted) -> Double {
        let L = P.lens
        let a = min(abs(amount), L.vignetteAmounts.last!)
        let terms = L.vignetteCoefficients[0][0].count
        var p = 1.0
        for j in 0..<terms {
            let perMid = (0..<L.vignetteMidpoints.count).map { i in interp(a, L.vignetteAmounts, L.vignetteCoefficients[i].map { $0[j] }) }
            p += interp(midpoint, L.vignetteMidpoints, perMid) * pow(r, Double(2 * (j + 1)))
        }
        return amount == 0 ? 1 : pow(p, amount > 0 ? 1 : -1)
    }

    /// Post-crop vignette (Style 1, highlight priority): its strength w (0...1) at (u, v), the position
    /// as a signed fraction of the frame from the centre (-0.5...0.5).
    public static func postCropVignetteWeight(u: Double, v: Double, midpoint: Double, feather: Double, roundness: Double, _ P: Parameters = .fitted) -> Double {
        let V = P.postCropVignette
        let d = (2 * u * 2 * u + 2 * v * 2 * v).squareRoot() / 2.0.squareRoot()
        var m = clip(midpoint, 0, 100)
        let f = clip(feather, 0, 100), r = clip(roundness, -100, 100)
        if r < 0 { m += (100 - m) * pow(-r / 100, V.roundnessPower) }
        let step = V.grid[1] - V.grid[0], last = V.grid.count - 2
        let mi = min(Int((m / step).rounded(.down)), last), fi = min(Int((f / step).rounded(.down)), last)
        let tm = m / step - Double(mi), tf = f / step - Double(fi)
        let radii = (0..<V.levels.count).map { j -> Double in
            let a = (1 - tf) * V.radii[mi][fi][j] + tf * V.radii[mi][fi + 1][j]
            let b = (1 - tf) * V.radii[mi + 1][fi][j] + tf * V.radii[mi + 1][fi + 1][j]
            return (1 - tm) * a + tm * b
        }
        return interp(d, radii, V.levels)
    }

    /// Post-crop vignette darkening (amount < 0) as a change in rendered exposure: apply T(2^ev * U(x))
    /// after the tone curve. 0 for amount >= 0 (see `postCropVignetteWhiteBlend`).
    public static func postCropVignette(u: Double, v: Double, amount: Double, midpoint: Double, feather: Double, roundness: Double, _ P: Parameters = .fitted) -> Double {
        let a = clip(-amount / 100, 0, 1)
        let w = postCropVignetteWeight(u: u, v: v, midpoint: midpoint, feather: feather, roundness: roundness, P)
        return P.postCropVignette.k * log2(max(1 - a * w, pow(2, -12)))
    }

    /// Post-crop vignette lightening (amount > 0): the fraction t of the way to white,
    /// y' = y + (1 - y) * t in linear light. 0 for amount <= 0.
    public static func postCropVignetteWhiteBlend(u: Double, v: Double, amount: Double, midpoint: Double, feather: Double, roundness: Double, _ P: Parameters = .fitted) -> Double {
        let a = clip(amount / 100, 0, 1)
        let w = postCropVignetteWeight(u: u, v: v, midpoint: midpoint, feather: feather, roundness: roundness, P)
        return 1 - pow(1 - a * w, P.postCropVignette.kLight)
    }

    /// Manual distortion: the normalised source point that output point `dst` samples.
    public static func distortionSource(_ dst: SIMD2<Double>, amount: Double, _ P: Parameters = .fitted) -> SIMD2<Double> {
        let s = 1 + amount * (amount > 0 ? P.lens.distortionPositive : P.lens.distortionNegative)
        let r2 = (dst * dst).sum()
        return dst * (s + (1 - s) * r2)
    }

    /// The manual distortion as a radial polynomial, pulling from an output position to the source,
    /// radii normalised so the developed image's corner is 1:
    /// r_src = scale · r · (1 + k1 r² + k2 r⁴ + k3 r⁶), returned as [scale, k1, k2, k3]. This is
    /// the fitted closed form exactly (it keeps the corners fixed, so scale ≠ 1 away from 0 and
    /// k2 = k3 = 0); measured against the renders it is within 0.35 px at 1024 px.
    public static func manualDistortion(amount: Double, _ P: Parameters = .fitted) -> [Double] {
        let s = 1 + amount * (amount > 0 ? P.lens.distortionPositive : P.lens.distortionNegative)
        return [s, (1 - s) / s, 0, 0]
    }

    /// Manual lens vignetting: the gain on scene-linear light at a radius normalised so the corner
    /// is 1. Slider values as in the XMP (VignetteAmount, VignetteMidpoint).
    public static func lensVignette(amount: Double, midpoint: Double, radius: Double, _ P: Parameters = .fitted) -> Double {
        vignetteGain(radius: radius, amount: amount, midpoint: midpoint, P)
    }

    /// The transform sliders (XMP values; scale 100 is no change) as a row-major 3 × 3 homography from
    /// an output position (0…1 over the frame) to a source position (0…1 over the developed image),
    /// before crop, for an image of width / height = imageAspect.
    public static func perspective(vertical: Double = 0, horizontal: Double = 0, rotate: Double = 0, scale: Double = 100, aspect: Double = 0,
                                   x: Double = 0, y: Double = 0, imageAspect: Double, focalLength35mm: Double? = nil, _ P: Parameters = .fitted) -> [Double] {
        let st = FittedSettings([
            "PerspectiveVertical": vertical, "PerspectiveHorizontal": horizontal, "PerspectiveRotate": rotate, "PerspectiveScale": scale,
            "PerspectiveAspect": aspect, "PerspectiveX": x, "PerspectiveY": y,
        ])
        let hd = (imageAspect * imageAspect + 1).squareRoot() / 2
        let N = Matrix3([imageAspect / hd, 0, -0.5 * imageAspect / hd, 0, 1 / hd, -0.5 / hd, 0, 0, 1])
        let H = N.inverse * perspectiveMatrix(st, P, imageAspect: imageAspect, focalLength35mm: focalLength35mm) * N
        // A combined tilt on an ultrawide can put the corner behind the camera.
        // Keep the centre's positive depth in that case, even at a pole.
        let divisor = H[2, 2] > 1e-6 ? H[2, 2] : 1
        return H.m.map { $0 / divisor }
    }

    /// Points are centred and measured in half diagonals. The calibration grid is 3:2.
    public static func perspectiveMatrix(_ st: Settings, _ P: Parameters = .fitted, imageAspect: Double = 1.5, focalLength35mm: Double? = nil) -> Matrix3 {
        // A single tilt in the direction of the combined controls. Only that axis
        // foreshortens. Use the angle of view, so a phone and a full-frame lens
        // framing the same scene produce the same transform.
        let h = st["PerspectiveHorizontal"], v = st["PerspectiveVertical"]
        let r = hypot(h, v)
        var K = Matrix3.identity
        if r > 0 {
            let f = focalLength35mm.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 35
            // Longer lenses traverse a smaller angle for the same edit.
            let d = 0.006 * r * min(1, 50 / f)
            let along = 1 / ((1 + d) * hypot(1 - d, d * (f / hypot(18.0, 12.0))))
            let x = h / r, y = v / r
            K[0, 0] += (along - 1) * x * x
            K[0, 1] = (along - 1) * x * y
            K[1, 0] = K[0, 1]
            K[1, 1] += (along - 1) * y * y
            K[2, 0] = along * d * x
            K[2, 1] = along * d * y
        }
        let t = st["PerspectiveRotate"] * .pi / 180
        let R = Matrix3([cos(t), sin(t), 0, -sin(t), cos(t), 0, 0, 0, 1])
        let av = st["PerspectiveAspect"]
        // Aspect changes the ratio of the two axes while preserving area.
        let stretch = sqrt(1 + 0.002 * abs(av))
        let a = av < 0 ? 1 / stretch : stretch
        let sc = 100.0 / (st.has("PerspectiveScale") ? st["PerspectiveScale"] : 100)
        let A = Matrix3.diagonal(RGB(sc * a, sc / a, 1))
        var T = Matrix3.identity
        // The same frame fraction on each axis, normalized by the shorter side.
        T[0, 2] = -0.009 * max(imageAspect, 1) * st["PerspectiveX"]
        T[1, 2] = 0.009 * max(1 / imageAspect, 1) * st["PerspectiveY"]
        // Output to source. Shift the pivot in the output frame before scaling
        // and tilting. The tilt's depth depends on that scaled displacement.
        return R * K * A * T
    }
}

/// Develop settings by their XMP names: numbers (absent means 0) and point curves (flattened
/// input/output pairs, 0...255).
public struct FittedSettings: Sendable, Equatable {
    public var numbers: [String: Double]
    public var curves: [String: [Double]]

    public init(_ numbers: [String: Double] = [:], curves: [String: [Double]] = [:]) {
        self.numbers = numbers
        self.curves = curves
    }

    public subscript(_ key: String) -> Double { numbers[key] ?? 0 }

    public func has(_ key: String) -> Bool { numbers[key] != nil }
}

/// The DNG colour tags the profile stage reads.
public struct FittedCameraTags: Sendable, Equatable {
    public var colorMatrix1: [Double]
    public var colorMatrix2: [Double]?
    public var calibrationIlluminant1: Int?
    public var calibrationIlluminant2: Int?
    public var asShotNeutral: [Double]
    public var baselineExposure: Double?

    public init(colorMatrix1: [Double], colorMatrix2: [Double]? = nil, calibrationIlluminant1: Int? = nil, calibrationIlluminant2: Int? = nil,
                asShotNeutral: [Double], baselineExposure: Double? = nil) {
        self.colorMatrix1 = colorMatrix1
        self.colorMatrix2 = colorMatrix2
        self.calibrationIlluminant1 = calibrationIlluminant1
        self.calibrationIlluminant2 = calibrationIlluminant2
        self.asShotNeutral = asShotNeutral
        self.baselineExposure = baselineExposure
    }
}

public struct FittedProfileSettings: Sendable, Equatable {
    public enum Look: Sendable, Equatable { case standard, color }
    public var tags: FittedCameraTags
    public var look: Look
    /// Exposure in EV, applied before the profile.
    public var exposure: Double
    /// A per-camera exposure offset in EV.
    public var offset: Double

    public init(tags: FittedCameraTags, look: Look = .color, exposure: Double = 0, offset: Double = 0) {
        self.tags = tags
        self.look = look
        self.exposure = exposure
        self.offset = offset
    }
}

/// A 3 × 3 matrix, row-major.
public struct Matrix3: Sendable, Equatable {
    public var m: [Double]

    public init(_ m: [Double]) {
        precondition(m.count == 9)
        self.m = m
    }

    public static let identity = Matrix3([1, 0, 0, 0, 1, 0, 0, 0, 1])

    public static func diagonal(_ d: SIMD3<Double>) -> Matrix3 { Matrix3([d.x, 0, 0, 0, d.y, 0, 0, 0, d.z]) }

    public subscript(_ r: Int, _ c: Int) -> Double {
        get { m[r * 3 + c] }
        set { m[r * 3 + c] = newValue }
    }

    public static func * (a: Matrix3, b: Matrix3) -> Matrix3 {
        var out = [Double](repeating: 0, count: 9)
        for r in 0..<3 { for c in 0..<3 { out[r * 3 + c] = a[r, 0] * b[0, c] + a[r, 1] * b[1, c] + a[r, 2] * b[2, c] } }
        return Matrix3(out)
    }

    public static func * (a: Matrix3, v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(a[0, 0] * v.x + a[0, 1] * v.y + a[0, 2] * v.z, a[1, 0] * v.x + a[1, 1] * v.y + a[1, 2] * v.z, a[2, 0] * v.x + a[2, 1] * v.y + a[2, 2] * v.z)
    }

    public static func * (a: Matrix3, k: Double) -> Matrix3 { Matrix3(a.m.map { $0 * k }) }

    public static func + (a: Matrix3, b: Matrix3) -> Matrix3 { Matrix3((0..<9).map { a.m[$0] + b.m[$0] }) }

    public var inverse: Matrix3 {
        let a = self
        let c00 = a[1, 1] * a[2, 2] - a[1, 2] * a[2, 1]
        let c01 = a[1, 2] * a[2, 0] - a[1, 0] * a[2, 2]
        let c02 = a[1, 0] * a[2, 1] - a[1, 1] * a[2, 0]
        let det = a[0, 0] * c00 + a[0, 1] * c01 + a[0, 2] * c02
        let inv = [
            c00, a[0, 2] * a[2, 1] - a[0, 1] * a[2, 2], a[0, 1] * a[1, 2] - a[0, 2] * a[1, 1],
            c01, a[0, 0] * a[2, 2] - a[0, 2] * a[2, 0], a[0, 2] * a[1, 0] - a[0, 0] * a[1, 2],
            c02, a[0, 1] * a[2, 0] - a[0, 0] * a[2, 1], a[0, 0] * a[1, 1] - a[0, 1] * a[1, 0],
        ]
        return Matrix3(inv.map { $0 / det })
    }
}

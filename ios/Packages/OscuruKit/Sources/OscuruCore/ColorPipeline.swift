import Foundation

/// The point operations of the pipeline, evaluated in display-referred (gamma-encoded) Display P3:
///
///     matrix  calibration of the primaries, on linear light (in the engine, before the rest)
///     tone    per channel: dehaze veil → blacks / whites → contrast → highlights (+) / shadows (−)
///             → master curve → channel curve
///     colour  shadow tint → HSL ranges → vibrance → saturation → colour grading
///
/// The renderer does not run this per pixel. It applies `toneTables` as a 1D table per channel and
/// `colorCube` as a 3D table, both in Display P3, so what the tests check here is exactly what
/// reaches the photo. Exposure, white balance, the recovering directions of highlights and
/// shadows, and everything that needs neighbouring pixels happen in the engine.
public enum ColorPipeline {
    /// Fine enough that a lookup needs no interpolation between entries.
    public static let toneTableSize = 1024
    public static let cubeSize = 33

    /// Centres of the eight HSL ranges, in degrees around the colour wheel.
    public static let rangeHues: [Double] = [0, 30, 60, 120, 180, 240, 270, 300]

    /// Display P3 luma.
    public static func luma(_ r: Double, _ g: Double, _ b: Double) -> Double {
        0.229 * r + 0.6917 * g + 0.0793 * b
    }

    static func clamp01(_ value: Double) -> Double { value < 0 ? 0 : value > 1 ? 1 : value }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ value: Double) -> Double {
        let t = clamp01((value - edge0) / (edge1 - edge0))
        return t * t * (3 - 2 * t)
    }

    /// A smooth curve through the control points that never overshoots between them
    /// (monotone cubic, Fritsch–Carlson). Flat before the first point and after the last.
    public static func curve(_ points: [[Double]]) -> @Sendable (Double) -> Double {
        let n = points.count
        let xs = points.map { $0[0] }
        let ys = points.map { $0[1] }
        var slopes: [Double] = []
        for i in 0..<(n - 1) { slopes.append((ys[i + 1] - ys[i]) / (xs[i + 1] - xs[i])) }
        var tangents = [Double](repeating: 0, count: n)
        tangents[0] = slopes[0]
        tangents[n - 1] = slopes[n - 2]
        if n > 2 {
            for i in 1..<(n - 1) { tangents[i] = slopes[i - 1] * slopes[i] <= 0 ? 0 : (slopes[i - 1] + slopes[i]) / 2 }
        }
        for i in 0..<(n - 1) {
            if slopes[i] == 0 {
                tangents[i] = 0
                tangents[i + 1] = 0
                continue
            }
            let a = tangents[i] / slopes[i]
            let b = tangents[i + 1] / slopes[i]
            let length = a * a + b * b
            if length > 9 {
                let scale = 3 / length.squareRoot()
                tangents[i] = scale * a * slopes[i]
                tangents[i + 1] = scale * b * slopes[i]
            }
        }
        let finalTangents = tangents
        return { x in
            if x <= xs[0] { return ys[0] }
            if x >= xs[n - 1] { return ys[n - 1] }
            var i = 0
            while x > xs[i + 1] { i += 1 }
            let h = xs[i + 1] - xs[i]
            let t = (x - xs[i]) / h
            let t2 = t * t
            let t3 = t2 * t
            let value =
                (2 * t3 - 3 * t2 + 1) * ys[i] + (t3 - 2 * t2 + t) * h * finalTangents[i] + (-2 * t3 + 3 * t2) * ys[i + 1]
                + (t3 - t2) * h * finalTangents[i + 1]
            return clamp01(value)
        }
    }

    /// The basic tone controls as one function of a channel value, before any curves.
    public static func basicTone(_ develop: Develop) -> @Sendable (Double) -> Double {
        let veil = develop["Dehaze"] / 100
        let black = develop["Blacks2012"] / 100 * 0.2
        let white = develop["Whites2012"] / 100 * 0.2
        let contrast = develop["Contrast2012"] / 100
        // Only the directions that do not recover detail are point operations; the others are local.
        let brighten = develop["Highlights2012"] > 0 ? develop["Highlights2012"] / 100 * 0.12 : 0
        let deepen = develop["Shadows2012"] < 0 ? develop["Shadows2012"] / 100 * 0.12 : 0
        return { input in
            var x = input
            if veil > 0 {
                let floor = 0.12 * veil
                x = (x - floor) / (1 - floor)
            } else if veil < 0 {
                x = x * (1 + 0.3 * veil) - 0.3 * veil * 0.85
            }
            if black != 0 { x += black * pow(1 - clamp01(x), 3) }
            if white != 0 { x += white * pow(clamp01(x), 3) }
            x = clamp01(x)
            if contrast > 0 {
                let t = 2 * x - 1
                let shaped = 1 - pow(1 - abs(t), 1 + contrast)
                x = 0.5 + 0.5 * (t < 0 ? -shaped : shaped)
            } else if contrast < 0 {
                x = 0.5 + (x - 0.5) * (1 + 0.5 * contrast)
            }
            if brighten != 0 { x += brighten * 6.75 * x * x * (1 - x) }
            if deepen != 0 { x += deepen * 6.75 * x * (1 - x) * (1 - x) }
            return clamp01(x)
        }
    }

    static func toneIsIdentity(_ state: EditingState) -> Bool {
        let d = state.develop
        return d["Blacks2012"] == 0 && d["Whites2012"] == 0 && d["Contrast2012"] == 0 && d["Highlights2012"] <= 0 && d["Shadows2012"] >= 0
            && d["Dehaze"] == 0 && parametricIsIdentity(d) && DevelopSpecs.curves.allSatisfy(d.isIdentityCurve)
    }

    static func parametricIsIdentity(_ develop: Develop) -> Bool {
        ["ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights"].allSatisfy { develop[$0] == 0 }
    }

    /// The parametric curve: each of its four regions, between the splits, raised or lowered by
    /// a smooth bump that is zero at black and white.
    public static func parametricCurve(_ develop: Develop) -> @Sendable (Double) -> Double {
        let splits = [0, develop["ParametricShadowSplit"] / 100, develop["ParametricMidtoneSplit"] / 100, develop["ParametricHighlightSplit"] / 100, 1]
        let amounts = ["ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights"].map { develop[$0] / 100 * 0.25 }
        return { x in
            var y = x
            for region in 0..<4 where amounts[region] != 0 {
                // Each bump spans its region and half of each neighbour.
                let low = region == 0 ? 0 : (splits[region - 1] + splits[region]) / 2
                let high = region == 3 ? 1 : (splits[region + 1] + splits[region + 2]) / 2
                guard x > low, x < high else { continue }
                let t = (x - low) / (high - low)
                y += amounts[region] * sin(.pi * t) * sin(.pi * t) * Swift.min(1, x * 8) * Swift.min(1, (1 - x) * 8)
            }
            return clamp01(y)
        }
    }

    /// The whole tone stage as three 1D tables (red, green, blue interleaved), or nil when it
    /// changes nothing. Entry i is the output for input i / (size − 1).
    public static func toneTables(_ state: EditingState, size: Int = toneTableSize) -> [Float]? {
        if toneIsIdentity(state) { return nil }
        let tone = toneStage(state)
        var table = [Float](repeating: 0, count: size * 3)
        for i in 0..<size {
            let output = tone(Double(i) / Double(size - 1))
            for channel in 0..<3 { table[i * 3 + channel] = Float(output[channel]) }
        }
        return table
    }

    /// The whole tone stage: one input value to red, green and blue.
    static func toneStage(_ state: EditingState) -> @Sendable (Double) -> [Double] {
        let basic = basicTone(state.develop)
        let parametric = parametricCurve(state.develop)
        let master = curve(unitCurve(state.develop.curve("ToneCurvePV2012")))
        let channels = ["ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"].map { curve(unitCurve(state.develop.curve($0))) }
        return { input in
            let shared = master(parametric(basic(input)))
            return channels.map { $0(shared) }
        }
    }

    /// A Camera Raw curve (0–255) on the 0–1 scale the tables use.
    static func unitCurve(_ points: [[Double]]) -> [[Double]] { points.map { [$0[0] / 255, $0[1] / 255] } }

    // MARK: Base curve

    /// Where Oscuru's base curve stops being the identity, in linear light (1 is the decoder's white).
    public static let baseCurveKnee = 0.75
    /// The brightest linear value the base curve table covers; anything brighter is white.
    public static let baseCurveMaximum = 8.0
    public static let baseCurveTableSize = 4096

    /// Oscuru's base curve for RAW files: from the scene-linear light the RAW decoder measures to
    /// display light, per channel. Up to `baseCurveKnee` it is the identity: the light exactly as
    /// the sensor measured it, with no lift, toe or contrast. Above, it rolls off smoothly towards
    /// white, starting with the same slope so there is no visible joint, so bright highlights
    /// compress instead of clipping. That is all it does; every other choice about the look is
    /// made in the conversation.
    public static func baseCurve(_ x: Double) -> Double {
        if x <= baseCurveKnee { return Swift.max(0, x) }
        let room = 1 - baseCurveKnee
        return baseCurveKnee + room * (1 - exp(-(x - baseCurveKnee) / room))
    }

    /// The sRGB (and Display P3) transfer function, extended past 1 for values brighter than white.
    public static func encode(_ linear: Double) -> Double {
        linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
    }

    public static func decode(_ encoded: Double) -> Double {
        encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
    }

    /// The upper end of the base curve table's input, in encoded (extended Display P3) values.
    public static var baseCurveDomain: Double { encode(baseCurveMaximum) }

    /// The base curve as a table for Core Image's colour curves, applied in extended Display P3:
    /// `size` entries evenly spaced over encoded input 0...`baseCurveDomain`, the same value for
    /// red, green and blue, encoded output. Encoded steps are fine in the shadows, where linear
    /// steps would band.
    public static func baseCurveTable(size: Int = baseCurveTableSize) -> [Float] {
        let domain = baseCurveDomain
        var table = [Float](repeating: 0, count: size * 3)
        for i in 0..<size {
            let input = decode(Double(i) / Double(size - 1) * domain)
            let value = Float(encode(baseCurve(input)))
            for channel in 0..<3 { table[i * 3 + channel] = value }
        }
        return table
    }

    // MARK: Local adjustments

    /// The tone part of a local adjustment as one function of an encoded (display) channel value:
    /// exposure in linear light (brightening keeps white at white, so it never clips hard), then
    /// dehaze and contrast as in the global tone stage, then highlights and shadows as gentle bends.
    public static func localTone(_ local: Develop) -> @Sendable (Double) -> Double {
        let ev = local["LocalExposure2012"]
        let gain = pow(2, ev)
        var tone = Develop.photo
        try! tone.set(
            [
                "Contrast2012": .number(local["LocalContrast2012"]), "Dehaze": .number(local["LocalDehaze"]),
                "Whites2012": .number(local["LocalWhites2012"]), "Blacks2012": .number(local["LocalBlacks2012"]),
            ], path: "local")
        let basic = basicTone(tone)
        let highlights = local["LocalHighlights2012"] / 100 * 0.12
        let shadows = local["LocalShadows2012"] / 100 * 0.12
        return { input in
            var x = decode(clamp01(input))
            x = ev > 0 ? 1 - pow(1 - x, gain) : x * gain
            var v = basic(encode(x))
            if highlights != 0 { v += highlights * 6.75 * v * v * (1 - v) }
            if shadows != 0 { v += shadows * 6.75 * v * (1 - v) * (1 - v) }
            return clamp01(v)
        }
    }

    /// `localTone` followed by a local adjustment's curves (master, then each channel), as a table
    /// like the tone stage's (red, green, blue interleaved), or nil when it changes nothing.
    public static func localToneTable(_ local: Develop, size: Int = toneTableSize) -> [Float]? {
        let keys = ["LocalExposure2012", "LocalContrast2012", "LocalHighlights2012", "LocalShadows2012", "LocalDehaze", "LocalWhites2012", "LocalBlacks2012"]
        if keys.allSatisfy({ local[$0] == 0 }) && DevelopSpecs.curves.allSatisfy(local.isIdentityCurve) { return nil }
        let tone = localTone(local)
        let master = curve(unitCurve(local.curve("ToneCurvePV2012")))
        let channels = ["ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"].map { curve(unitCurve(local.curve($0))) }
        var table = [Float](repeating: 0, count: size * 3)
        for i in 0..<size {
            let shared = master(tone(Double(i) / Double(size - 1)))
            for channel in 0..<3 { table[i * 3 + channel] = Float(channels[channel](shared)) }
        }
        return table
    }

    /// The colour part of a local adjustment, on encoded Display P3: every hue turned by `hue`
    /// degrees, hues pulled toward the centre of the mask's colour range by `uniformity`, then its
    /// colour ranges and grade as the photo's own colour stage does them, then a wash of the toning
    /// colour. Each keeps luma.
    public static func localColor(_ adjustment: LocalAdjustment, withStage: Bool = true) -> ((inout Double, inout Double, inout Double) -> Void)? {
        let turn = adjustment.develop["LocalHue"]
        let uniformity = adjustment.develop["LocalUniformity"] / 100
        let centre = uniformity > 0 ? adjustment.mask.color?.hue : nil
        let stage = adjustment.colorIsIdentity || !withStage ? nil : ColorStage(adjustment.develop)
        let wash = adjustment.develop["LocalToningSaturation"] / 100
        // The toning colour at unit luma: what a pixel is pulled toward, scaled to its own luma.
        var toning = [1.0, 0.0, 0.0]
        if wash > 0 {
            var (tr, tg, tb) = (1.0, 0.0, 0.0)
            setHue(&tr, &tg, &tb, adjustment.develop["LocalToningHue"])
            let unit = luma(tr, tg, tb)
            toning = [tr / unit, tg / unit, tb / unit]
        }
        if turn == 0 && centre == nil && stage == nil && wash == 0 { return nil }
        return { r, g, b in
            let high = Swift.max(r, g, b)
            let chroma = high - Swift.min(r, g, b)
            if chroma > 1e-5, turn != 0 || centre != nil {
                var hue = ColorPipeline.hue(r, g, b, max: high, chroma: chroma)
                hue += turn
                if let centre {
                    // Signed shortest way round the wheel to the centre; near-greys have no reliable hue.
                    let away = (hue - centre + 540).truncatingRemainder(dividingBy: 360) - 180
                    hue -= away * uniformity * smoothstep(0.04, 0.25, chroma / high) * smoothstep(0.02, 0.12, high)
                }
                setHue(&r, &g, &b, hue)
            }
            stage?.apply(&r, &g, &b)
            if wash > 0 {
                let y = luma(r, g, b)
                r += (toning[0] * y - r) * wash
                g += (toning[1] * y - g) * wash
                b += (toning[2] * y - b) * wash
            }
            r = clamp01(r)
            g = clamp01(g)
            b = clamp01(b)
        }
    }

    /// A creative profile as a 3D table over ProPhoto RGB encoded with gamma 1.8 (ROMM RGB), laid out
    /// like `colorCube`, or nil when its tables are not at hand. Cached, as photos re-render often.
    public static func profileCube(_ profile: CreativeProfile, size: Int = cubeSize) -> [Float]? {
        guard let tables = profile.tables else { return nil }
        let key = "\(tables) \(profile.amount) \(size)"
        if let hit = profileCubes.withLock({ $0[key] }) { return hit }
        guard let transform = profile.transform else { return nil }
        var cube = [Float](repeating: 1, count: size * size * size * 4)
        let step = 1 / Double(size - 1)
        var offset = 0
        for blue in 0..<size {
            for green in 0..<size {
                for red in 0..<size {
                    var r = pow(Double(red) * step, 1.8)
                    var g = pow(Double(green) * step, 1.8)
                    var b = pow(Double(blue) * step, 1.8)
                    transform(&r, &g, &b)
                    cube[offset] = Float(pow(Swift.max(0, r), 1 / 1.8))
                    cube[offset + 1] = Float(pow(Swift.max(0, g), 1 / 1.8))
                    cube[offset + 2] = Float(pow(Swift.max(0, b), 1 / 1.8))
                    offset += 4
                }
            }
        }
        profileCubes.withLock {
            if $0.count > 8 { $0.removeAll() }
            $0[key] = cube
        }
        return cube
    }

    private static let profileCubes = Locked<[String: [Float]]>([:])

    /// `localColor` as a 3D table laid out like `colorCube`, or nil when it changes nothing.
    public static func localColorCube(_ adjustment: LocalAdjustment, size: Int = cubeSize) -> [Float]? {
        guard let color = localColor(adjustment) else { return nil }
        var cube = [Float](repeating: 1, count: size * size * size * 4)
        let step = 1 / Double(size - 1)
        var offset = 0
        for blue in 0..<size {
            for green in 0..<size {
                for red in 0..<size {
                    var r = Double(red) * step
                    var g = Double(green) * step
                    var b = Double(blue) * step
                    color(&r, &g, &b)
                    cube[offset] = Float(r)
                    cube[offset + 1] = Float(g)
                    cube[offset + 2] = Float(b)
                    offset += 4
                }
            }
        }
        return cube
    }

    /// Gives a colour another hue (degrees, any value) with the same colourfulness, keeping its luma.
    static func setHue(_ r: inout Double, _ g: inout Double, _ b: inout Double, _ hue: Double) {
        let high = Swift.max(r, g, b)
        let chroma = high - Swift.min(r, g, b)
        let low = high - chroma
        let y = luma(r, g, b)
        let h = ((hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)) / 60
        let x = chroma * (1 - abs(h.truncatingRemainder(dividingBy: 2) - 1))
        let turned: (Double, Double, Double)
        switch Int(h) {
        case 0: turned = (chroma, x, 0)
        case 1: turned = (x, chroma, 0)
        case 2: turned = (0, chroma, x)
        case 3: turned = (0, x, chroma)
        case 4: turned = (x, 0, chroma)
        default: turned = (chroma, 0, x)
        }
        let fix = y - luma(turned.0 + low, turned.1 + low, turned.2 + low)
        r = turned.0 + low + fix
        g = turned.1 + low + fix
        b = turned.2 + low + fix
        fitGamut(&r, &g, &b)
    }

    /// Linear-light gains for a local white balance shift (each −100 to 100), keeping luma the same.
    public static func whiteBalanceGains(temperature: Double, tint: Double) -> [Double] {
        let warm = temperature / 100 * 0.22
        let magenta = tint / 100 * 0.12
        let r = exp(warm)
        let g = exp(-magenta)
        let b = exp(-warm)
        // Luma weights for linear Rec. 709 primaries, the working space the engine applies gains in.
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return [r / luma, g / luma, b / luma]
    }

    /// How much a colour (encoded Display P3) belongs to a mask's tone and colour ranges, 0 to 1.
    /// Without either range, every colour belongs fully.
    public static func rangeWeight(_ r: Double, _ g: Double, _ b: Double, luminance: ValueRange?, color: HueRange?) -> Double {
        var weight = 1.0
        if let luminance { weight *= luminance.weight(luma(r, g, b)) }
        if let color {
            let high = Swift.max(r, g, b)
            let chroma = high - Swift.min(r, g, b)
            // Greys have no hue: they are left out, fading in as colour appears.
            weight *= smoothstep(0.03, 0.12, chroma)
            if chroma > 0 {
                let difference = abs(hue(r, g, b, max: high, chroma: chroma) - color.hue).truncatingRemainder(dividingBy: 360)
                let distance = Swift.min(difference, 360 - difference)
                let half = color.range / 2
                weight *= 1 - smoothstep(half * 0.5, half * 1.25, distance)
            }
        }
        return weight
    }

    /// A mask's tone and colour ranges as a colour cube over encoded Display P3 (red fastest, RGBA,
    /// the weight in red, green and blue), or nil when the mask has neither.
    public static func rangeMaskCube(luminance: ValueRange?, color: HueRange?, size: Int = cubeSize) -> [Float]? {
        if luminance == nil && color == nil { return nil }
        var cube = [Float](repeating: 0, count: size * size * size * 4)
        let step = 1 / Double(size - 1)
        var index = 0
        for blue in 0..<size {
            for green in 0..<size {
                for red in 0..<size {
                    let weight = Float(rangeWeight(Double(red) * step, Double(green) * step, Double(blue) * step, luminance: luminance, color: color))
                    cube[index] = weight
                    cube[index + 1] = weight
                    cube[index + 2] = weight
                    cube[index + 3] = 1
                    index += 4
                }
            }
        }
        return cube
    }

    static func hue(_ r: Double, _ g: Double, _ b: Double, max: Double, chroma: Double) -> Double {
        var hue: Double
        if max == r {
            hue = ((g - b) / chroma).truncatingRemainder(dividingBy: 6)
        } else if max == g {
            hue = (b - r) / chroma + 2
        } else {
            hue = (r - g) / chroma + 4
        }
        hue *= 60
        return hue < 0 ? hue + 360 : hue
    }

    /// A unit-strength colour offset for a hue that adds no luma: the direction a tint pushes towards.
    static func tintDirection(_ hue: Double) -> (Double, Double, Double) {
        let h = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let x = 1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)
        let rgb: (Double, Double, Double)
        switch Int(h) {
        case 0: rgb = (1, x, 0)
        case 1: rgb = (x, 1, 0)
        case 2: rgb = (0, 1, x)
        case 3: rgb = (0, x, 1)
        case 4: rgb = (x, 0, 1)
        default: rgb = (1, 0, x)
        }
        let y = luma(rgb.0, rgb.1, rgb.2)
        return (rgb.0 - y, rgb.1 - y, rgb.2 - y)
    }

    /// Pulls a colour back inside 0–1 by reducing its colourfulness, keeping its luma.
    static func fitGamut(_ r: inout Double, _ g: inout Double, _ b: inout Double) {
        let y = clamp01(luma(r, g, b))
        var scale = 1.0
        for value in [r, g, b] {
            let delta = value - y
            if value > 1, delta > 0 { scale = Swift.min(scale, (1 - y) / delta) } else if value < 0, delta < 0 { scale = Swift.min(scale, y / -delta) }
        }
        r = clamp01(y + (r - y) * scale)
        g = clamp01(y + (g - y) * scale)
        b = clamp01(y + (b - y) * scale)
    }

    /// The four colour grades, shadows, midtones, highlights and global: (hue, saturation 0–1, luminance −1–1).
    static func grades(_ develop: Develop) -> [(hue: Double, saturation: Double, luminance: Double)] {
        [
            ("SplitToningShadowHue", "SplitToningShadowSaturation", "ColorGradeShadowLum"),
            ("ColorGradeMidtoneHue", "ColorGradeMidtoneSat", "ColorGradeMidtoneLum"),
            ("SplitToningHighlightHue", "SplitToningHighlightSaturation", "ColorGradeHighlightLum"),
            ("ColorGradeGlobalHue", "ColorGradeGlobalSat", "ColorGradeGlobalLum"),
        ].map { (develop[$0.0], develop[$0.1] / 100, develop[$0.2] / 100) }
    }

    static func gradingIsOff(_ develop: Develop) -> Bool { grades(develop).allSatisfy { $0.saturation == 0 && $0.luminance == 0 } }

    static func hslIsOff(_ develop: Develop) -> Bool { DevelopSpecs.hsl.allSatisfy { develop[$0.name] == 0 } }

    static func colorIsIdentity(_ state: EditingState) -> Bool {
        let d = state.develop
        return d["ShadowTint"] == 0 && d["Vibrance"] == 0 && d["Saturation"] == 0 && d["Dehaze"] == 0 && !d.convertToGrayscale && hslIsOff(d) && gradingIsOff(d)
    }

    /// The colour stage for one state, ready to apply to any number of colours.
    struct ColorStage {
        let shadowTint: (Double, Double, Double)?
        let hslHue: [Double]
        let hslSaturation: [Double]
        let hslLuminance: [Double]
        let hslActive: Bool
        let vibrance: Double
        let saturation: Double
        let gradingActive: Bool
        let tints: [(Double, Double, Double)]
        let balancePower: Double
        let rangePower: Double
        /// Black and white, with how bright each colour range turns; nil for colour.
        let grayMix: [Double]?

        init(_ develop: Develop) {
            let tint = develop["ShadowTint"]
            if tint == 0 {
                shadowTint = nil
            } else {
                // Positive toward magenta, negative toward green, at most a few hundredths.
                let direction = tintDirection(tint > 0 ? 300 : 120)
                let strength = abs(tint) / 100 * 0.08
                shadowTint = (direction.0 * strength, direction.1 * strength, direction.2 * strength)
            }
            hslHue = DevelopSpecs.colorRanges.map { develop["HueAdjustment\($0)"] / 100 }
            hslSaturation = DevelopSpecs.colorRanges.map { develop["SaturationAdjustment\($0)"] / 100 }
            hslLuminance = DevelopSpecs.colorRanges.map { develop["LuminanceAdjustment\($0)"] / 100 }
            hslActive = !hslIsOff(develop)
            vibrance = develop["Vibrance"] / 100
            // Dehaze also restores (or washes out) some colour.
            saturation = (1 + develop["Saturation"] / 100) * (1 + 0.2 * (develop["Dehaze"] / 100))
            gradingActive = !gradingIsOff(develop)
            tints = grades(develop).map { grade in
                let direction = tintDirection(grade.hue)
                let strength = grade.saturation * 0.5
                let lift = grade.luminance * 0.3
                return (direction.0 * strength + lift, direction.1 * strength + lift, direction.2 * strength + lift)
            }
            balancePower = pow(2, -develop["SplitToningBalance"] / 100)
            rangePower = 2 + 3 * (1 - develop["ColorGradeBlending"] / 100)
            grayMix = develop.convertToGrayscale ? DevelopSpecs.colorRanges.map { develop["GrayMixer\($0)"] / 100 } : nil
        }

        static func shiftRanges(_ r: inout Double, _ g: inout Double, _ b: inout Double, hue hslHue: [Double], saturation hslSaturation: [Double], luminance hslLuminance: [Double]) {
            let maxValue = Swift.max(r, g, b)
            let chroma = maxValue - Swift.min(r, g, b)
            if chroma > 1e-5 {
                let hue = ColorPipeline.hue(r, g, b, max: maxValue, chroma: chroma)
                // Near-greys and near-blacks have no reliable hue: fade the adjustment out there.
                let mask = smoothstep(0.04, 0.25, chroma / maxValue) * smoothstep(0.02, 0.12, maxValue)
                var index = 7
                for i in 0..<7 where hue < rangeHues[i + 1] {
                    index = i
                    break
                }
                let next = (index + 1) % 8
                let span = (index == 7 ? 360 : rangeHues[next]) - rangeHues[index]
                let t = (hue - rangeHues[index]) / span
                let w0 = (1 - t) * mask
                let w1 = t * mask
                let hueShift = (w0 * hslHue[index] + w1 * hslHue[next]) * 30
                let saturationShift = w0 * hslSaturation[index] + w1 * hslSaturation[next]
                let luminanceShift = w0 * hslLuminance[index] + w1 * hslLuminance[next]
                let y = luma(r, g, b)
                if hueShift != 0 {
                    // Turn the colour around the grey axis, then restore its luma.
                    let angle = hueShift * .pi / 180
                    let cosine = cos(angle)
                    let k = (1 - cosine) / 3
                    let s = sin(angle) / 3.0.squareRoot()
                    let nr = r * (cosine + k) + g * (k - s) + b * (k + s)
                    let ng = r * (k + s) + g * (cosine + k) + b * (k - s)
                    let nb = r * (k - s) + g * (k + s) + b * (cosine + k)
                    let fix = y - luma(nr, ng, nb)
                    r = nr + fix
                    g = ng + fix
                    b = nb + fix
                }
                if saturationShift != 0 {
                    let factor = 1 + saturationShift
                    r = y + (r - y) * factor
                    g = y + (g - y) * factor
                    b = y + (b - y) * factor
                }
                if luminanceShift != 0 {
                    let factor = 1 + 0.6 * luminanceShift
                    r *= factor
                    g *= factor
                    b *= factor
                }
                fitGamut(&r, &g, &b)
            }
        }

        func apply(_ r: inout Double, _ g: inout Double, _ b: inout Double) {
            if let shadowTint {
                let weight = pow(1 - clamp01(luma(r, g, b)), 3)
                r += shadowTint.0 * weight
                g += shadowTint.1 * weight
                b += shadowTint.2 * weight
                fitGamut(&r, &g, &b)
            }
            if hslActive {
                ColorStage.shiftRanges(&r, &g, &b, hue: hslHue, saturation: hslSaturation, luminance: hslLuminance)
            }
            if let grayMix {
                // Each colour range made brighter or darker by its mix, then all colour taken out.
                let zero = [Double](repeating: 0, count: 8)
                ColorStage.shiftRanges(&r, &g, &b, hue: zero, saturation: zero, luminance: grayMix)
                let y = clamp01(luma(r, g, b))
                r = y
                g = y
                b = y
            }
            let maxValue = Swift.max(r, g, b)
            let chroma = maxValue - Swift.min(r, g, b)

            var factor = saturation
            if vibrance != 0, chroma > 1e-5 {
                let colourfulness = chroma / maxValue
                if vibrance > 0 {
                    let hue = ColorPipeline.hue(r, g, b, max: maxValue, chroma: chroma)
                    let skin = Swift.max(0, 1 - abs(hue - 25) / 25)
                    factor *= 1 + vibrance * pow(1 - colourfulness, 1.5) * (1 - 0.5 * skin)
                } else {
                    factor *= 1 + vibrance * (1 - 0.5 * colourfulness)
                }
            }
            if factor != 1 {
                let y = luma(r, g, b)
                r = y + (r - y) * factor
                g = y + (g - y) * factor
                b = y + (b - y) * factor
                fitGamut(&r, &g, &b)
            }

            if gradingActive {
                let y = pow(clamp01(luma(r, g, b)), balancePower)
                let shadows = pow(1 - y, rangePower)
                let highlights = pow(y, rangePower)
                let midtones = 1 - shadows - highlights
                r += shadows * tints[0].0 + midtones * tints[1].0 + highlights * tints[2].0 + tints[3].0
                g += shadows * tints[0].1 + midtones * tints[1].1 + highlights * tints[2].1 + tints[3].1
                b += shadows * tints[0].2 + midtones * tints[1].2 + highlights * tints[2].2 + tints[3].2
            }

            r = clamp01(r)
            g = clamp01(g)
            b = clamp01(b)
        }
    }

    /// The colour stage as a 3D table of RGBA floats with red varying fastest (the layout Core
    /// Image expects), or nil when it changes nothing.
    public static func colorCube(_ state: EditingState, size: Int = cubeSize) -> [Float]? {
        if colorIsIdentity(state) { return nil }
        let stage = ColorStage(state.develop)
        var cube = [Float](repeating: 1, count: size * size * size * 4)
        let step = 1 / Double(size - 1)
        var offset = 0
        for blue in 0..<size {
            for green in 0..<size {
                for red in 0..<size {
                    var r = Double(red) * step
                    var g = Double(green) * step
                    var b = Double(blue) * step
                    stage.apply(&r, &g, &b)
                    cube[offset] = Float(r)
                    cube[offset + 1] = Float(g)
                    cube[offset + 2] = Float(b)
                    offset += 4
                }
            }
        }
        return cube
    }

    /// Runs one Display P3 colour through the tone and colour stages exactly (no cube lookup). The
    /// calibration matrix is not here: the engine applies it on linear light, before these.
    public static func apply(_ state: EditingState, to input: (Double, Double, Double)) -> (Double, Double, Double) {
        var r = clamp01(input.0)
        var g = clamp01(input.1)
        var b = clamp01(input.2)
        if !toneIsIdentity(state) {
            let tone = toneStage(state)
            r = tone(r)[0]
            g = tone(g)[1]
            b = tone(b)[2]
        }
        if !colorIsIdentity(state) { ColorStage(state.develop).apply(&r, &g, &b) }
        return (r, g, b)
    }
}

/// A value behind a lock, for caches shared between rendering threads.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ work: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work(&value)
    }
}

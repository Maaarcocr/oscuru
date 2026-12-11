import Foundation

/// Small colour helpers the render plan is built from: the provisional basic tone curve (until
/// its fit lands), the sRGB transfer function, local hue turns and toning, local white balance
/// gains, tone and colour range weights, and creative profile tables as a cube. The photo's own
/// colour is `FittedModel`'s; rendering is `RenderPlan`'s.
public enum ColorPipeline {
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

    static func parametricIsIdentity(_ develop: Develop) -> Bool {
        ["ParametricShadows", "ParametricDarks", "ParametricLights", "ParametricHighlights"].allSatisfy { develop[$0] == 0 }
    }

    // MARK: Base curve

    /// The sRGB (and Display P3) transfer function, extended past 1 for values brighter than white.
    public static func encode(_ linear: Double) -> Double {
        linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
    }

    public static func decode(_ encoded: Double) -> Double {
        encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
    }

    // MARK: Local adjustments

    /// The colour part of a local adjustment, on encoded Display P3: every hue turned by `hue`
    /// degrees, hues pulled toward the centre of the mask's colour range by `uniformity`, then a
    /// wash of the toning colour. Each keeps luma. (Its colour ranges, grade and saturation are
    /// `FittedModel.point`'s, in `RenderPlan.localColorCube`.)
    public static func localColor(_ adjustment: LocalAdjustment) -> ((inout Double, inout Double, inout Double) -> Void)? {
        let turn = adjustment.develop["LocalHue"]
        let uniformity = adjustment.develop["LocalUniformity"] / 100
        let centre = uniformity > 0 ? adjustment.mask.color?.hue : nil
        let wash = adjustment.develop["LocalToningSaturation"] / 100
        // The toning colour at unit luma: what a pixel is pulled toward, scaled to its own luma.
        var toning = [1.0, 0.0, 0.0]
        if wash > 0 {
            var (tr, tg, tb) = (1.0, 0.0, 0.0)
            setHue(&tr, &tg, &tb, adjustment.develop["LocalToningHue"])
            let unit = luma(tr, tg, tb)
            toning = [tr / unit, tg / unit, tb / unit]
        }
        if turn == 0 && centre == nil && wash == 0 { return nil }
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

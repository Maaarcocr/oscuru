import Foundation

/// Everything a renderer needs to turn a photo's scene-linear image into its picture, as plain
/// data: the stages of `docs/pipeline.md`, in order, each with its parameters and tables. Built
/// from an `EditingState` here, so every photographic decision is made in one place; run by
/// `ReferenceRenderer` (on the CPU, the specification) and by the GPU renderer, which must match it
/// stage by stage.
///
/// Colours are linear ProPhoto RGB (D50) from the start until `toneCurve`, which maps scene light
/// to display light, 0 to 1, still linear ProPhoto. Positions are fractions of the output frame
/// (after crop), from its top-left corner; sizes are fractions of its long edge, so a preview and
/// an export of the same plan look the same.
public struct RenderPlan: Codable, Equatable, Sendable {
    /// Bumped whenever the meaning of a stage changes, so renderers can refuse a plan they predate.
    public static let version = 1
    public var version = RenderPlan.version

    /// What the RAW developer does before the stages (pipeline stage 1).
    public var raw: RawDevelopment
    /// Where each local adjustment applies, by index; stages refer to these.
    public var masks: [MaskPlan]
    public var stages: [Stage]
    public var output: Output
    /// The long edge, in pixels, of the coarse tier: neighbourhoods wider than the detail tier
    /// takes (the adaptive tone's base, clarity and veil, halation, masks that grow or snap to
    /// edges) are worked out on the stage's input area-averaged to this size, and brought back to
    /// full size bilinearly, so a preview and an export get the same fields.
    public var proxyEdge = 1024

    public init(raw: RawDevelopment, masks: [MaskPlan] = [], stages: [Stage], output: Output = Output()) {
        self.raw = raw
        self.masks = masks
        self.stages = stages
        self.output = output
    }

    // MARK: Stages

    public enum Stage: Codable, Equatable, Sendable {
        case geometry(Geometry)
        case exposure(Exposure)
        case profile(Profile)
        case adaptiveTone(AdaptiveTone)
        case toneCurve(ToneCurve)
        case creativeProfile(Cube)
        case pointColor(PointColor)
        case detail(Detail)
        case vignette(Vignette)
        case halation(Halation)
        case grain(Grain)
    }

    /// A parameter for one local adjustment: `value` where its mask (`masks[mask]`) is 1, nothing
    /// where it is 0, in proportion in between.
    public struct Local<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
        public var mask: Int
        public var value: Value

        public init(mask: Int, value: Value) {
            self.mask = mask
            self.value = value
        }
    }

    /// Stage 1, done by the RAW developer: demosaic (or the merge of a shot's frames), white
    /// balance, camera colour with calibration, noise reduction and the file's own lens corrections,
    /// to scene-linear ProPhoto where Y = 1 is a neutral at the sensor's clip point, with the file's
    /// BaselineExposure applied. Settings are Camera Raw's, in its units.
    public struct RawDevelopment: Codable, Equatable, Sendable {
        public enum WhiteBalance: Codable, Equatable, Sendable {
            /// The file's own neutral, exactly.
            case asShot
            /// Kelvin and Camera Raw's tint (−150…150).
            case temperature(kelvin: Double, tint: Double)
        }

        public var whiteBalance: WhiteBalance
        /// Camera calibration (−100…100): moves the camera's own primaries in hue and saturation.
        public var redHue = 0.0
        public var redSaturation = 0.0
        public var greenHue = 0.0
        public var greenSaturation = 0.0
        public var blueHue = 0.0
        public var blueSaturation = 0.0
        /// 0…100.
        public var luminanceSmoothing = 0.0
        public var luminanceNoiseReductionDetail = 50.0
        public var luminanceNoiseReductionContrast = 0.0
        public var colorNoiseReduction = 0.0
        public var colorNoiseReductionDetail = 50.0
        public var colorNoiseReductionSmoothness = 50.0
        /// Whether the file's lens corrections (DNG opcode lists, ProRAW's own) apply, and how much
        /// of their vignetting correction (0…200, 100 as the file says).
        public var lensProfileEnable = true
        public var lensProfileVignettingScale = 100.0
        /// How a shot's kept frames are merged; nil for the file's own single picture.
        public var frames: FrameMerge?

        public init(whiteBalance: WhiteBalance) { self.whiteBalance = whiteBalance }
    }

    /// The one resampling: from each output pixel to a place in the developed image. Output
    /// position (u, v), 0…1 over the output frame, goes through `homography` (3×3, row by row) to
    /// normalized source coordinates (0…1 over the developed image), then through the radial
    /// distortion around `centre`; the source is sampled there with Catmull-Rom (bicubic) weights,
    /// edges clamped.
    public struct Geometry: Codable, Equatable, Sendable {
        /// The output frame's width over its height, for choosing an output size.
        public var outputAspect: Double
        public var homography: [Double]
        /// Source radius r around `centre`, measured in source pixels and normalized so the developed
        /// image's corner is 1 from its middle, becomes r · (1 + k1 r² + k2 r⁴ + k3 r⁶).
        public var distortion: [Double]
        public var centre: [Double]
        /// The file's own lens distortion, as stage 1 reports it, applied last on the way to the
        /// developed image so that the whole geometry is one resampling.
        public var lens: WarpRectilinear?

        public init(outputAspect: Double, homography: [Double], distortion: [Double] = [0, 0, 0], centre: [Double] = [0.5, 0.5], lens: WarpRectilinear? = nil) {
            self.outputAspect = outputAspect
            self.homography = homography
            self.distortion = distortion
            self.centre = centre
            self.lens = lens
        }

        public var isIdentity: Bool { homography == [1, 0, 0, 0, 1, 0, 0, 0, 1] && distortion.allSatisfy { $0 == 0 } && lens == nil }
    }

    /// DNG's WarpRectilinear opcode with one set of coefficients for every channel: from a place
    /// in the corrected image to the place in the file's image. Positions are relative to `centre`
    /// (fractions of the developed image), in pixels divided by the largest distance from the centre
    /// to a corner; r² = x² + y²; the source is x · (kr0 + kr1 r² + kr2 r⁴ + kr3 r⁶) + 2 kt0 x y +
    /// kt1 (r² + 2 x²), and the same for y with kt0 and kt1 swapped.
    public struct WarpRectilinear: Codable, Equatable, Sendable {
        public var radial: [Double]
        public var tangential: [Double]
        public var centre: [Double]

        public init(radial: [Double], tangential: [Double] = [0, 0], centre: [Double] = [0.5, 0.5]) {
            self.radial = radial
            self.tangential = tangential
            self.centre = centre
        }
    }

    /// Scene-light gain: every channel times `gain`, and times `local[i].value` raised to the
    /// mask's weight.
    public struct Exposure: Codable, Equatable, Sendable {
        public var gain: Double
        public var local: [Local<[Double]>] = []

        public init(gain: Double, local: [Local<[Double]>] = []) {
            self.gain = gain
            self.local = local
        }
    }

    /// The base profile on scene-linear ProPhoto: a hue/saturation map (fitted to Lightroom's Adobe
    /// Color; identity until the fit lands) and Camera Raw's shadow tint.
    public struct Profile: Codable, Equatable, Sendable {
        /// Hue shift (degrees), saturation scale, value scale, per hue sample (evenly spaced from
        /// 0°), per saturation sample (evenly spaced 0…1): hue slowest. Empty for none.
        public var hueSamples: Int
        public var saturationSamples: Int
        public var map: [Float]
        /// −1 (green) … 1 (magenta), in the shadows.
        public var shadowTint: Double

        public init(hueSamples: Int = 0, saturationSamples: Int = 0, map: [Float] = [], shadowTint: Double = 0) {
            self.hueSamples = hueSamples
            self.saturationSamples = saturationSamples
            self.map = map
            self.shadowTint = shadowTint
        }
    }

    /// Highlights, shadows, clarity, texture and dehaze: changes to log luminance from a base/detail
    /// split, each amount −1…1 (plus local amounts by mask). Radii are fractions of the long edge;
    /// the base, clarity and the veil are on the coarse tier, texture on the detail tier.
    public struct AdaptiveTone: Codable, Equatable, Sendable {
        public struct Amounts: Codable, Equatable, Sendable {
            public var highlights = 0.0
            public var shadows = 0.0
            public var clarity = 0.0
            public var texture = 0.0
            public var dehaze = 0.0

            public init(highlights: Double = 0, shadows: Double = 0, clarity: Double = 0, texture: Double = 0, dehaze: Double = 0) {
                self.highlights = highlights
                self.shadows = shadows
                self.clarity = clarity
                self.texture = texture
                self.dehaze = dehaze
            }

            public var isZero: Bool { highlights == 0 && shadows == 0 && clarity == 0 && texture == 0 && dehaze == 0 }
        }

        public var amounts: Amounts
        public var local: [Local<Amounts>] = []
        /// The base layer's radius (guided filter), clarity's and texture's blur radii, dehaze's veil radius.
        public var baseRadius = 0.03
        public var clarityRadius = 0.012
        public var textureRadius = 0.0025
        public var veilRadius = 0.02

        public init(amounts: Amounts, local: [Local<Amounts>] = []) {
            self.amounts = amounts
            self.local = local
        }
    }

    /// Where a table's or cube's entries sit along its input.
    public enum TableEncoding: Codable, Equatable, Sendable {
        /// Evenly from `min` to `max`.
        case linear(min: Double, max: Double)
        /// Entry 0 at 0, then entries 1… evenly in log₂ from `minEV` to `maxEV` (linear between
        /// entries 0 and 1): for scene light, which has no top.
        case log2(minEV: Double, maxEV: Double)
        /// Evenly in gamma 1.8 (ROMM RGB) from 0 to 1.
        case gamma18
        /// Evenly in the sRGB transfer function from 0 to 1.
        case sRGB
    }

    /// A 1D table: values at entries placed by `encoding`, linear interpolation between them in
    /// entry position, the ends held.
    public struct Table: Codable, Equatable, Sendable {
        public var encoding: TableEncoding
        public var values: [Float]

        public init(encoding: TableEncoding, values: [Float]) {
            self.encoding = encoding
            self.values = values
        }

        /// Entry position (0…count − 1, unclamped) of an input.
        public func position(_ x: Double) -> Double {
            let last = Double(values.count - 1)
            switch encoding {
            case .linear(let low, let high): return (x - low) / (high - low) * last
            case .log2(let minEV, let maxEV):
                let toe = pow(2, minEV)
                if x <= toe { return x / toe }
                return 1 + (Foundation.log2(x) - minEV) / (maxEV - minEV) * (last - 1)
            case .gamma18: return pow(Swift.max(0, x), 1 / 1.8) * last
            case .sRGB: return ColorPipeline.encode(Swift.max(0, x)) * last
            }
        }

        /// The input at an entry.
        public func input(_ index: Int) -> Double {
            let last = Double(values.count - 1)
            let t = Double(index) / last
            switch encoding {
            case .linear(let low, let high): return low + (high - low) * t
            case .log2(let minEV, let maxEV): return index == 0 ? 0 : pow(2, minEV + (maxEV - minEV) * Double(index - 1) / (last - 1))
            case .gamma18: return pow(t, 1.8)
            case .sRGB: return ColorPipeline.decode(t)
            }
        }

        public func evaluate(_ x: Double) -> Double {
            let t = Swift.min(Swift.max(position(x), 0), Double(values.count - 1))
            let index = Swift.min(Int(t), values.count - 2)
            let fraction = t - Double(index)
            return Double(values[index]) * (1 - fraction) + Double(values[index + 1]) * fraction
        }
    }

    /// Scene light to display light, applied the way Camera Raw applies its tone curves: to the
    /// largest and smallest channel, the middle one kept in proportion, so hues hold. Local curves
    /// (display light to display light) follow, each blended in by its mask.
    public struct ToneCurve: Codable, Equatable, Sendable {
        public var curve: Table
        public var local: [Local<Table>] = []

        public init(curve: Table, local: [Local<Table>] = []) {
            self.curve = curve
            self.local = local
        }
    }

    /// How a cube's input is encoded from linear values before lookup, and how its output is decoded.
    public enum Encoding: String, Codable, Equatable, Sendable {
        case linear
        /// The sRGB transfer function.
        case sRGB
        /// Gamma 1.8 (ROMM RGB).
        case gamma18

        public func encode(_ x: Double) -> Double {
            switch self {
            case .linear: return x
            case .sRGB: return ColorPipeline.encode(x)
            case .gamma18: return pow(x, 1 / 1.8)
            }
        }

        public func decode(_ y: Double) -> Double {
            switch self {
            case .linear: return y
            case .sRGB: return ColorPipeline.decode(y)
            case .gamma18: return pow(y, 1.8)
            }
        }
    }

    /// A 3D table over ProPhoto RGB: `size`³ RGB triples, red fastest. The input is clamped to 0…1
    /// and encoded with `input`, looked up with tetrahedral interpolation, and the result decoded
    /// with `output`.
    public struct Cube: Codable, Equatable, Sendable {
        public var size: Int
        public var input: Encoding
        public var output: Encoding
        public var values: [Float]

        public init(size: Int, input: Encoding, output: Encoding, values: [Float]) {
            self.size = size
            self.input = input
            self.output = output
            self.values = values
        }
    }

    /// Every per-pixel colour change after the tone curve (Saturation, HSL, Vibrance, point curves,
    /// colour grading, black and white) as one table; local ones blended in by mask after it.
    public struct PointColor: Codable, Equatable, Sendable {
        public var cube: Cube?
        public var local: [Local<Cube>] = []

        public init(cube: Cube?, local: [Local<Cube>] = []) {
            self.cube = cube
            self.local = local
        }
    }

    /// Sharpening and smoothing on luminance, display light. Amounts 0…1 for sharpening (by mask:
    /// −1 softens to 1 sharpens), 0…1 for smoothing; radius a fraction of the long edge.
    public struct Detail: Codable, Equatable, Sendable {
        public var sharpen: Double
        public var radius: Double
        public var localSharpen: [Local<Double>] = []
        public var localSmooth: [Local<Double>] = []

        public init(sharpen: Double, radius: Double = 0.0006, localSharpen: [Local<Double>] = [], localSmooth: [Local<Double>] = []) {
            self.sharpen = sharpen
            self.radius = radius
            self.localSharpen = localSharpen
            self.localSmooth = localSmooth
        }
    }

    /// Post-crop vignette: −1 darkens the corners, 1 lightens them. `midpoint` 0…1 is where it
    /// starts, `roundness` −1…1, `feather` 0…1.
    public struct Vignette: Codable, Equatable, Sendable {
        public var amount: Double
        public var midpoint = 0.5
        public var roundness = 0.0
        public var feather = 0.5

        public init(amount: Double, midpoint: Double = 0.5, roundness: Double = 0, feather: Double = 0.5) {
            self.amount = amount
            self.midpoint = midpoint
            self.roundness = roundness
            self.feather = feather
        }
    }

    /// A glow around light brighter than `threshold` (display light), blurred by `radius` and
    /// screened on in `color`.
    public struct Halation: Codable, Equatable, Sendable {
        public var strength: Double
        public var radius: Double
        public var threshold: Double
        public var color: [Double]

        public init(strength: Double, radius: Double, threshold: Double, color: [Double]) {
            self.strength = strength
            self.radius = radius
            self.threshold = threshold
            self.color = color
        }
    }

    /// Film grain from `ReferenceRenderer.grainNoise`: deterministic, so every renderer draws the
    /// same grain. Strength in encoded values at mid-grey; size a fraction of the long edge.
    public struct Grain: Codable, Equatable, Sendable {
        public var strength: Double
        public var size: Double
        public var roughness: Double
        public var seed: UInt32

        public init(strength: Double, size: Double, roughness: Double, seed: UInt32 = 0x6F73_6375) {
            self.strength = strength
            self.size = size
            self.roughness = roughness
            self.seed = seed
        }
    }

    /// Where a local adjustment applies: its mask, and the image it measures tone and colour ranges on.
    public struct MaskPlan: Codable, Equatable, Sendable {
        public var mask: Mask

        public init(mask: Mask) { self.mask = mask }
    }

    /// The destination: linear ProPhoto to these primaries and encoding, fitted into range.
    public struct Output: Codable, Equatable, Sendable {
        public enum Space: String, Codable, Equatable, Sendable { case displayP3, sRGB }
        /// How colours outside the destination come into it.
        public enum Gamut: String, Codable, Equatable, Sendable {
            /// Each pixel moves toward its own luminance (clamped to 0…1) just far enough.
            case towardLuminance
        }

        public var space: Space
        public var gamut = Gamut.towardLuminance

        public init(space: Space = .displayP3) { self.space = space }
    }
}

// MARK: - From settings

extension RenderPlan {
    /// The plan for a photo's state. `aspect` is the developed image's width over height (before
    /// crop and rotation); `lens` the file's own distortion, as the RAW developer reports it.
    public init(state: EditingState, defaults: PhotoDefaults, aspect: Double, lens: WarpRectilinear? = nil, output: Output = Output()) {
        let d = state.develop
        let base = EditingState(defaults: defaults).develop
        let asShot = d["Temperature"] == defaults.temperature && d["Tint"] == defaults.tint
        var raw = RawDevelopment(whiteBalance: asShot ? .asShot : .temperature(kelvin: d["Temperature"], tint: d["Tint"]))
        raw.redHue = d["RedHue"]
        raw.redSaturation = d["RedSaturation"]
        raw.greenHue = d["GreenHue"]
        raw.greenSaturation = d["GreenSaturation"]
        raw.blueHue = d["BlueHue"]
        raw.blueSaturation = d["BlueSaturation"]
        raw.luminanceSmoothing = d["LuminanceSmoothing"]
        raw.colorNoiseReduction = d["ColorNoiseReduction"]
        raw.frames = state.frames
        self.raw = raw
        masks = state.local.map { MaskPlan(mask: $0.mask) }
        self.output = output
        var stages: [Stage] = []

        var geometry = RenderPlan.geometry(state.crop, aspect: aspect)
        if raw.lensProfileEnable { geometry.lens = lens }
        if !geometry.isIdentity { stages.append(.geometry(geometry)) }

        let localGains: [Local<[Double]>] = state.local.enumerated().compactMap { index, adjustment in
            let a = adjustment.develop
            let ev = a["LocalExposure2012"]
            let balance = a["LocalTemperature"] != 0 || a["LocalTint"] != 0
                ? ColorPipeline.whiteBalanceGains(temperature: a["LocalTemperature"], tint: a["LocalTint"]) : [1, 1, 1]
            let gains = balance.map { $0 * pow(2, ev) }
            return gains == [1, 1, 1] ? nil : Local(mask: index, value: gains)
        }
        if d["Exposure2012"] != 0 || !localGains.isEmpty { stages.append(.exposure(Exposure(gain: pow(2, d["Exposure2012"]), local: localGains))) }

        if d["ShadowTint"] != 0 { stages.append(.profile(Profile(shadowTint: d["ShadowTint"] / 100))) }

        func amounts(_ develop: Develop, prefix: String) -> AdaptiveTone.Amounts {
            AdaptiveTone.Amounts(
                highlights: develop["\(prefix)Highlights2012"] / 100, shadows: develop["\(prefix)Shadows2012"] / 100,
                clarity: develop[prefix.isEmpty ? "Clarity2012" : "LocalClarity2012"] / 100,
                texture: develop[prefix.isEmpty ? "Texture" : "LocalTexture"] / 100, dehaze: develop[prefix.isEmpty ? "Dehaze" : "LocalDehaze"] / 100)
        }
        let localTone = state.local.enumerated().compactMap { index, adjustment -> Local<AdaptiveTone.Amounts>? in
            let values = amounts(adjustment.develop, prefix: "Local")
            return values.isZero ? nil : Local(mask: index, value: values)
        }
        let global = amounts(d, prefix: "")
        if !global.isZero || !localTone.isEmpty { stages.append(.adaptiveTone(AdaptiveTone(amounts: global, local: localTone))) }

        let localCurves = state.local.enumerated().compactMap { index, adjustment -> Local<Table>? in
            let a = adjustment.develop
            guard a["LocalContrast2012"] != 0 || a["LocalWhites2012"] != 0 || a["LocalBlacks2012"] != 0 else { return nil }
            var tone = Develop.photo
            try? tone.set(["Contrast2012": .number(a["LocalContrast2012"]), "Whites2012": .number(a["LocalWhites2012"]), "Blacks2012": .number(a["LocalBlacks2012"])], path: "local")
            let basic = ColorPipeline.basicTone(tone)
            return Local(mask: index, value: RenderPlan.table(.sRGB) { ColorPipeline.decode(basic(ColorPipeline.encode($0))) })
        }
        stages.append(.toneCurve(ToneCurve(curve: RenderPlan.baseToneCurve(d), local: localCurves)))

        if let profile = state.profile, let cube = ColorPipeline.profileCube(profile, size: 33) {
            stages.append(.creativeProfile(Cube(size: 33, input: .gamma18, output: .gamma18, values: RenderPlan.rgb(cube))))
        }

        let colour = RenderPlan.pointColorCube(state)
        let localColour = state.local.enumerated().compactMap { index, adjustment -> Local<Cube>? in
            RenderPlan.localColorCube(adjustment).map { Local(mask: index, value: $0) }
        }
        if colour != nil || !localColour.isEmpty { stages.append(.pointColor(PointColor(cube: colour, local: localColour))) }

        let sharpen = d["Sharpness"] == base["Sharpness"] ? 0 : Swift.min(1, d["Sharpness"] / 150)
        let localSharpen = state.local.enumerated().compactMap { index, a in a.develop["LocalSharpness"] == 0 ? nil : Local(mask: index, value: a.develop["LocalSharpness"] / 100) }
        let localSmooth = state.local.enumerated().compactMap { index, a in
            a.develop["LocalLuminanceNoise"] <= 0 ? nil : Local(mask: index, value: a.develop["LocalLuminanceNoise"] / 100)
        }
        if sharpen != 0 || !localSharpen.isEmpty || !localSmooth.isEmpty {
            stages.append(.detail(Detail(sharpen: sharpen, localSharpen: localSharpen, localSmooth: localSmooth)))
        }

        if d["PostCropVignetteAmount"] != 0 { stages.append(.vignette(Vignette(amount: d["PostCropVignetteAmount"] / 100))) }
        if d["HalationAmount"] > 0 {
            stages.append(
                .halation(
                    Halation(
                        strength: d["HalationAmount"] / 100 * 0.8, radius: 0.003 + d["HalationRadius"] / 100 * 0.03,
                        threshold: ColorPipeline.decode(0.5 + d["HalationThreshold"] / 100 * 0.45), color: [1, 0.22, 0.06])))
        }
        if d["GrainAmount"] > 0 {
            let size = d["GrainSize"] / 100
            stages.append(.grain(Grain(strength: d["GrainAmount"] / 100 * 0.12, size: 0.00025 + pow(size, 1.5) * 0.0025, roughness: d["GrainFrequency"] / 100)))
        }
        self.stages = stages
    }

    /// The crop, straightening, quarter turns and flips as one map from output to source.
    static func geometry(_ crop: Crop, aspect: Double) -> Geometry {
        // Work in source pixels of a frame `aspect` wide and 1 high, then normalize.
        let turned = crop.rotation % 180 != 0
        let frameWidth = turned ? 1.0 : aspect
        let frameHeight = turned ? aspect : 1.0
        let scale = EditingState.straightenScale(angle: crop.angle, aspect: frameWidth / frameHeight)
        let outWidth = crop.width * frameWidth * scale
        let outHeight = crop.height * frameHeight * scale
        // Output (u, v) to the turned frame's coordinates (centred).
        var u0 = (crop.x + crop.width / 2 - 0.5) * frameWidth * scale
        var v0 = (crop.y + crop.height / 2 - 0.5) * frameHeight * scale
        var a = [outWidth, 0, 0, outHeight]
        if crop.flipHorizontal {
            a[0] = -a[0]
            u0 = -u0
        }
        if crop.flipVertical {
            a[3] = -a[3]
            v0 = -v0
        }
        // Undo the straightening (clockwise by angle on screen) and the quarter turns.
        let radians = -crop.angle * .pi / 180 - Double(crop.rotation) * .pi / 180
        let (c, s) = (cos(radians), sin(radians))
        func rotate(_ x: Double, _ y: Double) -> (Double, Double) { (c * x - s * y, s * x + c * y) }
        let column0 = rotate(a[0], 0)
        let column1 = rotate(0, a[3])
        let centre = rotate(u0, v0)
        // Source centred coordinates to normalized (aspect wide, 1 high).
        let h: [Double] = [
            column0.0 / aspect, column1.0 / aspect, (centre.0 - (column0.0 + column1.0) / 2) / aspect + 0.5,
            column0.1, column1.1, centre.1 - (column0.1 + column1.1) / 2 + 0.5,
            0, 0, 1,
        ]
        let rounded = h.map { abs($0) < 1e-12 ? 0 : $0 }
        return Geometry(outputAspect: outWidth / outHeight, homography: rounded)
    }

    /// Scene light to display light: the ACR3 default curve after a highlight shoulder, then the
    /// photo's Contrast, Whites and Blacks. Provisional until the fitted base lands.
    static func baseToneCurve(_ d: Develop) -> Table {
        let basic = ColorPipeline.basicTone(d)
        let contrastLike = ["Contrast2012", "Whites2012", "Blacks2012", "Dehaze"].contains { d[$0] != 0 } || d["Highlights2012"] > 0 || d["Shadows2012"] < 0
        return table(.log2(minEV: -16, maxEV: 8)) { x in
            let shoulder = 1 - exp(-x * 1.25) * (1 + 0.0 * x)
            let display = ACR3ToneCurve.evaluate(Swift.min(1, x < 0.6 ? x : 0.6 + 0.4 * (shoulder - (1 - exp(-0.75))) / exp(-0.75)))
            return contrastLike ? ColorPipeline.decode(basic(ColorPipeline.encode(display))) : display
        }
    }

    static func table(_ encoding: TableEncoding, count: Int = 4096, _ f: (Double) -> Double) -> Table {
        let shape = Table(encoding: encoding, values: [Float](repeating: 0, count: count))
        return Table(encoding: encoding, values: (0..<count).map { Float(f(shape.input($0))) })
    }

    /// RGBA cubes (as `ColorPipeline` makes them) to RGB.
    static func rgb(_ rgba: [Float]) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(rgba.count / 4 * 3)
        for index in stride(from: 0, to: rgba.count, by: 4) { out += [rgba[index], rgba[index + 1], rgba[index + 2]] }
        return out
    }

    /// Display-light ProPhoto, sRGB-encoded, to and from encoded Display P3: where the provisional
    /// colour maths (`ColorPipeline`) work until the fitted models replace them.
    static func viaDisplayP3(size: Int, _ apply: (inout Double, inout Double, inout Double) -> Void) -> [Float] {
        let toP3 = ProfileTables.fromProPhoto(3)
        let fromP3 = ProfileTables.toProPhoto(3)
        var values = [Float](repeating: 0, count: size * size * size * 3)
        var offset = 0
        for blue in 0..<size {
            for green in 0..<size {
                for red in 0..<size {
                    let linear = [red, green, blue].map { ColorPipeline.decode(Double($0) / Double(size - 1)) }
                    let p3 = ProfileTables.times(toP3, linear).map { ColorPipeline.encode(Swift.max(0, $0)) }
                    var (r, g, b) = (p3[0], p3[1], p3[2])
                    apply(&r, &g, &b)
                    let back = ProfileTables.times(fromP3, [r, g, b].map(ColorPipeline.decode))
                    for channel in 0..<3 { values[offset + channel] = Float(ColorPipeline.encode(Swift.max(0, back[channel]))) }
                    offset += 3
                }
            }
        }
        return values
    }

    public static let pointColorSize = 33

    static func pointColorCube(_ state: EditingState) -> Cube? {
        let d = state.develop
        let curves = !(DevelopSpecs.curves.allSatisfy(d.isIdentityCurve) && ColorPipeline.parametricIsIdentity(d))
        var colourState = state
        colourState.develop.restore(["ShadowTint", "Dehaze"], from: Develop.photo)
        let colour = !ColorPipeline.colorIsIdentity(colourState)
        guard curves || colour else { return nil }
        let stage = ColorPipeline.ColorStage(colourState.develop)
        let parametric = ColorPipeline.parametricCurve(d)
        let master = ColorPipeline.curve(ColorPipeline.unitCurve(d.curve("ToneCurvePV2012")))
        let channels = ["ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"].map { ColorPipeline.curve(ColorPipeline.unitCurve(d.curve($0))) }
        let values = viaDisplayP3(size: pointColorSize) { r, g, b in
            if curves {
                r = channels[0](master(parametric(r)))
                g = channels[1](master(parametric(g)))
                b = channels[2](master(parametric(b)))
            }
            if colour { stage.apply(&r, &g, &b) }
        }
        return Cube(size: pointColorSize, input: .sRGB, output: .sRGB, values: values)
    }

    static func localColorCube(_ adjustment: LocalAdjustment) -> Cube? {
        let a = adjustment.develop
        let saturation = a["LocalSaturation"] / 100
        let color = ColorPipeline.localColor(adjustment)
        let curves = !DevelopSpecs.curves.allSatisfy(a.isIdentityCurve)
        guard color != nil || saturation != 0 || curves else { return nil }
        let master = ColorPipeline.curve(ColorPipeline.unitCurve(a.curve("ToneCurvePV2012")))
        let channels = ["ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"].map { ColorPipeline.curve(ColorPipeline.unitCurve(a.curve($0))) }
        let values = viaDisplayP3(size: pointColorSize) { r, g, b in
            if curves {
                r = channels[0](master(r))
                g = channels[1](master(g))
                b = channels[2](master(b))
            }
            color?(&r, &g, &b)
            if saturation != 0 {
                let y = ColorPipeline.luma(r, g, b)
                r = ColorPipeline.clamp01(y + (r - y) * (1 + saturation))
                g = ColorPipeline.clamp01(y + (g - y) * (1 + saturation))
                b = ColorPipeline.clamp01(y + (b - y) * (1 + saturation))
            }
        }
        return Cube(size: pointColorSize, input: .sRGB, output: .sRGB, values: values)
    }
}

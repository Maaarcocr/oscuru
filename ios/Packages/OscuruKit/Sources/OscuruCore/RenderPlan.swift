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
    public static let version = 7
    public var version = RenderPlan.version

    /// What the RAW developer does before the stages (pipeline stage 1).
    public var raw: RawDevelopment
    /// Global exposure before camera offsets. Only a RAW photo has a scene-light preview.
    package var previewExposure: Double?
    /// Where each local adjustment applies, by index; stages refer to these. After the local
    /// adjustments' masks come those of `areas`, in order.
    public var masks: [MaskPlan]
    /// Parts of the picture developed from another merge of the shot's frames (`FrameMerge.areas`).
    /// Each is developed like the photo itself, through the same geometry, and laid over the
    /// framed picture by its mask right after geometry, later ones over earlier ones. Masks are
    /// measured on the picture without them. Stage 1 develops `raw.frames.way` alone; each area's
    /// `way` is developed the same way, at the same size.
    public var areas: [FrameArea]
    public var stages: [Stage]
    public var output: Output
    /// The long edge, in pixels, of the coarse tier: neighbourhoods wider than the detail tier
    /// takes (the adaptive tone's base, clarity and veil, halation, masks that grow or snap to
    /// edges) are worked out on the stage's input area-averaged to this size, and brought back to
    /// full size bilinearly, so a preview and an export get the same fields.
    public var proxyEdge = 1024
    /// The EXIF orientation (1 to 8) stage 1 turned the photo upright by: where a mask area in the
    /// "sensor" space (`MaskArea.space`) lies on the developed image (`sensorPoint`).
    public var orientation = 1

    public init(raw: RawDevelopment, masks: [MaskPlan] = [], areas: [FrameArea] = [], stages: [Stage], output: Output = Output(), orientation: Int = 1) {
        self.orientation = orientation
        self.raw = raw
        self.masks = masks
        self.areas = areas
        self.stages = stages
        self.output = output
    }

    /// One of `areas`: the merge it is developed from, and its mask (`masks[mask]`).
    public struct FrameArea: Codable, Equatable, Sendable {
        public var mask: Int
        public var way: FrameMerge.Way

        public init(mask: Int, way: FrameMerge.Way) {
            self.mask = mask
            self.way = way
        }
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
        var response: CameraResponse?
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
        /// Whether the file's own lens geometry applies: lateral chromatic aberration and the
        /// shared distortion. The file's own vignetting (gain maps, FixVignetteRadial) always applies.
        public var lensProfileEnable = true
        /// How a shot's kept frames are merged; nil for the file's own single picture.
        public var frames: FrameMerge?
        /// Set by the renderer, not the edit: the development at scale 1 is shown at about half its
        /// size or smaller (an output pixel spans at least `RawDevelopment.halfSizeSpan` of its
        /// pixels, as the full-screen view of a 12 MP photo does), so its noise reduction works on
        /// 2 × 2 blocks, each pixel keeping its own detail, and carries the as-shot coarse levels
        /// like a preview's (docs/pipeline.md, stage 1).
        public var shownAtHalfSize = false
        /// Stops added to the file's own baseline exposure, as if the file said so: what the camera
        /// showed beyond its file (`PhotoDefaults.baselineExposure`). Nil for none.
        public var baselineExposure: Double?
        /// The least span (developed pixels per output pixel) for `shownAtHalfSize`.
        public static let halfSizeSpan = 1.75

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
        /// image's corner is 1 from its middle, becomes r · (k0 + k1 r² + k2 r⁴ + k3 r⁶).
        public var distortion: [Double]
        public var centre: [Double]
        /// The file's own lens distortion, as stage 1 reports it, applied last on the way to the
        /// developed image so that the whole geometry is one resampling.
        public var lens: WarpRectilinear?

        /// Height of the white canvas in units of the upright source height. A manual
        /// transform moves the image inside this canvas without changing the crop.
        package var canvasHeight: Double?

        /// Manual lens vignetting: a gain on the source at its radius (normalized as for `distortion`),
        /// (1 + c1 r² + c2 r⁴ + …)^exponent.
        public var vignette: LensVignette?

        public init(
            outputAspect: Double, homography: [Double], distortion: [Double] = [1, 0, 0, 0], centre: [Double] = [0.5, 0.5], lens: WarpRectilinear? = nil,
            vignette: LensVignette? = nil
        ) {
            self.outputAspect = outputAspect
            self.homography = homography
            self.distortion = distortion
            self.centre = centre
            self.lens = lens
            self.vignette = vignette
        }

        public var isIdentity: Bool {
            canvasHeight == nil && homography == [1, 0, 0, 0, 1, 0, 0, 0, 1] && distortion == [1, 0, 0, 0] && lens == nil && vignette == nil
        }
    }

    public struct LensVignette: Codable, Equatable, Sendable {
        public var coefficients: [Double]
        public var exponent: Double

        public init(coefficients: [Double], exponent: Double) {
            self.coefficients = coefficients
            self.exponent = exponent
        }

        public func gain(_ radius: Double) -> Double {
            var p = 1.0
            for (j, c) in coefficients.enumerated() { p += c * pow(radius, Double(2 * (j + 1))) }
            return pow(Swift.max(p, 1e-6), exponent)
        }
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

    /// Adjust global exposure on the light in a RAW or through the estimated
    /// response of a processed photo. Local gains follow at their mask weights.
    public struct Exposure: Codable, Equatable, Sendable {
        package var rendered: RenderedExposure?
        public var gain: Double
        public var local: [Local<[Double]>] = []

        public init(gain: Double, local: [Local<[Double]>] = []) {
            self.gain = gain
            self.local = local
        }
    }

    /// The base profile on scene-linear ProPhoto: hue/saturation maps applied in turn (Oscuru's
    /// fitted base, `FittedModel`), then Camera Raw's shadow tint.
    public struct Profile: Codable, Equatable, Sendable {
        public var maps: [HueSatMap]
        package var response: CameraResponse?
        package var sceneGain: Double?
        /// How much of the negative tail to remove before computing hue.
        /// Embedded curves and the tungsten fit use nonnegative primaries.
        /// The standard fit was measured on the signed camera conversion.
        public var blackFloorWeight: Double?
        /// −1 (green) … 1 (magenta), in the shadows.
        public var shadowTint: Double

        public init(maps: [HueSatMap] = [], shadowTint: Double = 0) {
            self.maps = maps
            self.shadowTint = shadowTint
        }
    }

    /// A map over HSV (hue in degrees) of linear ProPhoto: nodes evenly spaced in hue from 0°
    /// (`hueNodes`, wrapping) and in saturation from 0 to 1 (`saturationNodes`), node (i, j) at
    /// i · saturationNodes + j. Each node has a hue shift in degrees, a log saturation scale and a
    /// log value scale; a colour takes the bilinear blend of its four nodes, its saturation clamped
    /// to 0…1 for the lookup and after scaling.
    public struct HueSatMap: Codable, Equatable, Sendable {
        public var hueNodes: Int
        public var saturationNodes: Int
        public var hueShift: [Double]
        public var logSaturation: [Double]
        public var logValue: [Double]

        public init(hueNodes: Int, saturationNodes: Int, hueShift: [Double], logSaturation: [Double], logValue: [Double]) {
            self.hueNodes = hueNodes
            self.saturationNodes = saturationNodes
            self.hueShift = hueShift
            self.logSaturation = logSaturation
            self.logValue = logValue
        }

        init(_ map: FittedModelParameters.ProfileMap) {
            self.init(hueNodes: map.hueNodes, saturationNodes: map.satNodes, hueShift: map.map[0], logSaturation: map.map[1], logValue: map.map[2])
        }

        var fitted: FittedModelParameters.ProfileMap {
            FittedModelParameters.ProfileMap(hueNodes: hueNodes, satNodes: saturationNodes, map: [hueShift, logSaturation, logValue], curve: [])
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
        /// Global highlight recovery and shadow lift extend into the midtones on noisy negatives.
        /// Its final weight depends on the frame's colours and highlight headroom.
        public var recoveryEV: Double?
        /// Maximum drop in stops at Shadows −100, before the frame and mask weights.
        /// This is separate from the uniform exposure used for highlight recovery.
        package var shadowDarkening: Double?
        /// Maximum EV restored in deep shadows when unfiltered chroma can
        /// dominate the frame's saturation.
        public var shadowProtection: Double?
        /// On a fitted Bayer negative, meter the shadow distribution and
        /// backlighting before the user's exposure edit.
        public var shadowExposureEV: Double?
        /// Levels modulate the measured shadow curve on fitted Bayer images.
        package var shadowLevels: Levels?
        /// The weight of the measured correction, independent of the exposure edit.
        package var shadowCorrectionWeight: Double = 1
        /// Gain to remove when checking the recorded signal before darkening.
        package var shadowBaselineEV: Double = 0
        /// Amount by which the upper part of a low-contrast shadow lift can fade.
        package var shadowTaper: Double = 0
        /// Weight of the high-gain response when both ends of the scale rise.
        package var shadowAmplification: Double = 0

        /// Opposing global adjustments cancel the shared part of the response.
        /// A mask must never change the metering of the rest of the picture.
        package var shadowBalance: Double {
            Swift.min(0, amounts.highlights) + Swift.max(0, amounts.shadows)
        }

        /// The paired portion of two positive controls already has its own gain.
        package var unpairedShadows: Double {
            Swift.max(0, amounts.shadows - abs(amounts.highlights))
        }

        /// A smoothstep's steepest slope is 1.5 / width. After the ordinary
        /// Highlights and Shadows terms (widths 7 and 3.375), reserve enough
        /// slope for the 2.25-stop transition back into full recovery. Round
        /// down from 1.5 − 0.482 |h| − s so the global curve stays increasing.
        static func protectionLimit(highlights h: Double, shadows s: Double) -> Double {
            Swift.max(0, 1.4 + 0.5 * Swift.min(h, 0) - Swift.max(s, 0))
        }
        /// The base layer's radius (guided filter), clarity's and texture's blur radii, dehaze's veil radius.
        public var baseRadius = 0.03
        public var clarityRadius = 0.012
        public var textureRadius = 0.0025
        public var veilRadius = 0.087

        /// Effective sample count after sharing the last rank across ties.
        package static func airlightCount(pixels: Int) -> Int { Swift.max(1, pixels / 1000) }

        /// Positive global Dehaze is stronger in a bright frame and gentler in a dim one.
        /// `p90` is the 90th percentile of the frame's log₂ luminance before the tone gain.
        package static func dehazeStrength(p90: Double) -> Double {
            Swift.min(1.5, Swift.max(0.25, exp(0.0142 + 0.0882 * (p90 + 1.3061) / 1.7384)))
        }

        /// The global amount of positive Dehaze for a frame. Masks keep their own amounts.
        package static func globalDehaze(_ amount: Double, p90: Double) -> Double {
            amount > 0 ? Swift.min(1.1, amount * dehazeStrength(p90: p90)) : amount
        }

        /// Preserve the fractional radius when sampling the colour around a light.
        package static func airlightRadius(edge: Int) -> Float { Swift.max(1, 0.008 * Float(edge)) }

        /// Radii on the same proxy in every tile. The air estimate uses
        /// a wider neighbourhood than the local veil.
        public func hazeRadii(edge: Int) -> (veil: Int, air: Int, guide: Int) {
            func pixels(_ fraction: Double) -> Int { Swift.max(1, Int((fraction * Double(edge)).rounded())) }
            return (pixels(0.00545), Int(Self.airlightRadius(edge: edge).rounded()), pixels(veilRadius))
        }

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
        /// How far the middle channel follows its own curve in bright colours.
        /// Older plans and ordinary curves preserve its place between the other two.
        public var shoulder: Double?
        /// In the fitted RAW look, how far green must depart from the hue line
        /// in warm colours for half the difference to follow its own curve.
        public var greenKnee: Double?
        package var response: CameraResponse?
        /// Negative Whites and positive Blacks on colour mosaics act on
        /// scene luminance before the curve compresses the highlights.
        /// Whites above +15 there blends in a scene response as well.
        package var scene: SceneLevels?
        /// The controls that remain on the display side of the curve.
        public var levels: Levels?
        /// Local adjustments' Whites, Blacks and Contrast: fixed curves (measured: the same on
        /// every picture), each blended by its mask after the curve and before `levels`.
        public var localTones: [Local<LocalTone>] = []
        /// Local adjustments' Temperature and Tint, right after the curve and before `localTones`;
        /// nil when none has any.
        public var balance: Balance?
        /// The darkest tones of other cameras' RAW, lowered right after the curve.
        package var toe: Toe?


        public init(curve: Table, levels: Levels? = nil, localTones: [Local<LocalTone>] = [], balance: Balance? = nil) {
            self.curve = curve
            self.levels = levels
            self.localTones = localTones
            self.balance = balance
        }

        /// Whether it follows the picture's levels: display Whites, Blacks or Contrast, raised
        /// Whites' scene response (the frame's white) or the toe (the darkest percent).
        package var measuresLevels: Bool { levels != nil || toe != nil || (scene?.whiteBlend ?? 0) > 0 }

        /// The display controls raised Whites' scene response takes: `levels` without Whites,
        /// nil when nothing remains.
        package var levelsWithoutWhites: Levels? {
            guard var rest = levels else { return nil }
            rest.whites = 0
            return rest.blacks != 0 || rest.contrast != 0 ? rest : nil
        }

        /// Scene light that reaches neutral L* 50 through this camera's
        /// curve and its finishing curve. Both are monotonic on the gray axis.
        func middleGray() -> Double {
            let goal = pow(66.0 / 116.0, 3.0)
            let finish = response?.finish?.curve
            func output(_ x: Double) -> Double {
                let value = curve.evaluate(x)
                guard let finish else { return value }
                return FittedModel.srgbDecode(finish.evaluate(FittedModel.srgbEncode(value)))
            }
            // An embedded curve need not span middle gray. Use the
            // daylight fit in that case, keeping the anchor above zero.
            guard output(0) < goal, output(1) > goal else { return 0.088684 }
            var lo = 0.0, hi = 1.0
            for _ in 0..<24 {
                let mid = 0.5 * (lo + hi)
                if output(mid) < goal { lo = mid } else { hi = mid }
            }
            return 0.5 * (lo + hi)
        }
    }

    /// Mosaic RAW from other cameras (the camera library's measured responses and
    /// DNGs with only colour matrices) opens with its darkest tones too bright. Lower
    /// them by an L* offset after the curve. Frames whose darkest percent is bright
    /// (fog, snow) need more; a frame that already reaches black needs none.
    package struct Toe: Codable, Equatable, Sendable {
        /// L* where the offsets apply. Both ends stay fixed.
        package static let knots: [Double] = [0, 2, 5, 10, 15, 20, 30, 40, 50, 60, 80, 100]
        /// The offsets at amplitude 1 after the colour matrices' curve, in display light.
        package static let matrixOffsets: [Double] = [0, -0.278, -0.513, -0.725, -0.787, -0.744, -0.613, -0.457, -0.323, -0.197, -0.024, 0]
        /// The offsets at amplitude 1 after a measured camera's finishing curve, on encoded values.
        package static let libraryOffsets: [Double] = [0, -0.14, -0.18, -0.295, -0.321, -0.279, -0.236, -0.186, -0.136, -0.08, -0.031, 0]

        /// Applied to sRGB-encoded channels after the finishing curve, not to display light.
        package var encoded: Bool
        /// The amplitude is alpha + beta · (log₂ of the picture's 1st percentile + 8), at most 5.
        package var alpha: Double
        package var beta: Double
        /// An amplitude that does not depend on the picture.
        package var fixed: Double?
        /// Positive Dehaze already darkens these tones.
        package var weight: Double

        package static func matrix(dehaze: Double) -> Toe {
            Toe(encoded: false, alpha: 1.5, beta: 0.3, fixed: nil, weight: fade(dehaze: dehaze))
        }

        package static func library(dehaze: Double) -> Toe {
            Toe(encoded: true, alpha: 3.5, beta: 1.1, fixed: dehaze < 0 ? 1 : nil, weight: fade(dehaze: dehaze))
        }

        static func fade(dehaze: Double) -> Double { Swift.max(0, 1 - Swift.max(0, dehaze) / 50) }

        /// `p1` is the picture's 1st percentile of encoded luminance (`FittedModel.ImageLevels`).
        package func amplitude(p1: Double?) -> Double {
            if let fixed { return fixed * weight }
            guard let p1, p1 > 0 else { return 0 }
            let q = log2(FittedModel.srgbDecode(p1))
            return Swift.min(5, Swift.max(0, alpha + beta * (q + 8))) * weight
        }

        /// The offset in L* at `lightness`, for amplitude 1.
        package func offset(_ lightness: Double) -> Double {
            let k = Self.knots, d = encoded ? Self.libraryOffsets : Self.matrixOffsets
            guard lightness > 0, lightness < 100 else { return 0 }
            var i = 1
            while lightness > k[i] { i += 1 }
            let t = (lightness - k[i - 1]) / (k[i] - k[i - 1])
            return d[i - 1] + (d[i] - d[i - 1]) * t
        }

        /// One display-light value (luminance or channel) lowered at `amplitude`.
        package func level(_ y: Double, amplitude: Double) -> Double {
            let y = Swift.max(0, y)
            let lightness = y > 216.0 / 24389 ? 116 * cbrt(y) - 16 : y * 24389 / 27
            let moved = Swift.max(0, lightness + amplitude * offset(lightness))
            return moved > 8 ? pow((moved + 16) / 116, 3) : moved * 27 / 24389
        }

        /// The largest and smallest channels follow `level`; the middle one keeps its place.
        package func apply(_ p: [Double], amplitude: Double) -> [Double] {
            guard amplitude > 0 else { return p }
            func curve(_ x: Double) -> Double {
                guard encoded else { return level(x, amplitude: amplitude) }
                return FittedModel.srgbEncode(level(FittedModel.srgbDecode(x), amplitude: amplitude))
            }
            var c = p.map { Swift.max(0, $0) }
            if encoded { c = c.map { FittedModel.srgbEncode(Swift.min(1, $0)) } }
            let hi = c.max()!, lo = c.min()!
            let top = curve(hi), bottom = curve(lo)
            var out = c.map { hi > lo ? bottom + (top - bottom) * ($0 - lo) / (hi - lo) : bottom }
            if encoded { out = out.map(FittedModel.srgbDecode) }
            return out
        }
    }

    /// Parameters fitted on pairs of Lightroom RAW ramps. The curve sets
    /// the scale once per plan, leaving one luminance gain for each pixel.
    package struct SceneLevels: Codable, Equatable, Sendable {
        package let whiteScale, whiteRate, whiteSpan: Double
        package let blackLift, blackKnee: Double
        /// Raised Whites, fitted on Lightroom's own edits of RAW photos: how far the picture
        /// follows the scene response (none up to +15, all of it from +65), and that response's
        /// log2 gain for a level Y, `whiteGain` · 2^(`whiteFall` · min(0, log2(Y / W))) +
        /// `whiteStretch` · max(0, `whiteCeiling` − log2(W · `whiteScale`)), where W is the
        /// frame's white (`FittedModel.ImageLevels.white` holds log2 W): a lift relative to the
        /// frame's white, plus, at large amounts, a stretch of a dim frame's white towards clipping.
        /// Half of it is one gain on luminance, half each channel's own gain.
        package let whiteBlend, whiteGain, whiteFall, whiteStretch, whiteCeiling: Double

        /// Whites at or below this stays on the display side alone.
        package static let raisedWhitesStart = 15.0

        package init(whites: Double, blacks: Double, gray: Double, linear: Bool) {
            // With a linear profile Whites still turns at the lower scene
            // level measured on the ramps. Blacks keeps its own anchor.
            whiteScale = (linear ? exp2(1.03) : 1) / gray
            let amount = Swift.max(0, -whites / 100)
            whiteRate = -0.208351 * pow(amount, 0.096567)
            whiteSpan = 7.248642 * pow(amount, 1.348774)
            blackLift = gray * 0.38245 * pow(Swift.max(0, blacks / 100), 1.45998)
            blackKnee = gray * 0.34383
            let raised = Swift.max(0, whites / 100)
            whiteBlend = Swift.min(1, Swift.max(0, (whites - Self.raisedWhitesStart) / 50))
            whiteGain = 4.680093 * pow(raised, 2.619743)
            whiteFall = 0.854059
            whiteStretch = pow(raised, 3.526487)
            whiteCeiling = 2.306924
        }
    }

    /// Local Temperature and Tint, on display light (measured: Camera Raw shifts the rendered
    /// colours, not the scene's, so gains before the profile miss by 2–4 ΔE00): each pixel goes to
    /// scene light through `toScene` (as `rgbTone`), takes its adjustment's per-channel gains
    /// (`FittedModel.localWhiteBalanceGains`, as factors), and comes back through `toDisplay` (as
    /// `rgbTone`), blended in by the mask. `FittedModel.exposure` with a gain per channel.
    public struct Balance: Codable, Equatable, Sendable {
        public var toScene: Table
        public var toDisplay: Table
        public var local: [Local<[Double]>]

        public init(toScene: Table, toDisplay: Table, local: [Local<[Double]>]) {
            self.toScene = toScene
            self.toDisplay = toDisplay
            self.local = local
        }

        /// The fitted curves around `local`'s gains.
        public static func fitted(_ local: [Local<[Double]>]) -> Balance {
            let e = FittedModelParameters.fitted.exposure
            let top = e.displayToScene[e.displayToScene.count - 1]
            return Balance(
                toScene: RenderPlan.table(.sRGB) { FittedModel.interp($0, e.knots, e.displayToScene) },
                toDisplay: RenderPlan.table(.log2(minEV: -14, maxEV: Foundation.log2(top))) { FittedModel.interp($0, e.displayToScene, e.knots) },
                local: local)
        }
    }

    /// A local adjustment's Whites and Blacks, one table for each of R, G and B alike
    /// (`channels`), then its Contrast, hue-preserving (`tone`, as `rgbTone`); nil when 0.
    public struct LocalTone: Codable, Equatable, Sendable {
        public var channels: Table?
        public var tone: Table?

        public init(channels: Table? = nil, tone: Table? = nil) {
            self.channels = channels
            self.tone = tone
        }
    }

    /// Whites2012, Blacks2012 and Contrast2012 in the user's units (−100…100).
    public struct Levels: Codable, Equatable, Sendable {
        public var whites: Double
        public var blacks: Double
        public var contrast: Double

        public init(whites: Double, blacks: Double, contrast: Double) {
            self.whites = whites
            self.blacks = blacks
            self.contrast = contrast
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
    /// −1 softens to 1 sharpens), 0…1 for smoothing. The preview blur radius is a fraction of
    /// the long edge. SharpenRadius, Detail and Edge Masking use Camera Raw's units.
    public struct Detail: Codable, Equatable, Sendable {
        public var sharpen: Double
        public var radius: Double
        public var sharpenRadius: Double = 1
        public var sharpenDetail: Double = 25
        public var edgeMasking: Double = 0
        public var localSharpen: [Local<Double>] = []
        public var localSmooth: [Local<Double>] = []

        public init(sharpen: Double, radius: Double = 0.0006, localSharpen: [Local<Double>] = [], localSmooth: [Local<Double>] = []) {
            self.sharpen = sharpen
            self.radius = radius
            self.localSharpen = localSharpen
            self.localSmooth = localSmooth
        }
    }

    /// Post-crop vignette in the output frame. A RAW lightening vignette
    /// carries its scene white and takes squared distance as the table argument.
    /// A rendered vignette takes radius and acts after detail.
    public struct Vignette: Codable, Equatable, Sendable {
        public var lighten: Bool
        package var light: Light?
        /// EV when darkening, the share to white when lightening.
        public var byRadius: Table
        public var toScene: Table
        public var toDisplay: Table

        /// The fitted vignette (`FittedModel.postCropVignette`): `amount` −1…1, `midpoint` and
        /// `feather` 0…1, `roundness` −1…1, as Camera Raw's sliders over 100.
        public init(amount: Double, midpoint: Double = 0.5, roundness: Double = 0, feather: Double = 0.5) {
            self.init(amount: amount, midpoint: midpoint, roundness: roundness, feather: feather, light: nil)
        }

        init(amount: Double, midpoint: Double, roundness: Double, feather: Double, light: Light?) {
            self.light = light
            lighten = amount > 0
            let balance = Balance.fitted([])
            toScene = balance.toScene
            toDisplay = balance.toDisplay
            if light != nil {
                byRadius = Light.falloff(amount: amount, midpoint: midpoint, feather: feather)
                return
            }
            let (a, m, f, r) = (amount * 100, midpoint * 100, feather * 100, roundness * 100)
            // Along the diagonal u = v = d / 2, where the radius is d.
            byRadius = RenderPlan.table(.linear(min: 0, max: 1), count: 1024) { d in
                amount > 0
                    ? FittedModel.postCropVignetteWhiteBlend(u: d / 2, v: d / 2, amount: a, midpoint: m, feather: f, roundness: r)
                    : FittedModel.postCropVignette(u: d / 2, v: d / 2, amount: a, midpoint: m, feather: f, roundness: r)
            }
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
        struct Field: Codable, Equatable, Sendable {
            var strength: Double
            var cell: Double
            var roughness: Double
        }
        var native: Field?

        public init(strength: Double, size: Double, roughness: Double, seed: UInt32 = 0x6F73_6375) {
            self.strength = strength
            self.size = size
            self.roughness = roughness
            self.seed = seed
        }

        /// A preview averages away part of the grain. Interpolate up to a full-size frame,
        /// keeping the fine layer visible in a thumbnail and the cell bounded on a large export.
        package func field(longEdge: Double) -> (strength: Double, cell: Double, roughness: Double) {
            guard let native else { return (strength, Swift.max(0.5, size * longEdge), roughness) }
            let scale = Swift.min(1, Swift.max(0, (longEdge - 1024) / 3072))
            func mix(_ preview: Double, _ full: Double) -> Double { preview + scale * (full - preview) }
            return (mix(strength, native.strength), mix(size * 1024, native.cell), mix(roughness, native.roughness))
        }
    }

    /// Where a local adjustment applies: its mask, and the image it measures tone and colour ranges on.
    public struct MaskPlan: Codable, Equatable, Sendable {
        public var mask: Mask

        public init(mask: Mask) { self.mask = mask }
    }

    /// The destination. Convert linear ProPhoto to the requested primaries before clipping.
    public struct Output: Codable, Equatable, Sendable {
        public enum Space: String, Codable, Equatable, Sendable { case displayP3, sRGB }
        public var space: Space

        public init(space: Space = .displayP3) { self.space = space }

        /// Linear ProPhoto (D50) to the space's linear RGB (D65, Bradford), row-major. Display P3's
        /// is also how mask ranges are measured.
        public static func matrix(_ space: Space) -> [Double] { ProfileTables.fromProPhoto(space == .displayP3 ? 3 : 0) }
    }
}

// MARK: - From settings

private extension RawFacts {
    /// Standard deviation at 18% grey after baseline exposure. Use the capture's
    /// green channel so edits to exposure or white balance cannot change this weight.
    var lowLightWeight: Double {
        guard isMosaic, let model = noise.dropFirst().first ?? noise.first,
              (0...1).contains(model.scale), (0...1).contains(model.offset) else { return 0 }
        let gain = pow(2, baselineExposure)
        guard gain.isFinite, gain > 0 else { return 0 }
        let deviation = gain * model.deviation(at: 0.18 / gain)
        return deviation.isFinite ? ColorPipeline.smoothstep(0.004, 0.016, deviation) : 0
    }
}

private extension EmbeddedProfile {
    // Neutral ramp measured on a matrix-only Bayer DNG. Linear ProPhoto
    // in and out. Quarter stops near black, then uniform steps to white. Extrapolate the shoulder.
    static let matrixTone: RenderPlan.Table = {
        var inputs = [0.0]
        for i in -52 ... -14 { inputs.append(exp2(Double(i) / 4)) }
        for i in 4 ... 40 { inputs.append(Double(i) / 40) }
        inputs += [1.25, 1.5, 2, 3, 4, 8]
        let outputs: [Double] = [
            0.0000000, 0.0000003, 0.0000030, 0.0000031, 0.0000080, 0.0000126, 0.0000207, 0.0000361,
            0.0000579, 0.0000790, 0.0001399, 0.0001980, 0.0002859, 0.0004047, 0.0005516, 0.0007229,
            0.0009133, 0.0011339, 0.0013994, 0.0017216, 0.0021133, 0.0025657, 0.0030521, 0.0036345,
            0.0043547, 0.0052842, 0.0064650, 0.0080340, 0.0101035, 0.0128869, 0.0165925, 0.0214949,
            0.0279416, 0.0362887, 0.0469224, 0.0603204, 0.0771479, 0.0983544, 0.1249395, 0.1582735,
            0.1870489, 0.2517259, 0.3133826, 0.3702998, 0.4229190, 0.4710845, 0.5144818, 0.5534085,
            0.5880351, 0.6195546, 0.6477941, 0.6736657, 0.6971767, 0.7185916, 0.7383698, 0.7563943,
            0.7731335, 0.7886140, 0.8028437, 0.8158558, 0.8280944, 0.8394245, 0.8499822, 0.8597902,
            0.8688213, 0.8773583, 0.8853059, 0.8927398, 0.8996726, 0.9060897, 0.9121763, 0.9178514,
            0.9231903, 0.9281915, 0.9328131, 0.9372220, 0.9413488, 0.9690000, 0.9818000, 0.9923000,
            0.9978000, 0.9990000, 1.0000000,
        ]
        return RenderPlan.table(.log2(minEV: -16, maxEV: 8)) { FittedModel.interp($0, inputs, outputs) }
    }()

    /// ProfileToneCurve is a list of linear input/output pairs. Validate it as a whole
    /// before replacing the fitted curve, including its accompanying exposure offset.
    var renderCurve: (curve: RenderPlan.Table, offset: Double)? {
        guard toneCurve.count >= 4, toneCurve.count.isMultiple(of: 2),
              toneCurve.first == 0, toneCurve[toneCurve.count - 2] == 1,
              (-16...16).contains(baselineExposureOffset) else { return nil }
        var inputs: [Double] = [], outputs: [Double] = []
        for i in stride(from: 0, to: toneCurve.count, by: 2) {
            let x = Double(toneCurve[i]), y = Double(toneCurve[i + 1])
            guard x > (inputs.last ?? -1), (0...1).contains(y), y >= (outputs.last ?? 0) else { return nil }
            inputs.append(x)
            outputs.append(y)
        }
        let curve = RenderPlan.table(.log2(minEV: -16, maxEV: 8)) { FittedModel.interp($0, inputs, outputs) }
        return (curve, baselineExposureOffset)
    }
}

extension RenderPlan {
    /// The plan for a photo's state. `aspect` is the developed image's width over height (before
    /// crop and rotation); `lens` the file's own distortion, as the RAW developer reports it;
    /// `orientation` the file's EXIF orientation, which stage 1 applied.
    ///
    /// `camera` is the EXIF Make of a RAW photo (empty when the file has none), nil for a photo that
    /// isn't RAW: a RAW starts at the fitted default exposure for its make
    /// (`FittedModel.defaultExposure`), and its black and white is the fitted monochrome treatment.
    public init(
        state: EditingState, defaults: PhotoDefaults, aspect: Double, camera: String? = nil, lens: WarpRectilinear? = nil,
        orientation: Int = 1, output: Output = Output(), rawFacts: RawFacts? = nil, focalLength35mm: Double? = nil
    ) {
        var rawFacts = rawFacts
        // What the camera showed beyond its file counts as the file's own.
        if let shown = defaults.baselineExposure, shown.isFinite, shown != 0 { rawFacts?.baselineExposure += shown }
        let camera = rawFacts?.make ?? camera
        let orientation = rawFacts?.orientation ?? orientation
        let lens = rawFacts?.lens ?? lens
        self.orientation = orientation
        // A creative profile's own settings add to the photo's, at its amount (Camera Raw keeps them in the look).
        var state = state
        // The default RAW grey mixer was fitted with Adobe Monochrome's own
        // settings cancelled. Apply them once, just as for a named preset.
        if camera != nil, state.develop.convertToGrayscale, state.profile == nil {
            state.profile = CreativeProfile(name: "Adobe Monochrome", tables: nil)
        }
        if let profile = state.profile, case let own = profile.effectiveSettings, !own.isEmpty {
            state.develop = state.develop.adding(own, times: profile.amount)
        }
        let d = state.develop
        let base = EditingState(defaults: defaults).develop
        // A very blue neutral can be beyond the highest editable temperature.
        // Opening it at the file's unbounded white would make a one-kelvin
        // change jump between two different whites at the end of the range.
        let asShot = d["Temperature"] == base["Temperature"] && d["Tint"] == base["Tint"]
            && defaults.temperature <= DevelopSpecs.spec(named: "Temperature")!.max
        var raw = RawDevelopment(whiteBalance: asShot ? .asShot : .temperature(kelvin: d["Temperature"], tint: d["Tint"]))
        if let shown = defaults.baselineExposure, shown.isFinite, shown != 0 { raw.baselineExposure = shown }
        // Preserve the independently fitted monochrome response. Files
        // with embedded colour data keep their own development path.
        let response = d.convertToGrayscale ? nil : rawFacts?.measuredCapture?.resolve(raw.whiteBalance)
        raw.response = response
        if camera != nil {
            raw.redHue = d["RedHue"]
            raw.redSaturation = d["RedSaturation"]
            raw.greenHue = d["GreenHue"]
            raw.greenSaturation = d["GreenSaturation"]
            raw.blueHue = d["BlueHue"]
            raw.blueSaturation = d["BlueSaturation"]
        }
        raw.luminanceSmoothing = d["LuminanceSmoothing"]
        raw.colorNoiseReduction = d["ColorNoiseReduction"]
        raw.luminanceNoiseReductionDetail = d["LuminanceNoiseReductionDetail"]
        raw.luminanceNoiseReductionContrast = d["LuminanceNoiseReductionContrast"]
        raw.colorNoiseReductionDetail = d["ColorNoiseReductionDetail"]
        raw.colorNoiseReductionSmoothness = d["ColorNoiseReductionSmoothness"]
        raw.lensProfileEnable = d["LensProfileEnable"] != 0
        raw.frames = state.frames.map { FrameMerge(way: $0.way) }
        self.raw = raw
        let frameAreas = state.frames?.areas ?? []
        masks = state.local.map { MaskPlan(mask: $0.mask) } + frameAreas.map { MaskPlan(mask: $0.mask) }
        areas = frameAreas.enumerated().map { FrameArea(mask: state.local.count + $0.offset, way: $0.element.way) }
        self.output = output
        var stages: [Stage] = []

        var geometry = RenderPlan.geometry(
            state.crop, aspect: aspect, develop: d, focalLength35mm: rawFacts?.capture.focalLength35mm ?? focalLength35mm, orientation: orientation)
        if raw.lensProfileEnable { geometry.lens = lens }
        if !geometry.isIdentity { stages.append(.geometry(geometry)) }

        let localGains: [Local<[Double]>] = state.local.enumerated().compactMap { index, adjustment in
            let a = adjustment.develop
            let ev = a["LocalExposure2012"]
            return ev == 0 ? nil : Local(mask: index, value: [Double](repeating: pow(2, ev), count: 3))
        }
        // Local Temperature and Tint: per-channel gains on display light (ToneCurve.balance).
        let localBalance: [Local<[Double]>] = state.local.enumerated().compactMap { index, adjustment in
            let a = adjustment.develop
            guard a["LocalTemperature"] != 0 || a["LocalTint"] != 0 else { return nil }
            let gains = FittedModel.localWhiteBalanceGains(temperature: a["LocalTemperature"] / 100, tint: a["LocalTint"] / 100).map { pow(2, $0) }
            return Local(mask: index, value: gains)
        }
        // A DNG with its own tone response (notably ProRAW) has already had its baseline
        // exposure and gain map applied by the developer. Its profile and the fitted camera
        // response are alternatives. Stacking them lifts shadows by more than a stop.
        let supplied = rawFacts?.profile.renderCurve
        let matrixOnly = rawFacts?.usesMatrixTone == true && !d.convertToGrayscale
        // Another maker's camera measured in the camera library, rather than an iPhone.
        let libraryMeasured = response != nil && camera?.trimmingCharacters(in: .whitespaces).lowercased() != "apple"
        let otherCamera = supplied == nil && (matrixOnly || libraryMeasured)
        let embedded = supplied ?? (matrixOnly ? (curve: EmbeddedProfile.matrixTone, offset: 0.0) : nil)
        let offset = embedded?.offset ?? (response == nil ? camera.map { FittedModel.defaultExposure(make: $0) } ?? 0 : 0)
        let exposure = d["Exposure2012"] + offset
        let rendered = camera == nil ? RenderedExposure(d, ev: exposure) : nil
        if exposure != 0 || rendered != nil || !localGains.isEmpty {
            var step = Exposure(gain: rendered == nil ? pow(2, exposure) : 1, local: localGains)
            step.rendered = rendered
            stages.append(.exposure(step))
        }

        // A RAW gets the fitted base: profile maps and base curve. Any other file is already a
        // picture, so like Camera Raw's embedded profile it keeps its own colours and tones.
        // The extra warm fit describes a noisy capture under tungsten light.
        // Setting a cool white balance on daylight must not introduce it. As the
        // edit moves away from tungsten, fade back to the ordinary response.
        let lowLight = rawFacts?.lowLightWeight
        let warm = FittedModel.tungstenWeight(
            make: camera ?? "", kelvin: Swift.max(defaults.temperature, d["Temperature"]), strength: lowLight ?? 1)
        let fitted = supplied == nil && camera != nil
        let look = fitted && !matrixOnly && response == nil ? FittedModel.colorLook(tungstenWeight: warm) : nil
        let maps = look.map { [HueSatMap(FittedModelParameters.fitted.profile.standard), HueSatMap($0)] } ?? []
        if embedded != nil || fitted || d["ShadowTint"] != 0 {
            var profile = Profile(maps: maps, shadowTint: d["ShadowTint"] / 100)
            // Even an identity DNG curve moves the middle channel if a negative
            // primary enters the hue ratio. Preserve headroom above white.
            if let response, let rawFacts {
                profile.response = response
                profile.sceneGain = exp2(rawFacts.baselineExposure + exposure)
            } else if embedded != nil { profile.blackFloorWeight = 1 }
            else if look != nil, warm > 0 { profile.blackFloorWeight = warm }
            stages.append(.profile(profile))
        }

        func amounts(_ develop: Develop, prefix: String) -> AdaptiveTone.Amounts {
            AdaptiveTone.Amounts(
                highlights: develop["\(prefix)Highlights2012"] / 100, shadows: develop["\(prefix)Shadows2012"] / 100,
                clarity: develop[prefix.isEmpty ? "Clarity2012" : "LocalClarity2012"] / 100,
                texture: develop[prefix.isEmpty ? "Texture" : "LocalTexture"] / 100,
                // Measured: local Dehaze is stronger than the photo's own by `localDehazeScale`.
                dehaze: prefix.isEmpty ? develop["Dehaze"] / 100 : develop["LocalDehaze"] / 100 * FittedModel.localDehazeScale())
        }
        let localTone = state.local.enumerated().compactMap { index, adjustment -> Local<AdaptiveTone.Amounts>? in
            let values = amounts(adjustment.develop, prefix: "Local")
            return values.isZero ? nil : Local(mask: index, value: values)
        }
        let requested = Levels(whites: d["Whites2012"], blacks: d["Blacks2012"], contrast: d["Contrast2012"])
        // Whites above +15 keeps its display curve and blends in its scene response
        // (`SceneLevels.whiteBlend`), so up to +15 nothing changes.
        let sceneLevels = rawFacts?.isMosaic == true && !d.convertToGrayscale
            && (requested.whites < 0 || requested.blacks > 0 || requested.whites > SceneLevels.raisedWhitesStart)
        var display = requested
        if sceneLevels {
            display.whites = Swift.max(0, display.whites)
            display.blacks = Swift.min(0, display.blacks)
        }
        let levels = display.whites != 0 || display.blacks != 0 || display.contrast != 0 ? display : nil
        let global = amounts(d, prefix: "")
        if !global.isZero || !localTone.isEmpty {
            var tone = AdaptiveTone(amounts: global, local: localTone)
            if fitted, rawFacts?.isMosaic == true, global.shadows > 0 || global.highlights < 0 {
                tone.shadowExposureEV = d["Exposure2012"]
                if global.shadows > 0 {
                    tone.shadowLevels = requested
                    tone.shadowCorrectionWeight = ShadowResponse.weight(baselineEV: rawFacts?.baselineExposure ?? 0)
                    if global.highlights > 0, let baseline = rawFacts?.baselineExposure, baseline.isFinite {
                        // Changing the white balance does not change how much the
                        // sensor had to amplify the recorded light.
                        tone.shadowAmplification = (lowLight ?? 0) * ColorPipeline.smoothstep(2.5, 3.5, baseline)
                    }
                    // The phone calibration already accounts for the falloff in the upper
                    // midtones; the generic response and embedded profiles keep the full lift.
                    // Opposing controls share their gain.
                    if otherCamera {
                        tone.shadowTaper = ShadowResponse.taper(highlights: global.highlights, shadows: global.shadows,
                                                              exposure: d["Exposure2012"])
                    }
                }
            }
            // The wider response was measured under the same conditions as
            // the tungsten profile. Noise tags alone can be wildly overstated.
            if fitted, let lowLight, warm > 0 {
                // Fit the two responses separately. Lifting shadows also moves midtones
                // when Highlights is untouched, but only on the noisiest captures.
                let h = Swift.min(0, global.highlights), s = Swift.max(0, global.shadows)
                let recover = h * (1 + 0.55 * ColorPipeline.smoothstep(0, 0.55, -h))
                let lift = s * (1 + 0.55 * s * s)
                let ev = warm * (recover + lowLight * lift)
                if ev != 0 { tone.recoveryEV = ev }
                if ev < 0, raw.colorNoiseReduction < 1 {
                    // The largest change in the measured shadow response occurs
                    // between Colour Noise Reduction 0 and 1. Keep fractional edits continuous.
                    let unfiltered = 1 - ColorPipeline.smoothstep(0, 1, raw.colorNoiseReduction)
                    tone.shadowProtection = unfiltered * AdaptiveTone.protectionLimit(highlights: h, shadows: s)
                }
            }
            // Lowering Shadows reaches beyond the ordinary knee on noisy
            // tungsten captures. Meter the shot once, before a white balance
            // edit. Negative Highlights already have their own recovery.
            if fitted, global.shadows < 0, global.highlights >= 0, let lowLight, lowLight > 0 {
                let ambient = FittedModel.tungstenWeight(make: camera ?? "", kelvin: defaults.temperature, strength: lowLight)
                if ambient > 0 {
                    tone.shadowExposureEV = d["Exposure2012"]
                    tone.shadowDarkening = 1.5 * lowLight * ambient
                    tone.shadowBaselineEV = rawFacts?.baselineExposure ?? 0
                }
            }
            stages.append(.adaptiveTone(tone))
        }

        // Keep the vignette out of the whole-frame meter. A bright RAW vignette
        // shares adaptive tone's local gain before the camera curve compresses it.
        let vignette: Vignette? = {
            let amount = d["PostCropVignetteAmount"] / 100
            guard amount != 0 else { return nil }
            let roundness = d["PostCropVignetteRoundness"] / 100
            let light = amount > 0 && supplied == nil
                ? Vignette.Light.resolve(facts: rawFacts, raw: raw, exposure: exposure, roundness: roundness) : nil
            return Vignette(amount: amount, midpoint: d["PostCropVignetteMidpoint"] / 100,
                            roundness: roundness, feather: d["PostCropVignetteFeather"] / 100, light: light)
        }()
        if let vignette, vignette.light != nil { stages.append(.vignette(vignette)) }

        let localLevels = state.local.enumerated().compactMap { index, adjustment -> Local<LocalTone>? in
            let a = adjustment.develop
            let (whites, blacks, contrast) = (a["LocalWhites2012"] / 100, a["LocalBlacks2012"] / 100, a["LocalContrast2012"] / 100)
            guard whites != 0 || blacks != 0 || contrast != 0 else { return nil }
            func encoded(_ f: @escaping (Double) -> Double) -> Table {
                RenderPlan.table(.sRGB) { FittedModel.srgbDecode(f(FittedModel.srgbEncode(Swift.min(1, Swift.max(0, $0))))) }
            }
            return Local(mask: index, value: LocalTone(
                channels: whites == 0 && blacks == 0 ? nil : encoded { FittedModel.localTone(FittedModel.localTone($0, .blacks, blacks), .whites, whites) },
                tone: contrast == 0 ? nil : encoded { FittedModel.localTone($0, .contrast, contrast) }))
        }
        let baseCurve = embedded?.curve ?? response?.camera?.curve ?? look.map(RenderPlan.baseToneCurve)
        if sceneLevels || baseCurve != nil || levels != nil || !localLevels.isEmpty || !localBalance.isEmpty || otherCamera {
            var tone = ToneCurve(
                curve: baseCurve ?? RenderPlan.table(.sRGB) { $0 }, levels: levels, localTones: localLevels,
                balance: localBalance.isEmpty ? nil : Balance.fitted(localBalance))
            tone.response = response
            if otherCamera, rawFacts?.isMosaic == true {
                tone.toe = matrixOnly ? .matrix(dehaze: d["Dehaze"]) : .library(dehaze: d["Dehaze"])
            }
            if sceneLevels {
                tone.scene = SceneLevels(whites: requested.whites, blacks: requested.blacks, gray: tone.middleGray(),
                                         linear: rawFacts?.profile.toneCurve == [0, 0, 1, 1])
            }
            if look != nil {
                if warm > 0 { tone.shoulder = 0.8 * warm }
                tone.greenKnee = 0.035
            }
            stages.append(.toneCurve(tone))
        }

        if let profile = state.profile, let cube = ColorPipeline.profileCube(profile, size: 33) {
            stages.append(.creativeProfile(Cube(size: 33, input: .gamma18, output: .gamma18, values: RenderPlan.rgb(cube))))
        }

        let colour = RenderPlan.pointColorCube(state, raw: camera != nil)
        // A fitted black and white profile is rendered inside point colour (`FittedModel.monochrome`),
        // not as a cube of tables.
        let localColour = state.local.enumerated().compactMap { index, adjustment -> Local<Cube>? in
            RenderPlan.localColorCube(adjustment).map { Local(mask: index, value: $0) }
        }
        if colour != nil || !localColour.isEmpty { stages.append(.pointColor(PointColor(cube: colour, local: localColour))) }

        // Neither the RAW decoder nor the raster reader applies sharpening.
        let sharpen = Swift.min(1, d["Sharpness"] / 150)
        let localSharpen = state.local.enumerated().compactMap { index, a in a.develop["LocalSharpness"] == 0 ? nil : Local(mask: index, value: a.develop["LocalSharpness"] / 100) }
        let localSmooth = state.local.enumerated().compactMap { index, a in
            a.develop["LocalLuminanceNoise"] <= 0 ? nil : Local(mask: index, value: a.develop["LocalLuminanceNoise"] / 100)
        }
        if sharpen != 0 || !localSharpen.isEmpty || !localSmooth.isEmpty {
            var detail = Detail(sharpen: sharpen, localSharpen: localSharpen, localSmooth: localSmooth)
            if sharpen > 0 { detail.radius = 0.55 / 1024 }
            detail.sharpenRadius = d["SharpenRadius"]
            detail.sharpenDetail = d["SharpenDetail"]
            detail.edgeMasking = d["SharpenEdgeMasking"]
            stages.append(.detail(detail))
        }

        if let vignette, vignette.light == nil { stages.append(.vignette(vignette)) }
        if d["HalationAmount"] > 0 {
            stages.append(
                .halation(
                    Halation(
                        strength: d["HalationAmount"] / 100 * 0.8, radius: 0.003 + d["HalationRadius"] / 100 * 0.03,
                        threshold: ColorPipeline.decode(0.5 + d["HalationThreshold"] / 100 * 0.45), color: [1, 0.22, 0.06])))
        }
        if d["GrainAmount"] > 0 {
            stages.append(.grain(FittedModel.grain(amount: d["GrainAmount"], size: d["GrainSize"], frequency: d["GrainFrequency"])))
        }
        self.stages = stages
        if rawFacts?.isMosaic == true { previewExposure = d["Exposure2012"] }
    }

    /// The crop, straightening, quarter turns and flips, then the perspective sliders, manual
    /// distortion and lens vignetting (`FittedModel`), as one map from output to source.
    /// Where a place on the upright developed image ((u, v), fractions from its top-left) is on
    /// the sensor, by EXIF `orientation`: (x, y), fractions of the sensor's rows and columns from
    /// its first. The sensor is the developed image's width × height, swapped for 5 to 8.
    public static func sensorPoint(_ u: Double, _ v: Double, orientation: Int) -> (Double, Double) {
        switch orientation {
        case 2: return (1 - u, v)
        case 3: return (1 - u, 1 - v)
        case 4: return (u, 1 - v)
        case 5: return (v, u)
        // The sensor's first row is the upright picture's right side, its first column the top.
        case 6: return (v, 1 - u)
        case 7: return (1 - v, 1 - u)
        // The sensor's first row is the upright picture's left side, its first column the bottom.
        case 8: return (1 - v, u)
        default: return (u, v)
        }
    }

    static func geometry(_ crop: Crop, aspect: Double, develop d: Develop = .photo, focalLength35mm: Double? = nil, orientation: Int = 1) -> Geometry {
        let perspective = ["PerspectiveVertical", "PerspectiveHorizontal", "PerspectiveRotate", "PerspectiveAspect", "PerspectiveX", "PerspectiveY"].contains { d[$0] != 0 }
            || d["PerspectiveScale"] != 100
        let manual = perspective || d["LensManualDistortionAmount"] != 0
        var geometry = framing(crop, aspect: aspect, canvas: manual)
        if perspective {
            // XMP transforms refer to the unrotated sensor. Conjugate the matrix once
            // so that resampling and the rest of the plan stay in the upright frame.
            let origin = sensorPoint(0, 0, orientation: orientation)
            let x = sensorPoint(1, 0, orientation: orientation)
            let y = sensorPoint(0, 1, orientation: orientation)
            let sensor = Matrix3([
                x.0 - origin.0, y.0 - origin.0, origin.0,
                x.1 - origin.1, y.1 - origin.1, origin.1,
                0, 0, 1,
            ])
            let p = FittedModel.perspective(
                vertical: d["PerspectiveVertical"], horizontal: d["PerspectiveHorizontal"], rotate: d["PerspectiveRotate"], scale: d["PerspectiveScale"],
                aspect: d["PerspectiveAspect"], x: d["PerspectiveX"], y: d["PerspectiveY"],
                imageAspect: (5...8).contains(orientation) ? 1 / aspect : aspect, focalLength35mm: focalLength35mm)
            let upright = sensor.inverse * Matrix3(p) * sensor
            geometry.homography = (upright * Matrix3(geometry.homography)).m.map { abs($0) < 1e-12 ? 0 : $0 }
        }
        if d["LensManualDistortionAmount"] != 0 {
            let k = FittedModel.manualDistortion(amount: d["LensManualDistortionAmount"])
            geometry.distortion = [k[0], k[0] * k[1], k[0] * k[2], k[0] * k[3]]
        }
        if d["VignetteAmount"] != 0 {
            geometry.vignette = lensVignette(amount: d["VignetteAmount"], midpoint: d["VignetteMidpoint"])
        }
        return geometry
    }

    /// `FittedModel.vignetteGain` as its polynomial for one setting.
    static func lensVignette(amount: Double, midpoint: Double) -> LensVignette {
        let lens = FittedModelParameters.fitted.lens
        let a = Swift.min(abs(amount), lens.vignetteAmounts.last!)
        let terms = lens.vignetteCoefficients[0][0].count
        let coefficients = (0..<terms).map { j in
            let perMidpoint = (0..<lens.vignetteMidpoints.count).map { i in FittedModel.interp(a, lens.vignetteAmounts, lens.vignetteCoefficients[i].map { $0[j] }) }
            return FittedModel.interp(midpoint, lens.vignetteMidpoints, perMidpoint)
        }
        return LensVignette(coefficients: coefficients, exponent: amount > 0 ? 1 : -1)
    }

    /// The crop, straightening, quarter turns and flips alone.
    static func framing(_ crop: Crop, aspect: Double, canvas: Bool = false) -> Geometry {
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
        var geometry = Geometry(outputAspect: outWidth / outHeight, homography: rounded)
        if canvas { geometry.canvasHeight = outHeight }
        return geometry
    }

    /// Scene light to display light, paired with the selected RAW colour look.
    static func baseToneCurve(_ look: FittedModelParameters.ProfileMap) -> Table {
        let profile = FittedModelParameters.fitted.profile
        return table(.log2(minEV: -16, maxEV: 8)) { x in FittedModel.interp(x, profile.curveKnots, look.curve) }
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

    public static let pointColorSize = 33

    /// Develop settings as `FittedModel` reads them, with `rename` mapping local names to the
    /// global ones the model knows.
    static func fittedSettings(_ d: Develop, rename: [String: String] = [:]) -> FittedSettings {
        var numbers: [String: Double] = [:]
        for (name, value) in d.values { numbers[rename[name] ?? name] = value }
        numbers["ConvertToGrayscale"] = d.convertToGrayscale ? 1 : 0
        var curves: [String: [Double]] = [:]
        for (name, points) in d.curves where !d.isIdentityCurve(name) { curves[name] = points.flatMap { $0 } }
        return FittedSettings(numbers, curves: curves)
    }

    /// A cube over display-light ProPhoto, sRGB-encoded in and out.
    static func displayCube(size: Int = pointColorSize, _ apply: @Sendable (FittedModel.RGB) -> FittedModel.RGB) -> Cube {
        var values = [Float](repeating: 0, count: size * size * size * 3)
        let axis = (0..<size).map { ColorPipeline.decode(Double($0) / Double(size - 1)) }
        // One blue slice per task; each writes only its own part of the table.
        values.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let base = buffer.baseAddress!
            withoutActuallyEscaping(apply) { apply in
                DispatchQueue.concurrentPerform(iterations: size) { blue in
                    var offset = blue * size * size * 3
                    for green in 0..<size {
                        for red in 0..<size {
                            let out = apply(FittedModel.RGB(axis[red], axis[green], axis[blue]))
                            for channel in 0..<3 { base[offset + channel] = Float(ColorPipeline.encode(Swift.max(0, out[channel]))) }
                            offset += 3
                        }
                    }
                }
            }
        }
        return Cube(size: size, input: .sRGB, output: .sRGB, values: values)
    }

    /// Saturation, HSL or the gray mixer, Vibrance, point curves and colour grading
    /// (`FittedModel.point`), or nil when they change nothing.
    static func pointColorCube(_ state: EditingState, raw: Bool = false) -> Cube? {
        let look = state.profile.flatMap { $0.isFittedMonochrome && $0.tables == nil ? $0 : nil }
        let d = state.develop
        let curves = !(DevelopSpecs.curves.allSatisfy(d.isIdentityCurve) && ColorPipeline.parametricIsIdentity(d))
        var colourState = state
        colourState.develop.restore(["ShadowTint", "Dehaze"], from: Develop.photo)
        guard curves || !ColorPipeline.colorIsIdentity(colourState) || (raw && look != nil && d.convertToGrayscale) else { return nil }
        return pointColorCube(pointSettings(fittedSettings(d)), raw: raw, look: look?.name, lookAmount: look?.amount ?? 1)
    }

    /// The settings point colour reads (the rest change other stages), so a cube is kept for as
    /// long as they stay the same.
    static func pointSettings(_ settings: FittedSettings) -> FittedSettings {
        let prefixes = [
            "ColorGrade", "SplitToning", "HueAdjustment", "SaturationAdjustment", "LuminanceAdjustment", "GrayMixer", "Parametric", "ConvertToGrayscale",
        ]
        return FittedSettings(
            settings.numbers.filter { key, _ in key == "Saturation" || key == "Vibrance" || prefixes.contains { key.hasPrefix($0) } }, curves: settings.curves)
    }

    struct PointKey: Hashable {
        var numbers: [String: Double]
        var curves: [String: [Double]]
        var raw: Bool
        var look: String?
        var lookAmount: Double
        var size: Int
    }

    nonisolated(unsafe) static var pointCubes: [(PointKey, Cube)] = []
    static let pointCubesLock = NSLock()
    /// As many recent cubes as a strip of style tiles and the photo's own need.
    static let pointCubesKept = 16

    /// The point-colour cube for `settings`, from the last few made when one matches.
    static func pointColorCube(_ settings: FittedSettings, raw: Bool, look: String?, lookAmount: Double, size: Int = pointColorSize) -> Cube {
        let key = PointKey(numbers: settings.numbers, curves: settings.curves, raw: raw, look: look, lookAmount: lookAmount, size: size)
        pointCubesLock.lock()
        if let index = pointCubes.firstIndex(where: { $0.0 == key }) {
            let kept = pointCubes.remove(at: index)
            pointCubes.append(kept)
            pointCubesLock.unlock()
            return kept.1
        }
        pointCubesLock.unlock()
        let model = FittedModel.PointModel(settings, raw: raw, look: look, lookAmount: lookAmount)
        let cube = displayCube(size: size) { model.apply($0) }
        pointCubesLock.lock()
        pointCubes.removeAll { $0.0 == key }
        pointCubes.append((key, cube))
        if pointCubes.count > pointCubesKept { pointCubes.removeFirst() }
        pointCubesLock.unlock()
        return cube
    }

    /// A local adjustment's curves, HSL, grading and saturation (`FittedModel.point`, as the
    /// photo's own), then its hue turn, uniformity and toning (provisional, `ColorPipeline`).
    static func localColorCube(_ adjustment: LocalAdjustment) -> Cube? {
        let a = adjustment.develop
        let point = !adjustment.colorIsIdentity || a["LocalSaturation"] != 0
        // Pure: it reads only values it captured, so slices of the table may share it.
        nonisolated(unsafe) let rest = ColorPipeline.localColor(adjustment)
        guard point || rest != nil else { return nil }
        var settings = fittedSettings(a, rename: ["LocalSaturation": "Saturation"])
        // Measured: local Saturation renders as the photo's own at another value.
        settings.numbers["Saturation"] = FittedModel.localSaturation(a["LocalSaturation"] / 100)
        let toP3 = ProfileTables.fromProPhoto(3)
        let fromP3 = ProfileTables.toProPhoto(3)
        let model = point ? FittedModel.PointModel(settings) : nil
        return displayCube { linear in
            var out = model?.apply(linear) ?? linear
            if let rest {
                let p3 = ProfileTables.times(toP3, [out.x, out.y, out.z]).map { ColorPipeline.encode(Swift.max(0, $0)) }
                var (r, g, b) = (p3[0], p3[1], p3[2])
                rest(&r, &g, &b)
                let back = ProfileTables.times(fromP3, [r, g, b].map(ColorPipeline.decode))
                out = FittedModel.RGB(back[0], back[1], back[2])
            }
            return out
        }
    }
}

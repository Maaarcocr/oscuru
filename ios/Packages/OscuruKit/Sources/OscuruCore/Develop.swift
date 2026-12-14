import Foundation

/// Camera Raw's develop settings, by their own names: the `crs:` names an XMP preset or a
/// Lightroom profile uses, with Camera Raw's ranges and units. Oscuru's settings are these, so a
/// preset maps onto a photo setting for setting, and what the model knows about Lightroom applies
/// as it is. Only the settings the engine renders are here; an imported preset reports the rest.
///
/// Halation is Oscuru's own, with names of the same form.
public enum DevelopSpecs {
    static func spec(_ name: String, _ min: Double, _ max: Double, start: Double = 0, unit: String = "", _ description: String) -> ParamSpec {
        ParamSpec(name, min, max, start: start, unit: unit, description)
    }

    public static let light: [ParamSpec] = [
        spec("Exposure2012", -5, 5, unit: "stops", "Exposure in photographic stops, on linear scene light (in the RAW decoder for RAW files)."),
        spec("Contrast2012", -100, 100, "Contrast around mid-grey. Positive is an S-curve, negative flattens."),
        spec("Highlights2012", -100, 100, "Negative recovers bright areas (local, keeps their contrast); positive brightens them."),
        spec("Shadows2012", -100, 100, "Positive opens dark areas (local, keeps their contrast); negative deepens them."),
        spec("Whites2012", -100, 100, "The white point: positive brightens the top of the range and can clip, negative pulls it down."),
        spec("Blacks2012", -100, 100, "The black point: negative deepens and can clip, positive lifts (a matte look)."),
    ]

    public static let whiteBalance: [ParamSpec] = [
        spec("Temperature", 2000, 50000, start: 6500, unit: "K", "White balance in Kelvin: a higher value makes the photo warmer."),
        spec("Tint", -150, 150, "White balance tint: negative is greener, positive is more magenta."),
    ]

    public static let presence: [ParamSpec] = [
        spec("Texture", -100, 100, "Fine local contrast (small details). Negative smooths."),
        spec("Clarity2012", -100, 100, "Mid-size local contrast. Negative gives a soft glow."),
        spec("Dehaze", -100, 100, "Positive removes a veil (deeper blacks, more colour), negative adds one."),
        spec("Vibrance", -100, 100, "Saturation that favours muted colours and protects skin tones."),
        spec("Saturation", -100, 100, "Uniform saturation. -100 is black and white."),
    ]

    /// The parametric tone curve: four tonal regions, split at three points.
    public static let parametric: [ParamSpec] = [
        spec("ParametricHighlights", -100, 100, "Parametric curve: the brightest region."),
        spec("ParametricLights", -100, 100, "Parametric curve: the light midtones."),
        spec("ParametricDarks", -100, 100, "Parametric curve: the dark midtones."),
        spec("ParametricShadows", -100, 100, "Parametric curve: the darkest region."),
        spec("ParametricShadowSplit", 10, 70, start: 25, "Parametric curve: where shadows end and darks begin, 0 black to 100 white."),
        spec("ParametricMidtoneSplit", 20, 80, start: 50, "Parametric curve: where darks end and lights begin."),
        spec("ParametricHighlightSplit", 30, 90, start: 75, "Parametric curve: where lights end and highlights begin."),
    ]

    /// Camera Raw's eight colour ranges, as they appear in its setting names.
    public static let colorRanges = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]

    public static let hsl: [ParamSpec] = colorRanges.flatMap { range in
        [
            spec("HueAdjustment\(range)", -100, 100, "Shifts the hue of the \(range.lowercased()) range; ±100 is about ±30° around the colour wheel."),
            spec("SaturationAdjustment\(range)", -100, 100, "Saturation of the \(range.lowercased()) range. -100 removes its colour."),
            spec("LuminanceAdjustment\(range)", -100, 100, "Brightness of the \(range.lowercased()) range."),
        ]
    }

    /// How bright each colour range turns in black and white (with ConvertToGrayscale).
    public static let grayMixer: [ParamSpec] = colorRanges.map { range in
        spec("GrayMixer\(range)", -100, 100, "Black and white mix: how bright the \(range.lowercased()) range turns in black and white.")
    }

    public static let grading: [ParamSpec] = [
        spec("SplitToningShadowHue", 0, 360, unit: "°", "Colour grading, shadows: hue of the tint (0 red, 60 yellow, 120 green, 180 cyan, 240 blue, 300 magenta)."),
        spec("SplitToningShadowSaturation", 0, 100, "Colour grading, shadows: strength of the tint. 5 to 20 is a typical grade."),
        spec("ColorGradeShadowLum", -100, 100, "Colour grading, shadows: darkens or brightens them."),
        spec("ColorGradeMidtoneHue", 0, 360, unit: "°", "Colour grading, midtones: hue of the tint."),
        spec("ColorGradeMidtoneSat", 0, 100, "Colour grading, midtones: strength of the tint."),
        spec("ColorGradeMidtoneLum", -100, 100, "Colour grading, midtones: darkens or brightens them."),
        spec("SplitToningHighlightHue", 0, 360, unit: "°", "Colour grading, highlights: hue of the tint."),
        spec("SplitToningHighlightSaturation", 0, 100, "Colour grading, highlights: strength of the tint."),
        spec("ColorGradeHighlightLum", -100, 100, "Colour grading, highlights: darkens or brightens them."),
        spec("ColorGradeGlobalHue", 0, 360, unit: "°", "Colour grading, global: hue of a tint over every tone."),
        spec("ColorGradeGlobalSat", 0, 100, "Colour grading, global: strength of that tint."),
        spec("ColorGradeGlobalLum", -100, 100, "Colour grading, global: darkens or brightens everything."),
        spec("ColorGradeBlending", 0, 100, start: 50, "Colour grading: how much the three tonal ranges overlap. 0 is separated, 100 is broad."),
        spec("SplitToningBalance", -100, 100, "Colour grading: shifts the split between ranges. Positive gives highlights more of the image, negative shadows."),
    ]

    /// The hue and saturation of the three primaries, and a tint in the shadows.
    public static let calibration: [ParamSpec] = [
        spec("RedHue", -100, 100, "Calibration: turns the red primary. Positive toward orange and yellow, negative toward magenta. Every colour with red in it moves with it: skin, warm light."),
        spec("RedSaturation", -100, 100, "Calibration: colourfulness of the red primary, skin above all."),
        spec("GreenHue", -100, 100, "Calibration: turns the green primary. Positive toward cyan, negative toward yellow. Moves foliage, and skin a little."),
        spec("GreenSaturation", -100, 100, "Calibration: colourfulness of the green primary, foliage above all."),
        spec("BlueHue", -100, 100, "Calibration: turns the blue primary. Positive toward purple, negative toward cyan. Moves skies and water, and the shadows of warm colours."),
        spec("BlueSaturation", -100, 100, "Calibration: colourfulness of the blue primary. Positive gives the rich, clean colour of many film looks."),
        spec("ShadowTint", -100, 100, "Calibration: tint of the shadows only. Negative greener, positive more magenta."),
    ]

    public static let detail: [ParamSpec] = [
        spec("Sharpness", 0, 150, "Sharpening amount."),
        spec("SharpenRadius", 0.5, 3, start: 1, "Width of the edges sharpening affects, in pixels at full size."),
        spec("SharpenDetail", 0, 100, start: 25, "How much fine texture sharpening brings out."),
        spec("SharpenEdgeMasking", 0, 100, "Restricts sharpening to progressively stronger edges, leaving smooth areas alone."),
        spec("LuminanceSmoothing", 0, 100, "Luminance noise reduction."),
        spec("ColorNoiseReduction", 0, 100, "Colour noise reduction (RAW files only)."),
        spec("LuminanceNoiseReductionDetail", 0, 100, start: 50, "How much fine detail luminance noise reduction keeps. Higher keeps more, and more noise."),
        spec("LuminanceNoiseReductionContrast", 0, 100, "How much local contrast luminance noise reduction keeps. Higher keeps more, with a blotchier result."),
        spec("ColorNoiseReductionDetail", 0, 100, start: 50, "How much colour detail colour noise reduction keeps at small edges. Higher keeps more, and more colour specks."),
        spec("ColorNoiseReductionSmoothness", 0, 100, start: 50, "How evenly colour noise reduction smooths large blotches of colour noise."),
    ]

    /// Lens corrections and perspective, on the whole frame before the crop.
    public static let lens: [ParamSpec] = [
        spec("LensProfileEnable", 0, 1, start: 1, "1 corrects distortion and colour fringes using the geometry in the file. 0 disables those corrections. The file's vignetting correction always applies."),
        spec("LensManualDistortionAmount", -100, 100, "Distortion: positive straightens barrel distortion (lines bowing out), negative pincushion."),
        spec("VignetteAmount", -100, 100, "Lens vignetting, on the whole frame before the crop: positive brightens the corners, negative darkens them."),
        spec("VignetteMidpoint", 0, 100, start: 50, "Lens vignetting: how far from the centre it starts."),
        spec("DefringePurpleAmount", 0, 20, "Removes purple fringes along high-contrast edges."),
        spec("DefringePurpleHueLo", 0, 100, start: 30, "Purple fringe removal: the lower end of the hues treated as fringe."),
        spec("DefringePurpleHueHi", 0, 100, start: 70, "Purple fringe removal: the upper end of the hues treated as fringe."),
        spec("DefringeGreenAmount", 0, 20, "Removes green fringes along high-contrast edges."),
        spec("DefringeGreenHueLo", 0, 100, start: 40, "Green fringe removal: the lower end of the hues treated as fringe."),
        spec("DefringeGreenHueHi", 0, 100, start: 60, "Green fringe removal: the upper end of the hues treated as fringe."),
        spec("PerspectiveVertical", -100, 100, "Perspective: positive tilts the top away (straightens buildings shot from below), negative the bottom."),
        spec("PerspectiveHorizontal", -100, 100, "Perspective: positive turns the right side away, negative the left."),
        spec("PerspectiveRotate", -10, 10, unit: "degrees", "Perspective: turns the frame, clockwise positive."),
        spec("PerspectiveScale", 50, 150, start: 100, unit: "%", "Perspective: scales the corrected frame, to bring back what the correction pushed out or to trim empty corners."),
        spec("PerspectiveAspect", -100, 100, "Perspective: positive stretches the frame vertically, negative horizontally."),
        spec("PerspectiveX", -100, 100, "Perspective: moves the corrected frame sideways."),
        spec("PerspectiveY", -100, 100, "Perspective: moves the corrected frame up or down."),
    ]

    public static let effects: [ParamSpec] = [
        spec("PostCropVignetteAmount", -100, 100, "Vignette: negative darkens the corners of the cropped frame, positive lightens them."),
        spec("PostCropVignetteMidpoint", 0, 100, start: 50, "Vignette: how far from the centre it starts. Lower reaches further in."),
        spec("PostCropVignetteFeather", 0, 100, start: 50, "Vignette: how soft its edge is. 0 is a hard edge."),
        spec("PostCropVignetteRoundness", -100, 100, "Vignette: negative keeps it to the corners, like a rounded rectangle; 0 follows the frame's shape."),
        spec("GrainAmount", 0, 100, "Film grain strength. 0 is off; 10 to 30 is subtle, 40 and above is strong."),
        spec("GrainSize", 0, 100, start: 25, "Grain size: 0 is very fine, like slow film; 100 is coarse, like pushed fast film."),
        spec("GrainFrequency", 0, 100, start: 50, "Grain roughness: 0 is even and smooth, 100 is clumpy."),
        spec("HalationAmount", 0, 100, "Oscuru's own: the warm red glow film shows around bright highlights. 0 is off; 10 to 40 is typical."),
        spec("HalationRadius", 0, 100, start: 30, "Oscuru's own: how far the halation glow spreads."),
        spec("HalationThreshold", 0, 100, start: 70, "Oscuru's own: how bright an area must be to glow. Higher keeps it to the brightest highlights."),
    ]

    /// Every numeric photo setting.
    public static let global: [ParamSpec] = light + whiteBalance + presence + parametric + hsl + grayMixer + grading + calibration + detail + lens + effects

    /// The point tone curves: master, then red, green and blue. Points are [input, output], 0 to 255.
    public static let curves = ["ToneCurvePV2012", "ToneCurvePV2012Red", "ToneCurvePV2012Green", "ToneCurvePV2012Blue"]

    public static let grayscale = "ConvertToGrayscale"

    /// What a local adjustment changes inside its mask, relative to the rest of the photo.
    public static let localAdjustments: [ParamSpec] = [
        spec("LocalExposure2012", -4, 4, unit: "stops", "Brightness of the area, in stops."),
        spec("LocalContrast2012", -100, 100, "Contrast inside the area."),
        spec("LocalHighlights2012", -100, 100, "Negative darkens the area's bright tones, positive brightens them."),
        spec("LocalShadows2012", -100, 100, "Positive opens the area's dark tones, negative deepens them."),
        spec("LocalWhites2012", -100, 100, "Moves the area's white point: positive brightens its brightest tones, negative pulls them down."),
        spec("LocalBlacks2012", -100, 100, "Moves the area's black point: negative deepens its darkest tones, positive lifts them."),
        spec("LocalTemperature", -100, 100, "Positive is warmer than the rest of the photo, negative cooler."),
        spec("LocalTint", -100, 100, "Positive is more magenta than the rest of the photo, negative greener."),
        spec("LocalSaturation", -100, 100, "Saturation inside the area. -100 removes its colour."),
        spec("LocalHue", -180, 180, unit: "°", "Turns every colour inside the area around the colour wheel by this many degrees: positive turns red toward yellow, yellow toward green, blue toward magenta."),
        spec(
            "LocalUniformity", 0, 100,
            "Oscuru's own: evens out colour inside the area, pulling each hue toward the centre of the mask's colour range (`mask.color.hue`), so blotches of red and yellow on skin become one tone. 100 makes them all that hue. Needs a mask with a colour range."),
        spec("LocalClarity2012", -100, 100, "Mid-size local contrast inside the area. Negative softens."),
        spec("LocalDehaze", -100, 100, "Positive removes a veil inside the area, negative adds one."),
        spec("LocalTexture", -100, 100, "Fine detail inside the area (skin pores, foliage). Negative smooths it."),
        spec("LocalSharpness", -100, 100, "Sharpens the area; negative softens it."),
        spec("LocalLuminanceNoise", -100, 100, "Positive smooths grainy noise inside the area; negative takes away noise reduction."),
        spec("LocalToningHue", 0, 360, unit: "°", "The hue of a colour wash over the area (with LocalToningSaturation): 0 red, 60 yellow, 120 green, 240 blue."),
        spec("LocalToningSaturation", 0, 100, "How strongly the area is washed with LocalToningHue's colour, keeping its brightness."),
    ]

    /// Everything a local adjustment can set: its own settings, and the photo's colour tools.
    public static let local: [ParamSpec] = localAdjustments + hsl + grading

    /// The panels a photo is reset by, as in Lightroom.
    public static let sections: [String: [String]] = [
        "light": light.map(\.name),
        "whiteBalance": whiteBalance.map(\.name),
        "presence": presence.map(\.name),
        "curves": parametric.map(\.name) + curves,
        "hsl": hsl.map(\.name),
        "grayscale": grayMixer.map(\.name) + [grayscale],
        "grading": grading.map(\.name),
        "calibration": calibration.map(\.name),
        "detail": detail.map(\.name),
        "lens": lens.map(\.name),
        "effects": effects.map(\.name),
    ]
    public static let resetSections = ["all", "light", "whiteBalance", "presence", "curves", "hsl", "grayscale", "grading", "calibration", "detail", "lens", "effects", "local", "crop", "frames", "profile"]

    static let byName: [String: ParamSpec] = Dictionary(uniqueKeysWithValues: (global + localAdjustments).map { ($0.name, $0) })

    public static func spec(named name: String) -> ParamSpec? { byName[name] }

    /// The closest two curve points' inputs may be, on the 0–255 scale.
    public static let minCurveGap = 1.0
    public static let identityCurve: [[Double]] = [[0, 0], [255, 255]]
}

/// A set of develop settings by Camera Raw name: a photo's own (every global setting), or what a
/// local adjustment changes. Values are always valid: every change goes through `set`.
public struct Develop: Equatable, Sendable {
    /// Every numeric setting `specs` allows, at its value.
    public private(set) var values: [String: Double]
    /// The point curves, 0–255 points; each starts as a straight line.
    public private(set) var curves: [String: [[Double]]]
    public private(set) var convertToGrayscale: Bool
    /// The settings this one allows.
    let specs: [ParamSpec]
    let allowsCurves: Bool
    let allowsGrayscale: Bool

    /// Every global setting at its default.
    public static var photo: Develop { Develop(specs: DevelopSpecs.global, curves: true, grayscale: true) }
    /// No change anywhere: a new local adjustment.
    public static var local: Develop { Develop(specs: DevelopSpecs.local, curves: true, grayscale: false) }

    init(specs: [ParamSpec], curves allowsCurves: Bool, grayscale allowsGrayscale: Bool) {
        self.specs = specs
        self.allowsCurves = allowsCurves
        self.allowsGrayscale = allowsGrayscale
        values = Dictionary(uniqueKeysWithValues: specs.map { ($0.name, $0.defaultValue) })
        curves = allowsCurves ? Dictionary(uniqueKeysWithValues: DevelopSpecs.curves.map { ($0, DevelopSpecs.identityCurve) }) : [:]
        convertToGrayscale = false
    }

    public static func == (a: Develop, b: Develop) -> Bool {
        a.values == b.values && a.curves == b.curves && a.convertToGrayscale == b.convertToGrayscale
    }

    /// A setting's value, or 0 for one this set does not have.
    public subscript(name: String) -> Double { values[name] ?? 0 }

    /// These settings with `deltas` times `scale` added, each kept in its range; names this set
    /// does not have are left out.
    public func adding(_ deltas: [String: Double], times scale: Double) -> Develop {
        var out = self
        for (name, delta) in deltas {
            guard let value = values[name], let spec = specs.first(where: { $0.name == name }) else { continue }
            out.values[name] = Swift.min(spec.max, Swift.max(spec.min, value + delta * scale))
        }
        return out
    }

    public func curve(_ name: String) -> [[Double]] { curves[name] ?? DevelopSpecs.identityCurve }

    public func isIdentityCurve(_ name: String) -> Bool { curve(name).allSatisfy { abs($0[0] - $0[1]) < 1e-6 } }

    /// Names this set accepts, for error messages and the documentation.
    var names: [String] { specs.map(\.name) + (allowsCurves ? DevelopSpecs.curves : []) + (allowsGrayscale ? [DevelopSpecs.grayscale] : []) }

    /// Sets the given settings to absolute values, checking every one first: a value out of range
    /// or a name this set does not have changes nothing and throws. Settings left out keep their value.
    public mutating func set(_ settings: JSONValue, path: String) throws {
        guard let members = settings.objectValue else { throw StateError("\(path) must be an object, got \(settings.described)") }
        for key in members.keys.sorted() where !names.contains(key) {
            throw StateError("\(path) has no setting \"\(key)\". \(Develop.suggestion(for: key, in: names))")
        }
        var next = self
        for (name, value) in members {
            if DevelopSpecs.curves.contains(name) {
                next.curves[name] = try Develop.normalizeCurve("\(path).\(name)", value)
            } else if name == DevelopSpecs.grayscale {
                guard let flag = value.boolValue else { throw StateError("\(path).\(name) must be true or false, got \(value.described)") }
                next.convertToGrayscale = flag
            } else if let spec = specs.first(where: { $0.name == name }) {
                next.values[name] = try checkNumber("\(path).\(name)", value, (spec.min, spec.max))
            }
        }
        if allowsCurves || next.values["ParametricShadowSplit"] != nil {
            let splits = ["ParametricShadowSplit", "ParametricMidtoneSplit", "ParametricHighlightSplit"].compactMap { next.values[$0] }
            if splits.count == 3, !(splits[0] < splits[1] && splits[1] < splits[2]) {
                throw StateError(
                    "\(path): the parametric splits must rise: ParametricShadowSplit < ParametricMidtoneSplit < ParametricHighlightSplit (got \(splits.map(formatNumber).joined(separator: ", ")))")
            }
        }
        self = next
    }

    /// What to say about an unknown name: the settings it may have meant, or where to look.
    static func suggestion(for key: String, in names: [String]) -> String {
        let wanted = key.lowercased().filter(\.isLetter)
        let close = names.filter { name in
            let plain = name.lowercased().filter(\.isLetter)
            return !wanted.isEmpty && (plain.contains(wanted) || wanted.contains(plain))
        }
        if !close.isEmpty, close.count <= 8 { return "Did you mean \(close.joined(separator: ", "))?" }
        return "Settings are Camera Raw's own names (see DevelopSettings), e.g. \(names.prefix(6).joined(separator: ", "))."
    }

    /// Puts the named settings back to where `fresh` has them.
    mutating func restore(_ names: [String], from fresh: Develop) {
        for name in names {
            if DevelopSpecs.curves.contains(name) {
                if allowsCurves { curves[name] = fresh.curve(name) }
            } else if name == DevelopSpecs.grayscale {
                convertToGrayscale = fresh.convertToGrayscale
            } else if values[name] != nil {
                values[name] = fresh.values[name]
            }
        }
    }

    /// Checks and normalizes curve control points: sorted by input, inside 0–255, with distinct inputs.
    public static func normalizeCurve(_ path: String, _ points: JSONValue) throws -> [[Double]] {
        guard let list = points.arrayValue else { throw StateError("\(path) must be an array of [input, output] points, 0 to 255") }
        guard list.count >= 2 else { throw StateError("\(path) needs at least 2 points, got \(list.count)") }
        var result: [[Double]] = []
        for (index, point) in list.enumerated() {
            guard let pair = point.arrayValue, pair.count == 2 else { throw StateError("\(path)[\(index)] must be an [input, output] pair") }
            result.append([try checkNumber("\(path)[\(index)][0]", pair[0], (0, 255)), try checkNumber("\(path)[\(index)][1]", pair[1], (0, 255))])
        }
        result.sort { $0[0] < $1[0] }
        for index in 1..<result.count where result[index][0] - result[index - 1][0] < DevelopSpecs.minCurveGap {
            throw StateError(
                "\(path) has two points with (almost) the same input \(formatNumber(result[index][0])); inputs must differ by at least \(formatNumber(DevelopSpecs.minCurveGap))")
        }
        return result
    }

    /// Every setting, as scripts see it: numbers, curves as point lists, ConvertToGrayscale.
    public var json: JSONValue {
        var members = values.mapValues { JSONValue.number($0) }
        for (name, points) in curves { members[name] = .array(points.map { .array($0.map { .number($0) }) }) }
        if allowsGrayscale { members[DevelopSpecs.grayscale] = .bool(convertToGrayscale) }
        return .object(members)
    }

    /// Only what differs from no change: what a local adjustment shows.
    public var changedJSON: JSONValue {
        let fresh = Develop(specs: specs, curves: allowsCurves, grayscale: allowsGrayscale)
        guard case .object(let all) = json, case .object(let neutral) = fresh.json else { return [:] }
        return .object(all.filter { neutral[$0.key] != $0.value })
    }

    /// True when it is the same as a fresh set.
    public var isNeutral: Bool { self == Develop(specs: specs, curves: allowsCurves, grayscale: allowsGrayscale) }
}

/// Reads settings saved before Oscuru used Camera Raw's names (a photo's state, a local
/// adjustment, a style), as Camera Raw settings.
enum LegacySettings {
    static let global: [String: String] = [
        "exposureEV": "Exposure2012", "contrast": "Contrast2012", "highlights": "Highlights2012", "shadows": "Shadows2012",
        "whites": "Whites2012", "blacks": "Blacks2012", "temperature": "Temperature", "tint": "Tint", "texture": "Texture",
        "clarity": "Clarity2012", "dehaze": "Dehaze", "vibrance": "Vibrance", "saturation": "Saturation", "vignette": "PostCropVignetteAmount",
    ]
    static let local: [String: String] = [
        "exposureEV": "LocalExposure2012", "contrast": "LocalContrast2012", "highlights": "LocalHighlights2012", "shadows": "LocalShadows2012",
        "temperature": "LocalTemperature", "tint": "LocalTint", "saturation": "LocalSaturation", "hue": "LocalHue", "uniformity": "LocalUniformity",
        "clarity": "LocalClarity2012", "dehaze": "LocalDehaze",
    ]
    static let calibration = [
        "redHue": "RedHue", "redSaturation": "RedSaturation", "greenHue": "GreenHue", "greenSaturation": "GreenSaturation",
        "blueHue": "BlueHue", "blueSaturation": "BlueSaturation", "shadowTint": "ShadowTint",
    ]
    static let curves = ["rgb": "ToneCurvePV2012", "red": "ToneCurvePV2012Red", "green": "ToneCurvePV2012Green", "blue": "ToneCurvePV2012Blue"]
    static let detail = ["sharpening": "Sharpness", "noiseReduction": "LuminanceSmoothing", "colorNoiseReduction": "ColorNoiseReduction"]
    static let grain = ["amount": "GrainAmount", "size": "GrainSize", "roughness": "GrainFrequency"]
    static let halation = ["amount": "HalationAmount", "radius": "HalationRadius", "threshold": "HalationThreshold"]
    /// Range: hue, saturation (0–1), luminance (−1–1).
    static let grading = [
        "shadows": ("SplitToningShadowHue", "SplitToningShadowSaturation", "ColorGradeShadowLum"),
        "midtones": ("ColorGradeMidtoneHue", "ColorGradeMidtoneSat", "ColorGradeMidtoneLum"),
        "highlights": ("SplitToningHighlightHue", "SplitToningHighlightSaturation", "ColorGradeHighlightLum"),
    ]

    /// True when `json` holds settings in the old shape.
    static func isLegacy(_ json: JSONValue) -> Bool {
        ["global", "calibration", "hsl", "grading", "detail", "grain", "halation", "adjust"].contains { json[$0] != nil } || json["curves"]?["rgb"] != nil
    }

    /// The old sections of `json` as one set of Camera Raw settings. Unknown or malformed values are
    /// dropped: they were checked when saved, and what is left is checked again when it is set.
    static func develop(_ json: JSONValue, numbers numberSection: String = "global", names: [String: String] = global) -> JSONValue {
        var out: [String: JSONValue] = [:]
        func copy(_ section: JSONValue?, _ map: [String: String], scale: Double = 1) {
            for (old, value) in section?.objectValue ?? [:] {
                if let name = map[old], let number = value.doubleValue { out[name] = .number(number * scale) }
            }
        }
        copy(json[numberSection], names)
        copy(json["calibration"], calibration)
        copy(json["detail"], detail)
        copy(json["grain"], grain)
        copy(json["halation"], halation)
        for (old, points) in json["curves"]?.objectValue ?? [:] {
            guard let name = curves[old], let list = points.arrayValue else { continue }
            out[name] = .array(list.map { point in .array((point.arrayValue ?? []).map { .number(($0.doubleValue ?? 0) * 255) }) })
        }
        for (range, values) in json["hsl"]?.objectValue ?? [:] {
            let name = range.prefix(1).uppercased() + range.dropFirst()
            for (property, prefix) in [("hue", "HueAdjustment"), ("saturation", "SaturationAdjustment"), ("luminance", "LuminanceAdjustment")] {
                if let number = values[property]?.doubleValue { out[prefix + name] = .number(number) }
            }
        }
        if let grade = json["grading"] {
            for (range, names) in grading {
                if let number = grade[range]?["hue"]?.doubleValue { out[names.0] = .number(number) }
                if let number = grade[range]?["saturation"]?.doubleValue { out[names.1] = .number(number * 100) }
                if let number = grade[range]?["luminance"]?.doubleValue { out[names.2] = .number(number * 100) }
            }
            if let number = grade["blending"]?.doubleValue { out["ColorGradeBlending"] = .number(number * 100) }
            if let number = grade["balance"]?.doubleValue { out["SplitToningBalance"] = .number(number * 100) }
        }
        return .object(out)
    }
}

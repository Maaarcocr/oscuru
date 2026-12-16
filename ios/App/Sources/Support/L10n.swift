import Foundation
import OscuruCore
import OscuruFlow

/// What the app writes by putting the String Catalog's words together: a step's title, an amount of
/// credits, a change a script made. Every other string comes straight from Localizable.xcstrings
/// through the symbols Xcode generates for its keys (`Text(.libraryToday)`).
enum L10n {
    /// The prompts a person starts with, until they change them (`PromptStore`): a short title each, and the words sent.
    static var promptIdeas: [SavedPrompt] {
        [
            SavedPrompt(title: String(localized: .suggestCinematicLabel), text: String(localized: .suggestCinematic)),
            SavedPrompt(title: String(localized: .suggestSkyLabel), text: String(localized: .suggestSky)),
            SavedPrompt(title: String(localized: .suggestNaturalLabel), text: String(localized: .suggestNatural)),
            SavedPrompt(title: String(localized: .suggestMonoLabel), text: String(localized: .suggestMono)),
        ]
    }

    /// "Original · Apple iPhone 17 Pro · RAW"
    static func originalCaption(_ info: PhotoInfo) -> String {
        var parts = [String(localized: .threadOriginal)]
        if let model = info.model, !model.isEmpty { parts.append(model) }
        if info.isRaw { parts.append("RAW") }
        return parts.joined(separator: " · ")
    }

    /// "Step 3 · Failed"
    static func stepTitle(_ number: Int, _ outcome: Step.Outcome) -> String {
        let title = String(localized: .stepTitle(number))
        switch outcome {
        case .applied: return title
        case .running: return "\(title) · \(String(localized: .scriptRunning))"
        case .unchanged: return "\(title) · \(String(localized: .scriptUnchanged))"
        case .failed: return "\(title) · \(String(localized: .scriptFailed))"
        case .stopped: return "\(title) · \(String(localized: .scriptCutOff))"
        }
    }

    static func message(for error: ModelError) -> String {
        let summary: String
        switch error.kind {
        case .unauthorized: summary = String(localized: .errorKey)
        case .payment: summary = String(localized: .errorCredits)
        case .rateLimit: summary = String(localized: .errorRate)
        case .network: summary = String(localized: .errorNetwork)
        case .server, .invalidResponse: summary = String(localized: .errorServer)
        case .badRequest: summary = String(localized: .errorRequest)
        case .refused: summary = String(localized: .errorRefused)
        }
        return error.message.isEmpty ? summary : "\(summary)\n\(error.message)"
    }

    /// A change a script made, in words: "Highlights −45", "Blues saturation −10", "Tone curve".
    static func describe(_ change: StepChange) -> String {
        func signed(_ value: JSONValue) -> String {
            guard let number = value.doubleValue else { return value.described }
            let text = formatNumber(number).replacingOccurrences(of: "-", with: "−")
            return number > 0 ? "+\(text)" : text
        }
        func plain(_ value: JSONValue) -> String {
            value.doubleValue.map { formatNumber($0) } ?? value.described
        }
        var parts = change.path.split(separator: ".").map(String.init)
        if parts.count == 2, parts[0] == "develop" { parts = words(forSetting: parts[1]) }
        switch (parts.first ?? "", parts.count) {
        case ("global", 2):
            let name = parameter(parts[1])
            switch parts[1] {
            case "temperature": return "\(name) \(plain(change.to)) K"
            case "exposureEV": return "\(name) \(signed(change.to)) EV"
            default: return "\(name) \(signed(change.to))"
            }
        case ("detail", 2):
            return "\(parameter(parts[1])) \(plain(change.to))"
        case ("curves", 2):
            return curve(parts[1])
        case ("hsl", 3):
            return "\(color(parts[1])) \(property(parts[2])) \(signed(change.to))"
        case ("grading", 3):
            let value = parts[2] == "hue" ? "\(plain(change.to))°" : signed(change.to)
            return "\(String(localized: .changeGrading)) \(range(parts[1])) \(property(parts[2])) \(value)"
        case ("grading", 2):
            return "\(String(localized: .changeGrading)) \(property(parts[1])) \(plain(change.to))"
        case ("grain", 2):
            return "\(String(localized: .changeGrain)) \(effectProperty(parts[1])) \(plain(change.to))"
        case ("halation", 2):
            return "\(String(localized: .changeHalation)) \(effectProperty(parts[1])) \(plain(change.to))"
        case ("local", _):
            let names = (change.to.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
            return names.isEmpty ? String(localized: .changeLocalNone) : "\(String(localized: .changeLocal)) \(names.joined(separator: ", "))"
        case ("crop", _):
            return String(localized: .changeCrop)
        case ("frames", _):
            return String(localized: .changeFrames)
        case (let name, 1) where change.path.hasPrefix("develop."):
            // A Camera Raw setting with no words of its own: its name, as in Lightroom's presets.
            return change.to.boolValue.map { "\(name) \($0)" } ?? "\(name) \(signed(change.to))"
        default:
            return change.path
        }
    }

    /// A Camera Raw setting's name as the parts the descriptions above are made of:
    /// "HueAdjustmentBlue" is the hue of the blues, "ToneCurvePV2012Red" the red curve.
    private static func words(forSetting name: String) -> [String] {
        let global = [
            "Exposure2012": "exposureEV", "Contrast2012": "contrast", "Highlights2012": "highlights", "Shadows2012": "shadows", "Whites2012": "whites",
            "Blacks2012": "blacks", "Temperature": "temperature", "Tint": "tint", "Texture": "texture", "Clarity2012": "clarity", "Dehaze": "dehaze",
            "Vibrance": "vibrance", "Saturation": "saturation", "PostCropVignetteAmount": "vignette",
        ]
        if let old = global[name] { return ["global", old] }
        let detail = ["Sharpness": "sharpening", "LuminanceSmoothing": "noiseReduction", "ColorNoiseReduction": "colorNoiseReduction"]
        if let old = detail[name] { return ["detail", old] }
        let effects = [
            "GrainAmount": ["grain", "amount"], "GrainSize": ["grain", "size"], "GrainFrequency": ["grain", "roughness"],
            "HalationAmount": ["halation", "amount"], "HalationRadius": ["halation", "radius"], "HalationThreshold": ["halation", "threshold"],
        ]
        if let parts = effects[name] { return parts }
        let curves = ["ToneCurvePV2012": "rgb", "ToneCurvePV2012Red": "red", "ToneCurvePV2012Green": "green", "ToneCurvePV2012Blue": "blue"]
        if let channel = curves[name] { return ["curves", channel] }
        for (prefix, property) in [("HueAdjustment", "hue"), ("SaturationAdjustment", "saturation"), ("LuminanceAdjustment", "luminance")] where name.hasPrefix(prefix) {
            return ["hsl", name.dropFirst(prefix.count).lowercased(), property]
        }
        let grading = [
            "SplitToningShadowHue": ["shadows", "hue"], "SplitToningShadowSaturation": ["shadows", "saturation"], "ColorGradeShadowLum": ["shadows", "luminance"],
            "ColorGradeMidtoneHue": ["midtones", "hue"], "ColorGradeMidtoneSat": ["midtones", "saturation"], "ColorGradeMidtoneLum": ["midtones", "luminance"],
            "SplitToningHighlightHue": ["highlights", "hue"], "SplitToningHighlightSaturation": ["highlights", "saturation"],
            "ColorGradeHighlightLum": ["highlights", "luminance"],
        ]
        if let parts = grading[name] { return ["grading"] + parts }
        if name == "ColorGradeBlending" { return ["grading", "blending"] }
        if name == "SplitToningBalance" { return ["grading", "balance"] }
        return [name]
    }

    private static func parameter(_ name: String) -> String {
        switch name {
        case "exposureEV": return String(localized: .paramExposure)
        case "contrast": return String(localized: .paramContrast)
        case "highlights": return String(localized: .paramHighlights)
        case "shadows": return String(localized: .paramShadows)
        case "whites": return String(localized: .paramWhites)
        case "blacks": return String(localized: .paramBlacks)
        case "temperature": return String(localized: .paramTemperature)
        case "tint": return String(localized: .paramTint)
        case "texture": return String(localized: .paramTexture)
        case "clarity": return String(localized: .paramClarity)
        case "dehaze": return String(localized: .paramDehaze)
        case "vibrance": return String(localized: .paramVibrance)
        case "saturation": return String(localized: .paramSaturation)
        case "vignette": return String(localized: .paramVignette)
        case "sharpening": return String(localized: .paramSharpening)
        case "noiseReduction": return String(localized: .paramNoiseReduction)
        case "colorNoiseReduction": return String(localized: .paramColorNoiseReduction)
        default: return name
        }
    }

    private static func color(_ name: String) -> String {
        switch name {
        case "red": return String(localized: .colorRed)
        case "orange": return String(localized: .colorOrange)
        case "yellow": return String(localized: .colorYellow)
        case "green": return String(localized: .colorGreen)
        case "aqua": return String(localized: .colorAqua)
        case "blue": return String(localized: .colorBlue)
        case "purple": return String(localized: .colorPurple)
        case "magenta": return String(localized: .colorMagenta)
        default: return name
        }
    }

    private static func curve(_ channel: String) -> String {
        switch channel {
        case "red": return String(localized: .curveRed)
        case "green": return String(localized: .curveGreen)
        case "blue": return String(localized: .curveBlue)
        default: return String(localized: .curveRgb)
        }
    }

    private static func range(_ name: String) -> String {
        switch name {
        case "shadows": return String(localized: .rangeShadows)
        case "midtones": return String(localized: .rangeMidtones)
        default: return String(localized: .rangeHighlights)
        }
    }

    private static func property(_ name: String) -> String {
        switch name {
        case "hue": return String(localized: .propertyHue)
        case "saturation": return String(localized: .propertySaturation)
        case "luminance": return String(localized: .propertyLuminance)
        case "blending": return String(localized: .propertyBlending)
        default: return String(localized: .propertyBalance)
        }
    }

    private static func effectProperty(_ name: String) -> String {
        switch name {
        case "amount": return String(localized: .propertyAmount)
        case "size": return String(localized: .propertySize)
        case "roughness": return String(localized: .propertyRoughness)
        case "radius": return String(localized: .propertyRadius)
        default: return String(localized: .propertyThreshold)
        }
    }

    /// US dollars of model use as credits: a hundred to the dollar, in whole credits.
    static func credits(_ dollars: Double) -> String {
        let credits = Int((dollars * 100).rounded())
        if dollars > 0, credits < 1 { return String(localized: .creditsUnderOne) }
        return String(localized: .creditsCount(credits))
    }
}

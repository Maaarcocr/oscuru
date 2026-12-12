import Foundation

#if canImport(FoundationXML)
    import FoundationXML
#endif

/// A Lightroom or Camera Raw develop preset, read as a look.
///
/// Oscuru's settings are Camera Raw's own, so a preset's global settings carry over by name, and
/// its masks become local adjustments. What Oscuru does not have (the finer sharpening controls,
/// Upright, colour-range masks, parts of people) is listed, so the assistant can say what is
/// missing and make up for it with the tools it has.
public struct ImportedPreset: Equatable, Sendable {
    /// The preset's name, or the file's name when it has none.
    public var name: String
    /// The settings Oscuru has, clamped to their ranges.
    public var look: Look
    /// The profile the preset picks ("Adobe Color", "Adobe Monochrome", a creative profile), if any.
    public var profile: String?
    /// Camera Raw settings in the preset that Oscuru has no counterpart for, by name.
    public var unsupported: [String]
    /// How many of the preset's masks carried over, as the look's local adjustments.
    public var localAdjustments: Int

    /// What the assistant reads about the import.
    public var json: JSONValue {
        var members: [String: JSONValue] = [
            "name": .string(name), "settings": .object(look.settings),
            "unsupported": .array(unsupported.map { .string($0) }), "localAdjustments": .number(Double(localAdjustments)),
        ]
        if let profile { members["profile"] = .string(profile) }
        return .object(members)
    }
}

public enum PresetImport {
    /// File extensions of the presets it reads.
    public static let fileExtensions = ["xmp", "lrtemplate"]

    /// Reads an .xmp (Lightroom Classic 7.3 and later, Camera Raw, Lightroom) or .lrtemplate
    /// (older Lightroom Classic) develop preset.
    public static func read(_ data: Data, fileName: String) throws -> ImportedPreset {
        let fallbackName = (fileName as NSString).deletingPathExtension
        let raw: RawPreset
        if (fileName as NSString).pathExtension.lowercased() == "lrtemplate" {
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                throw StateError("\(fileName) is not a text file")
            }
            raw = try readTemplate(text, fileName: fileName)
        } else {
            raw = try readXMP(data, fileName: fileName)
        }
        return convert(raw, fallbackName: fallbackName)
    }

    // MARK: - Converting Camera Raw settings

    /// A preset's settings as the file has them, before Oscuru's checks.
    struct RawPreset {
        var name: String?
        var settings: [String: JSONValue] = [:]
        var lookName: String?
        var lookAmount = 1.0
        var lookGrayscale = false
        /// The look's own develop settings (numbers in its Parameters).
        var lookSettings: [String: Double] = [:]
        /// The look's table references (`RGBTable`, `LookTable`) and the tables by name (`Table_…`).
        var lookTables: [String: String] = [:]
        var tables: [String: String] = [:]
        /// Each local adjustment list (`localKeys`) as the file has it: corrections, each an object.
        var local: [String: [JSONValue]] = [:]
    }

    /// Keys that describe the preset rather than the edit.
    static let metadata: Set<String> = [
        "PresetType", "Cluster", "UUID", "SupportsAmount", "SupportsAmount2", "SupportsColor", "SupportsMonochrome",
        "SupportsHighDynamicRange", "SupportsNormalDynamicRange", "SupportsSceneReferred", "SupportsOutputReferred",
        "CameraModelRestriction", "Copyright", "ContactInfo", "Version", "ProcessVersion", "HasSettings", "HasCrop",
        "AlreadyApplied", "Name", "ShortName", "SortName", "Group", "Description", "RequiresRGBTables", "ToneCurveName",
        "ToneCurveName2012", "WhiteBalance", "CameraProfile", "CameraProfileDigest", "Look", "LookTable", "Table",
        "OverrideLookVignette", "PresetAmount", "Amount", "id", "uuid", "internalName", "title", "type", "version",
    ]

    /// Keys of local adjustments, each a list of them.
    static let localKeys: Set<String> = [
        "MaskGroupBasedCorrections", "GradientBasedCorrections", "CircularGradientBasedCorrections", "PaintBasedCorrections",
        "RetouchAreas",
    ]

    static func convert(_ raw: RawPreset, fallbackName: String) -> ImportedPreset {
        var settings: [String: JSONValue] = [:]
        var unsupported: [String] = []
        let customWhiteBalance = raw.settings["WhiteBalance"].map { $0.stringValue.map { ["custom"].contains($0.lowercased()) } ?? false } ?? true
        for (key, value) in raw.settings where !metadata.contains(key) && !localKeys.contains(key) && !key.hasPrefix("Table_") {
            if (key == "Temperature" || key == "Tint") && !customWhiteBalance { continue }
            // Oscuru's vignette is Camera Raw's highlight priority style (its own presets all use it).
            if key == "PostCropVignetteStyle", number(value) == 1 { continue }
            if key == "PostCropVignetteHighlightContrast", number(value) == 0 { continue }
            if let spec = DevelopSpecs.spec(named: key), DevelopSpecs.global.contains(where: { $0.name == key }) {
                guard let number = number(value) else {
                    unsupported.append(key)
                    continue
                }
                settings[key] = .number(min(spec.max, max(spec.min, number)))
            } else if DevelopSpecs.curves.contains(key) {
                guard let points = curve(value) else {
                    unsupported.append(key)
                    continue
                }
                if points.allSatisfy({ abs($0[0] - $0[1]) < 1e-6 }) { continue }
                settings[key] = .array(points.map { .array($0.map { .number($0) }) })
            } else if key == DevelopSpecs.grayscale {
                if let flag = bool(value) { settings[key] = .bool(flag) } else { unsupported.append(key) }
            } else {
                unsupported.append(key)
            }
        }
        if raw.lookGrayscale || raw.lookName.map(isMonochromeLook) == true, settings[DevelopSpecs.grayscale] == nil {
            settings[DevelopSpecs.grayscale] = .bool(true)
        }
        // Lightroom fixes the splits' order; keep only splits that still rise once clamped.
        let splitNames = ["ParametricShadowSplit", "ParametricMidtoneSplit", "ParametricHighlightSplit"]
        let splits = splitNames.map { settings[$0]?.doubleValue ?? DevelopSpecs.spec(named: $0)!.defaultValue }
        if !(splits[0] < splits[1] && splits[1] < splits[2]) { for name in splitNames { settings[name] = nil } }

        let (local, localNotes) = localAdjustments(raw.local)
        unsupported += localNotes

        let name = raw.name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        let profile = raw.lookName ?? raw.settings["CameraProfile"]?.stringValue
        var look = Look(settings: settings)
        look.local = local
        if let lookName = raw.lookName, CreativeProfile.isFittedMonochrome(lookName), settings[DevelopSpecs.grayscale] == .bool(true) {
            // Rendered from Oscuru's own fit of the profile, by name.
            look.profile = CreativeProfile(name: lookName, amount: min(2, max(0, raw.lookAmount)), tables: nil, settings: raw.lookSettings)
        } else if let lookName = raw.lookName {
            func table(_ key: String) -> String? { raw.lookTables[key].flatMap { raw.tables["Table_\($0)"] } }
            let (rgb, lookTable) = (table("RGBTable"), table("LookTable"))
            if rgb.flatMap(ProfileTables.rgbTable) != nil || lookTable.flatMap(ProfileTables.lookTable) != nil {
                let id = ProfileLibrary.shared.add(rgbTable: rgb, lookTable: lookTable)
                look.profile = CreativeProfile(name: lookName, amount: min(2, max(0, raw.lookAmount)), tables: id, settings: raw.lookSettings)
            }
        }
        return ImportedPreset(
            name: name, look: look, profile: profile, unsupported: unsupported.sorted(), localAdjustments: local.count)
    }

    // MARK: - Local adjustments

    /// Local settings as Camera Raw stores them (−1…1), times what makes them Oscuru's (Camera
    /// Raw's own slider units); measured on Lightroom Classic's renders.
    static let localScales: [String: Double] = [
        "LocalExposure2012": 4, "LocalContrast2012": 100, "LocalHighlights2012": 100, "LocalShadows2012": 100, "LocalWhites2012": 100,
        "LocalBlacks2012": 100, "LocalClarity2012": 100, "LocalTexture": 100, "LocalDehaze": 100, "LocalSaturation": 100, "LocalTemperature": 100,
        "LocalTint": 100, "LocalSharpness": 100, "LocalLuminanceNoise": 100, "LocalHue": 180, "LocalToningHue": 1, "LocalToningSaturation": 100,
    ]
    /// A local adjustment's curves by Camera Raw's name for them inside a correction.
    static let localCurves = ["MainCurve": "ToneCurvePV2012", "RedCurve": "ToneCurvePV2012Red", "GreenCurve": "ToneCurvePV2012Green", "BlueCurve": "ToneCurvePV2012Blue"]
    /// Correction members that describe it rather than what it changes.
    static let correctionMetadata: Set<String> = [
        "What", "CorrectionActive", "CorrectionAmount", "CorrectionName", "CorrectionSyncID", "CorrectionReferenceX", "CorrectionReferenceY",
        "CorrectionMasks", "LocalCurveRefineSaturation", "CorrectionRangeMask",
    ]

    /// A preset's masks as local adjustments, with notes on what of them could not come along.
    static func localAdjustments(_ lists: [String: [JSONValue]]) -> ([LocalAdjustment], [String]) {
        var state = EditingState()
        var notes: [String] = []
        for key in lists.keys.sorted() where !["MaskGroupBasedCorrections", "GradientBasedCorrections", "CircularGradientBasedCorrections"].contains(key) {
            notes.append("\(key) (\(lists[key]!.count))")
        }
        var index = 0
        for key in ["MaskGroupBasedCorrections", "GradientBasedCorrections", "CircularGradientBasedCorrections"] {
            for correction in lists[key] ?? [] {
                index += 1
                guard correction["CorrectionActive"].flatMap(bool) != false else { continue }
                var name = LocalAdjustment.cleanName(correction["CorrectionName"]?.stringValue ?? "")
                if name.isEmpty { name = "Mask \(index)" }
                while state.local.contains(where: { $0.name == name }) { name += " 2" }
                // Masks in groups are Version 2, where Camera Raw ignores a radial mask's Flipped (measured).
                let (mask, maskNotes) = self.mask(correction["CorrectionMasks"]?.arrayValue ?? [], flipped: key != "MaskGroupBasedCorrections")
                notes += maskNotes.map { "mask \"\(name)\": \($0)" }
                guard let mask else { continue }
                let amount = correction["CorrectionAmount"].flatMap(number) ?? 1
                var settings: [String: JSONValue] = [:]
                for (member, value) in correction.objectValue ?? [:] where !correctionMetadata.contains(member) {
                    if let target = localCurves[member] {
                        if let points = curve(value), !points.allSatisfy({ abs($0[0] - $0[1]) < 1e-6 }) {
                            settings[target] = .array(points.map { .array($0.map { .number($0) }) })
                        }
                        continue
                    }
                    guard let number = number(value) else { continue }
                    if number == 0 { continue }
                    guard let scale = localScales[member], let spec = DevelopSpecs.spec(named: member) else {
                        if !["LocalPointColors", "LocalColorVariance"].contains(member) { notes.append("mask \"\(name)\": \(member)") }
                        continue
                    }
                    let scaled = member == "LocalToningHue" ? number
                        // Measured: ±2 EV at ±0.5, +4.75 / −5 at ±1 (FittedModel.localExposureEV).
                        : member == "LocalExposure2012" ? FittedModel.localExposureEV(number * amount) : number * scale * amount
                    settings[member] = .number(min(spec.max, max(spec.min, scaled)))
                }
                do {
                    try state.setLocal(name: .string(name), settings: ["mask": mask.json, "settings": .object(settings)])
                } catch {
                    notes.append("mask \"\(name)\": \(error)")
                }
            }
        }
        return (state.local, notes)
    }

    /// Whether a profile look is black and white by its name, for presets that name a look
    /// without its parameters: Lightroom's "B&W 01"…"B&W 12" and colour filters, and the
    /// monochrome profiles.
    static func isMonochromeLook(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespaces)
        return name.hasPrefix("B&W ") || name.hasPrefix("B&W\u{00A0}") || name.localizedCaseInsensitiveContains("monochrome")
    }

    /// A correction's masks as one `Mask`: adding (blend mode 0) joins an area, subtracting (1)
    /// cuts one out, subtracting an inverted one intersects; luminance and depth ranges narrow it.
    static func mask(_ masks: [JSONValue], flipped: Bool = false) -> (Mask?, [String]) {
        var notes: [String] = []
        var joined: [MaskArea] = []
        var subtract: [MaskArea] = []
        var intersect: [MaskArea] = []
        var luminance: ValueRange?
        var depth: ValueRange?
        for item in masks where item["MaskActive"].flatMap(bool) != false {
            let what = item["What"]?.stringValue ?? ""
            let inverted = item["MaskInverted"].flatMap(bool) ?? false
            let mode = item["MaskBlendMode"].flatMap(number) ?? 0
            if what == "Mask/RangeMask" {
                let range = item["CorrectionRangeMask"] ?? item
                if range["Invert"].flatMap(bool) == true {
                    notes.append("an inverted range")
                    continue
                }
                switch range["Type"].flatMap(number) {
                case 2:
                    // Where Camera Raw's values lie in rank (FittedModel.luminanceRangeRank, measured).
                    let values = (range["LumRange"]?.stringValue ?? "").split(separator: " ").compactMap { Double($0) }.map { FittedModel.luminanceRangeRank($0) }
                    if values.count == 4, var band = band(low: (values[0], values[1]), high: (values[2], values[3])) {
                        // Camera Raw's luminance range is of each pixel's rank among the photo's tones (measured).
                        band.rank = true
                        luminance = band
                    } else { notes.append("a luminance range") }
                case 3:
                    let low = range["DepthMin"].flatMap(number) ?? 0
                    let high = range["DepthMax"].flatMap(number) ?? 1
                    let feather = (range["DepthFeather"].flatMap(number) ?? 0) / 100 * 0.25
                    if let band = band(low: (low - feather, low + feather), high: (high - feather, high + feather)) { depth = band } else { notes.append("a depth range") }
                default:
                    notes.append("a colour range")
                }
                continue
            }
            guard var area = self.area(item, flipped: flipped) else {
                notes.append(what.isEmpty ? "an unknown mask" : what.replacingOccurrences(of: "Mask/", with: "").lowercased() + " " + (item["MaskSubType"]?.stringValue ?? ""))
                continue
            }
            if mode == 1 && inverted {
                intersect.append(area)
            } else if mode == 1 {
                subtract.append(area)
            } else {
                area.invert = area.invert != inverted
                joined.append(area)
            }
        }
        if joined.isEmpty, !intersect.isEmpty { joined.append(intersect.removeFirst()) }
        if joined.isEmpty, luminance != nil || depth != nil { joined.append(MaskArea(type: "frame")) }
        guard let first = joined.first else { return (nil, notes.isEmpty ? ["no mask Oscuru has"] : notes) }
        var mask = Mask(area: first)
        mask.add = Array(joined.dropFirst())
        mask.subtract = subtract
        mask.intersect = intersect
        mask.luminance = luminance
        mask.depth = depth
        return (mask, notes)
    }

    /// A band from its two soft edges (each from where it starts to where it is full), or nil
    /// when it is too narrow to keep.
    static func band(low: (Double, Double), high: (Double, Double)) -> ValueRange? {
        let from = min(1, max(0, (low.0 + low.1) / 2))
        let to = min(1, max(0, (high.0 + high.1) / 2))
        guard to - from >= 0.02 else { return nil }
        let feather = min(0.5, max(0.001, max(low.1 - low.0, high.1 - high.0) / 2))
        return ValueRange(from: from, to: to, feather: feather)
    }

    /// One of a correction's masks as an area, or nil when Oscuru has none like it.
    static func area(_ item: JSONValue, flipped: Bool = false) -> MaskArea? {
        func value(_ key: String) -> Double? { item[key].flatMap(number) }
        let position = { (v: Double) in min(1.5, max(-0.5, v)) }
        switch item["What"]?.stringValue {
        case "Mask/Gradient":
            guard let zeroX = value("ZeroX"), let zeroY = value("ZeroY"), let fullX = value("FullX"), let fullY = value("FullY") else { return nil }
            // A gradient whose ramp lies wholly outside the frame (as Lightroom stores a range
            // mask over the whole photo) covers the frame fully, or not at all.
            let dx = fullX - zeroX, dy = fullY - zeroY, length = dx * dx + dy * dy
            if length > 0 {
                let ramp = [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0)].map { ((($0.0 - zeroX) * dx + ($0.1 - zeroY) * dy) / length) }
                if ramp.allSatisfy({ $0 >= 1 }) { return MaskArea(type: "frame") }
                if ramp.allSatisfy({ $0 <= 0 }) {
                    var none = MaskArea(type: "frame")
                    none.invert = true
                    return none
                }
            }
            // Camera Raw places gradients on the sensor, before orientation and crop (measured).
            var area = MaskArea(type: "linear")
            area.space = "sensor"
            area.from = [position(fullX), position(fullY)]
            area.to = [position(zeroX), position(zeroY)]
            guard hypot(area.to[0] - area.from[0], area.to[1] - area.from[1]) >= 0.01 else { return nil }
            return area
        case "Mask/CircularGradient":
            guard let top = value("Top"), let left = value("Left"), let bottom = value("Bottom"), let right = value("Right") else { return nil }
            // Camera Raw's box on the sensor, before orientation and crop, and its angle as Camera Raw
            // turns it there (FittedModel.radialEllipse): all measured.
            var area = MaskArea(type: "radial")
            area.space = "sensor"
            area.x = position((left + right) / 2)
            area.y = position((top + bottom) / 2)
            area.width = min(3, max(0.02, abs(right - left)))
            area.height = min(3, max(0.02, abs(bottom - top)))
            area.angle = min(180, max(-180, value("Angle") ?? 0))
            area.feather = min(1, max(0, (value("Feather") ?? 50) / 100))
            area.invert = flipped && item["Flipped"].flatMap(bool) == true
            return area
        case "Mask/Image":
            switch (value("MaskSubType"), value("MaskSubCategoryID")) {
            case (1, _): return MaskArea(type: "subject")
            case (2, _), (0, 50006): return MaskArea(type: "sky")
            default: return nil
            }
        case "Mask/AllPhoto"?:
            return MaskArea(type: "frame")
        default:
            return nil
        }
    }

    static func number(_ value: JSONValue) -> Double? {
        if let number = value.doubleValue { return number.isFinite ? number : nil }
        guard var text = value.stringValue?.trimmingCharacters(in: .whitespaces) else { return nil }
        if text.hasPrefix("+") { text.removeFirst() }
        guard let number = Double(text), number.isFinite else { return nil }
        return number
    }

    static func bool(_ value: JSONValue) -> Bool? {
        if let flag = value.boolValue { return flag }
        switch value.stringValue?.lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    /// A curve as [input, output] points, 0–255, from "x, y" strings (XMP) or a flat list of
    /// numbers (.lrtemplate). Points too close together to keep apart are merged.
    static func curve(_ value: JSONValue) -> [[Double]]? {
        guard let list = value.arrayValue else { return nil }
        var points: [[Double]] = []
        if list.allSatisfy({ $0.doubleValue != nil }) {
            guard list.count.isMultiple(of: 2) else { return nil }
            for index in stride(from: 0, to: list.count, by: 2) { points.append([list[index].doubleValue!, list[index + 1].doubleValue!]) }
        } else {
            for item in list {
                let parts = (item.stringValue ?? "").split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard parts.count == 2 else { return nil }
                points.append(parts)
            }
        }
        points = points.map { $0.map { min(255, max(0, $0)) } }.sorted { $0[0] < $1[0] }
        var kept: [[Double]] = []
        for point in points {
            if let last = kept.last, point[0] - last[0] < DevelopSpecs.minCurveGap { continue }
            kept.append(point)
        }
        return kept.count >= 2 ? kept : nil
    }

    // MARK: - XMP

    static func readXMP(_ data: Data, fileName: String) throws -> RawPreset {
        let reader = XMPReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        guard parser.parse(), reader.sawCameraRaw else {
            throw StateError("\(fileName) is not a Lightroom or Camera Raw preset")
        }
        var preset = reader.preset
        let tree = XMPTree()
        let treeParser = XMLParser(data: data)
        treeParser.shouldProcessNamespaces = true
        treeParser.delegate = tree
        if treeParser.parse() {
            for element in tree.root.all(where: { $0.namespace == XMPReader.crs && PresetImport.localKeys.contains($0.name) }) {
                preset.local[element.name, default: []] += element.value.arrayValue ?? []
            }
        }
        return preset
    }

    /// An XMP document as a tree, for the nested structures (local adjustments) the flat reader skips.
    final class XMPTree: NSObject, XMLParserDelegate {
        final class Node {
            let namespace: String
            let name: String
            let attributes: [String: String]
            var children: [Node] = []
            var text = ""

            init(namespace: String, name: String, attributes: [String: String]) {
                self.namespace = namespace
                self.name = name
                self.attributes = attributes
            }

            func all(where match: (Node) -> Bool) -> [Node] {
                (match(self) ? [self] : []) + children.flatMap { $0.all(where: match) }
            }

            /// As JSON: an rdf:Seq, Bag or Alt inside becomes a list of its items; crs: attributes and
            /// crs: elements (also those inside an rdf:Description) become an object's members; a
            /// node with neither is its text.
            var value: JSONValue {
                if let list = children.first(where: { $0.namespace == XMPReader.rdf && ["Seq", "Bag", "Alt"].contains($0.name) }) {
                    return .array(list.children.filter { $0.namespace == XMPReader.rdf && $0.name == "li" }.map(\.value))
                }
                var members: [String: JSONValue] = [:]
                func take(_ node: Node) {
                    for (key, value) in node.attributes {
                        let (namespace, local) = XMPReader.split(key)
                        if namespace == XMPReader.crs || namespace == "crs" { members[local] = .string(value) }
                    }
                    for child in node.children {
                        if child.namespace == XMPReader.crs {
                            members[child.name] = child.value
                        } else if child.namespace == XMPReader.rdf, child.name == "Description" {
                            take(child)
                        }
                    }
                }
                take(self)
                return members.isEmpty ? .string(text.trimmingCharacters(in: .whitespacesAndNewlines)) : .object(members)
            }
        }

        let root = Node(namespace: "", name: "", attributes: [:])
        private var stack: [Node] = []

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
        ) {
            let node = Node(namespace: namespaceURI ?? "", name: name, attributes: attributes)
            (stack.last ?? root).children.append(node)
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { _ = stack.popLast() }
    }

    /// Reads the crs: settings of an XMP preset: attributes and simple elements, lists (curves),
    /// language alternatives (the name), the profile's Look, and local adjustment lists (counted).
    final class XMPReader: NSObject, XMLParserDelegate {
        static let crs = "http://ns.adobe.com/camera-raw-settings/1.0/"
        static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"

        var preset = RawPreset()
        var sawCameraRaw = false
        /// The crs: elements open around the current point.
        var path: [String] = []
        var text = ""
        var items: [JSONValue] = []

        /// The crs: property the parser is in at the top level, if any.
        var topProperty: String? { path.first }
        var inLook: Bool { path.first == "Look" }
        var inLocal: Bool { path.first.map { PresetImport.localKeys.contains($0) } ?? false }

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
        ) {
            text = ""
            if namespaceURI == XMPReader.crs {
                sawCameraRaw = true
                path.append(name)
                if path.count == 1 { items = [] }
            }
            if namespaceURI == XMPReader.rdf, name == "Description" {
                for (key, value) in attributes {
                    let (namespace, local) = XMPReader.split(key)
                    guard namespace == XMPReader.crs || namespace == "crs" || key.hasPrefix("crs:") else { continue }
                    sawCameraRaw = true
                    if local.hasPrefix("Table_") {
                        // Lightroom writes a look's tables at the top level, beside the settings.
                        preset.tables[local] = value
                    } else if path.isEmpty {
                        preset.settings[local] = .string(value)
                    } else if inLook, path.count == 1, local == "Name" {
                        preset.lookName = value
                    } else if inLook, path.count == 1, local == "Amount" {
                        preset.lookAmount = Double(value) ?? 1
                    } else if inLook, path.last == "Parameters", local == "ConvertToGrayscale" {
                        preset.lookGrayscale = value.lowercased() == "true"
                    } else if inLook, path.last == "Parameters", local == "RGBTable" || local == "LookTable" {
                        preset.lookTables[local] = value
                    } else if inLook, path.last == "Parameters", CreativeProfile.allowsSetting(local), let number = Double(value) {
                        preset.lookSettings[local] = number
                    }
                }
            }
        }

        /// Splits "crs:Exposure2012" or "{namespace}Exposure2012" into namespace and name.
        static func split(_ key: String) -> (String, String) {
            if let colon = key.lastIndex(of: ":"), !key.hasPrefix("http") {
                return (String(key[..<colon]), String(key[key.index(after: colon)...]))
            }
            return ("", key)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if namespaceURI == XMPReader.rdf, name == "li", path.count == 1, !inLocal, !inLook {
                items.append(.string(value))
            }
            if namespaceURI == XMPReader.crs, path.last == name {
                if path.count == 1 {
                    if name == "Name" {
                        preset.name = items.first?.stringValue
                    } else if inLook || inLocal {
                        // Read through attributes and counted above.
                    } else if !items.isEmpty {
                        preset.settings[name] = .array(items)
                    } else if !value.isEmpty {
                        preset.settings[name] = .string(value)
                    }
                    items = []
                } else if inLook, path.count == 2, name == "Name", !value.isEmpty {
                    preset.lookName = value
                }
                path.removeLast()
            }
            text = ""
        }
    }

    // MARK: - .lrtemplate

    static func readTemplate(_ text: String, fileName: String) throws -> RawPreset {
        var lua = LuaReader(text)
        let table: JSONValue
        do { table = try lua.readFile() } catch { throw StateError("\(fileName) is not a Lightroom preset: \(error)") }
        guard let settings = table["value"]?["settings"]?.objectValue else {
            throw StateError("\(fileName) is not a Lightroom develop preset")
        }
        var preset = RawPreset()
        preset.name = table["title"]?.stringValue ?? table["internalName"]?.stringValue
        for (key, value) in settings {
            if PresetImport.localKeys.contains(key) {
                preset.local[key, default: []] += value.arrayValue ?? value.objectValue.map { Array($0.values) } ?? []
            } else {
                preset.settings[key] = value
            }
        }
        return preset
    }

    /// Reads the Lua table an .lrtemplate holds (`s = { ... }`) as JSON: tables with only list
    /// items become arrays, others objects.
    struct LuaReader {
        struct Failure: Error, CustomStringConvertible {
            var description: String
        }

        let chars: [Character]
        var index = 0

        init(_ text: String) { chars = Array(text) }

        mutating func readFile() throws -> JSONValue {
            skipSpace()
            if let name = readName() {
                skipSpace()
                if name == "return" {
                    return try readValue()
                }
                guard peek == "=" else { throw Failure(description: "expected = after \(name)") }
                index += 1
            }
            return try readValue()
        }

        var peek: Character? { index < chars.count ? chars[index] : nil }

        mutating func skipSpace() {
            while let char = peek {
                if char.isWhitespace {
                    index += 1
                } else if char == "-", index + 1 < chars.count, chars[index + 1] == "-" {
                    index += 2
                    if peek == "[", let closing = longBracketLevel() {
                        _ = readLongString(level: closing)
                    } else {
                        while let next = peek, next != "\n" { index += 1 }
                    }
                } else {
                    return
                }
            }
        }

        mutating func readName() -> String? {
            guard let first = peek, first.isLetter || first == "_" else { return nil }
            var name = ""
            while let char = peek, char.isLetter || char.isNumber || char == "_" {
                name.append(char)
                index += 1
            }
            return name
        }

        mutating func readValue() throws -> JSONValue {
            skipSpace()
            guard let char = peek else { throw Failure(description: "unexpected end") }
            switch char {
            case "{": return try readTable()
            case "\"", "'": return .string(try readQuoted())
            case "[":
                guard let level = longBracketLevel() else { throw Failure(description: "unexpected [") }
                return .string(readLongString(level: level))
            default:
                if char.isNumber || char == "-" || char == "+" || char == "." { return try readNumber() }
                guard let name = readName() else { throw Failure(description: "unexpected \(char)") }
                switch name {
                case "true": return .bool(true)
                case "false": return .bool(false)
                case "nil": return .null
                default:
                    // A call such as ZSTR "$$$/Id=Text": the text after "=".
                    skipSpace()
                    let argument = try readValue()
                    if let text = argument.stringValue, text.hasPrefix("$$$/"), let equals = text.firstIndex(of: "=") {
                        return .string(String(text[text.index(after: equals)...]))
                    }
                    return argument
                }
            }
        }

        mutating func readNumber() throws -> JSONValue {
            var text = ""
            while let char = peek, char.isNumber || "+-.eExXabcdefABCDEF".contains(char) {
                text.append(char)
                index += 1
            }
            if text.hasPrefix("+") { text.removeFirst() }
            guard let number = Double(text) else { throw Failure(description: "bad number \(text)") }
            return .number(number)
        }

        mutating func readQuoted() throws -> String {
            let quote = chars[index]
            index += 1
            var result = ""
            while let char = peek {
                index += 1
                if char == quote { return result }
                if char == "\\", let next = peek {
                    index += 1
                    switch next {
                    case "n": result.append("\n")
                    case "t": result.append("\t")
                    case "r": result.append("\r")
                    default: result.append(next)
                    }
                } else {
                    result.append(char)
                }
            }
            throw Failure(description: "unterminated string")
        }

        /// The level of a long bracket ([[ or [==[) at the current point, or nil.
        func longBracketLevel() -> Int? {
            guard peek == "[" else { return nil }
            var cursor = index + 1
            var level = 0
            while cursor < chars.count, chars[cursor] == "=" {
                level += 1
                cursor += 1
            }
            return cursor < chars.count && chars[cursor] == "[" ? level : nil
        }

        mutating func readLongString(level: Int) -> String {
            index += level + 2
            if peek == "\n" { index += 1 }
            let closing = Array("]" + String(repeating: "=", count: level) + "]")
            var result = ""
            while index < chars.count {
                if chars[index] == "]", index + closing.count <= chars.count, Array(chars[index..<index + closing.count]) == closing {
                    index += closing.count
                    return result
                }
                result.append(chars[index])
                index += 1
            }
            return result
        }

        mutating func readTable() throws -> JSONValue {
            index += 1
            var list: [JSONValue] = []
            var members: [String: JSONValue] = [:]
            while true {
                skipSpace()
                guard let char = peek else { throw Failure(description: "unterminated table") }
                if char == "}" {
                    index += 1
                    break
                }
                if char == "[", longBracketLevel() == nil {
                    index += 1
                    let key = try readValue()
                    skipSpace()
                    guard peek == "]" else { throw Failure(description: "expected ]") }
                    index += 1
                    skipSpace()
                    guard peek == "=" else { throw Failure(description: "expected =") }
                    index += 1
                    let value = try readValue()
                    if let name = key.stringValue { members[name] = value } else if let number = key.doubleValue { members[formatNumber(number)] = value }
                } else {
                    let start = index
                    if let name = readName(), !["true", "false", "nil"].contains(name) {
                        skipSpace()
                        if peek == "=" {
                            index += 1
                            members[name] = try readValue()
                        } else {
                            index = start
                            list.append(try readValue())
                        }
                    } else {
                        index = start
                        list.append(try readValue())
                    }
                }
                skipSpace()
                if peek == "," || peek == ";" { index += 1 }
            }
            if members.isEmpty { return .array(list) }
            for (offset, item) in list.enumerated() { members[String(offset + 1)] = item }
            return .object(members)
        }
    }
}

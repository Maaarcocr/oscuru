import Foundation

#if canImport(FoundationXML)
    import FoundationXML
#endif

/// A Lightroom or Camera Raw develop preset, read as a look.
///
/// Oscuru's settings are Camera Raw's own, so a preset's global settings carry over by name. What
/// Oscuru does not have yet (lens corrections, the finer sharpening and vignette controls, local
/// masks, creative profiles) is listed, so the assistant can say what is missing and make up for
/// it with the tools it has.
public struct ImportedPreset: Equatable, Sendable {
    /// The preset's name, or the file's name when it has none.
    public var name: String
    /// The settings Oscuru has, clamped to their ranges.
    public var look: Look
    /// The profile the preset picks ("Adobe Color", "Adobe Monochrome", a creative profile), if any.
    public var profile: String?
    /// Camera Raw settings in the preset that Oscuru has no counterpart for, by name.
    public var unsupported: [String]
    /// Local adjustments (masks, gradients, brushes) the preset has; they are not imported.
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
        /// The look's table references (`RGBTable`, `LookTable`) and the tables by name (`Table_…`).
        var lookTables: [String: String] = [:]
        var tables: [String: String] = [:]
        var localAdjustments = 0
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
        if raw.lookGrayscale, settings[DevelopSpecs.grayscale] == nil { settings[DevelopSpecs.grayscale] = .bool(true) }
        // Lightroom fixes the splits' order; keep only splits that still rise once clamped.
        let splitNames = ["ParametricShadowSplit", "ParametricMidtoneSplit", "ParametricHighlightSplit"]
        let splits = splitNames.map { settings[$0]?.doubleValue ?? DevelopSpecs.spec(named: $0)!.defaultValue }
        if !(splits[0] < splits[1] && splits[1] < splits[2]) { for name in splitNames { settings[name] = nil } }

        let name = raw.name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        let profile = raw.lookName ?? raw.settings["CameraProfile"]?.stringValue
        var look = Look(settings: settings)
        if let lookName = raw.lookName {
            func table(_ key: String) -> String? { raw.lookTables[key].flatMap { raw.tables["Table_\($0)"] } }
            let (rgb, lookTable) = (table("RGBTable"), table("LookTable"))
            if rgb.flatMap(ProfileTables.rgbTable) != nil || lookTable.flatMap(ProfileTables.lookTable) != nil {
                let id = ProfileLibrary.shared.add(rgbTable: rgb, lookTable: lookTable)
                look.profile = CreativeProfile(name: lookName, amount: min(2, max(0, raw.lookAmount)), tables: id)
            }
        }
        return ImportedPreset(
            name: name, look: look, profile: profile, unsupported: unsupported.sorted(), localAdjustments: raw.localAdjustments)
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
        return reader.preset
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
            } else if namespaceURI == XMPReader.rdf, name == "li", path.count == 1, inLocal {
                preset.localAdjustments += 1
            }
            if namespaceURI == XMPReader.rdf, name == "Description" {
                for (key, value) in attributes {
                    let (namespace, local) = XMPReader.split(key)
                    guard namespace == XMPReader.crs || namespace == "crs" || key.hasPrefix("crs:") else { continue }
                    sawCameraRaw = true
                    if path.isEmpty {
                        preset.settings[local] = .string(value)
                    } else if inLook, path.count == 1, local == "Name" {
                        preset.lookName = value
                    } else if inLook, path.count == 1, local == "Amount" {
                        preset.lookAmount = Double(value) ?? 1
                    } else if local.hasPrefix("Table_") {
                        preset.tables[local] = value
                    } else if inLook, path.last == "Parameters", local == "ConvertToGrayscale" {
                        preset.lookGrayscale = value.lowercased() == "true"
                    } else if inLook, path.last == "Parameters", local == "RGBTable" || local == "LookTable" {
                        preset.lookTables[local] = value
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
                preset.localAdjustments += value.arrayValue?.count ?? value.objectValue?.count ?? 0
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

import Foundation

/// One development setting: its name, range and meaning. The validators, the documentation given
/// to the model, and the app all read these tables, so they cannot drift apart.
public struct ParamSpec: Sendable, Equatable {
    public let name: String
    public let min: Double
    public let max: Double
    public let defaultValue: Double
    public let unit: String
    public let description: String

    init(_ name: String, _ min: Double, _ max: Double, start defaultValue: Double = 0, unit: String = "", _ description: String) {
        self.name = name
        self.min = min
        self.max = max
        self.defaultValue = defaultValue
        self.unit = unit
        self.description = description
    }
}

/// What is not a develop setting: masks, the crop, and the names scripts use for colour ranges.
public enum Specs {
    public static let maskAreas = ["object", "subject", "people", "sky", "radial", "linear", "frame", "outline", "brush"]

    public static let cropAngle = ParamSpec(
        "angle", -45, 45, unit: "°",
        "Straighten angle. Positive turns the photo clockwise. The frame is trimmed so no empty corners show.")

    /// Colour ranges by their plain names, as image statistics report them.
    public static let colorRanges = ["red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta"]

    public static let minCropSize = 0.05
}

/// Thrown for any value that is out of range, of the wrong kind, or unknown. The message names the
/// setting and what is valid, because its reader is usually the model that wrote the script.
public struct StateError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Where a photo's settings start, when that is not the generic default: the as-shot white balance
/// and the initial sharpening and noise reduction for this capture.
public struct PhotoDefaults: Codable, Equatable, Sendable {
    public var temperature: Double
    public var tint: Double
    public var sharpening: Double
    // Older saved defaults have only the amount and use the standard radius and mask.
    public var sharpenRadius: Double?
    public var sharpenEdgeMasking: Double?
    public var noiseReduction: Double
    public var colorNoiseReduction: Double
    /// The camera's framing, from a zoom between lenses or a crop recorded in the RAW file.
    /// The rest of the frame is still there to zoom out to. Nil for the whole frame.
    public var framing: Crop?
    /// How the camera merged a shot's frames into the photo's file, when it kept them: where
    /// their merging starts. Nil for any other photo.
    public var frames: FrameMerge?
    /// How much brighter, in stops, the camera showed the shot than its file says: added to a RAW
    /// file's own baseline exposure after its development (which stays the file's), so the photo
    /// opens as the viewfinder showed it (phones whose RAW frames sit below what they show). Nil
    /// for any other photo.
    public var baselineExposure: Double?

    public init(
        temperature: Double = 6500, tint: Double = 0, sharpening: Double = 0, noiseReduction: Double = 0, colorNoiseReduction: Double = 0,
        framing: Crop? = nil, frames: FrameMerge? = nil
    ) {
        self.temperature = temperature
        self.tint = tint
        self.sharpening = sharpening
        self.noiseReduction = noiseReduction
        self.colorNoiseReduction = colorNoiseReduction
        self.framing = framing
        self.frames = frames
    }
}

/// Order of operations: flips, then rotation, then straightening (which trims the frame), then the
/// crop rectangle, given as fractions of that trimmed frame from its top-left corner.
public struct Crop: Codable, Equatable, Sendable {
    public var x: Double = 0
    public var y: Double = 0
    public var width: Double = 1
    public var height: Double = 1
    public var angle: Double = 0
    /// Quarter turns clockwise, in degrees: 0, 90, 180 or 270.
    public var rotation: Int = 0
    public var flipHorizontal = false
    public var flipVertical = false

    public init() {}

    /// The middle of the frame, `zoom` times closer: what a camera zoomed past its lens frames.
    public static func centered(zoom: Double) -> Crop {
        var crop = Crop()
        let side = 1 / max(1, zoom)
        crop.x = (1 - side) / 2
        crop.y = (1 - side) / 2
        crop.width = side
        crop.height = side
        return crop
    }
}

/// The non-destructive editing state: plain, serializable data that fully describes how a photo is
/// developed. Its shape is exactly the JSON that scripts and the model see.
///
/// The develop settings are Camera Raw's own (`DevelopSpecs`), so a Lightroom preset is a set of
/// them. Every mutating function validates first, so a state that exists is always a valid one.
public struct EditingState: Codable, Equatable, Sendable {
    /// The photo's develop settings, every one of them.
    public internal(set) var develop: Develop
    /// Adjustments to parts of the photo, applied in order.
    public var local: [LocalAdjustment]
    public var crop: Crop
    /// How a shot's frames are merged into the picture; nil unless the camera kept them.
    public var frames: FrameMerge?
    /// A creative profile from a Lightroom preset, applied after the base rendering; nil for none.
    public var profile: CreativeProfile?

    /// The state of an untouched photo: Camera Raw's defaults, with the photo's as-shot white
    /// balance and the RAW decoder's own sharpening and noise reduction.
    public init(defaults: PhotoDefaults = PhotoDefaults()) {
        var develop = Develop.photo
        func start(_ name: String, _ value: Double, whole: Bool = true) -> JSONValue {
            let spec = DevelopSpecs.spec(named: name)!
            let amount = whole ? value.rounded() : value
            return .number(amount.isFinite ? Swift.min(spec.max, Swift.max(spec.min, amount)) : spec.defaultValue)
        }
        try! develop.set(
            [
                "Temperature": start("Temperature", defaults.temperature), "Tint": start("Tint", defaults.tint),
                "Sharpness": start("Sharpness", defaults.sharpening), "LuminanceSmoothing": start("LuminanceSmoothing", defaults.noiseReduction),
                "SharpenRadius": start("SharpenRadius", defaults.sharpenRadius ?? develop["SharpenRadius"], whole: false),
                "SharpenEdgeMasking": start("SharpenEdgeMasking", defaults.sharpenEdgeMasking ?? develop["SharpenEdgeMasking"]),
                "ColorNoiseReduction": start("ColorNoiseReduction", defaults.colorNoiseReduction),
            ], path: "defaults")
        self.develop = develop
        local = []
        crop = defaults.framing ?? Crop()
        frames = defaults.frames
    }

    /// A develop setting's value.
    public func value(_ name: String) -> Double { develop[name] }

    // MARK: Validated changes

    /// Sets develop settings to the given absolute values. Settings left out keep their value.
    public mutating func set(_ settings: JSONValue) throws {
        try develop.set(settings, path: "set")
    }

    /// Creates the local adjustment called `name`, or changes it. A new one needs a mask; a mask
    /// given replaces the old one; settings left out keep their value (no change, for a new one).
    public mutating func setLocal(name nameValue: JSONValue, settings: JSONValue) throws {
        guard let raw = nameValue.stringValue, !LocalAdjustment.cleanName(raw).isEmpty else {
            throw StateError("a local adjustment needs a name: a non-empty string, got \(nameValue.described)")
        }
        let name = LocalAdjustment.cleanName(raw)
        let path = "local \"\(name)\""
        let input = try checkKeys(path, settings, ["mask", "settings"])
        let index = local.firstIndex { $0.name.lowercased() == name.lowercased() }
        var adjustment: LocalAdjustment
        if let index {
            adjustment = local[index]
            if let mask = input["mask"], mask != .null { adjustment.mask = try Mask.parse("\(path).mask", mask) }
        } else {
            guard let mask = input["mask"], mask != .null else {
                throw StateError("\(path) does not exist yet, so it needs a mask. Existing: \(local.isEmpty ? "none" : local.map(\.name).joined(separator: ", "))")
            }
            adjustment = LocalAdjustment(name: name, mask: try Mask.parse("\(path).mask", mask))
        }
        if let values = input["settings"], values != .null { try adjustment.develop.set(values, path: "\(path).settings") }
        if adjustment.develop["LocalUniformity"] > 0, adjustment.mask.color == nil {
            throw StateError(
                "\(path).settings.LocalUniformity evens colours toward the centre of the mask's colour range, so its mask needs one: mask.color, e.g. { hue: 25, range: 50 } for skin")
        }
        if let index { local[index] = adjustment } else { local.append(adjustment) }
    }

    public mutating func removeLocal(name nameValue: JSONValue) throws {
        guard let name = nameValue.stringValue.map(LocalAdjustment.cleanName), let index = local.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) else {
            throw StateError("there is no local adjustment named \(nameValue.described). Existing: \(local.isEmpty ? "none" : local.map(\.name).joined(separator: ", "))")
        }
        local.remove(at: index)
    }

    public func localAdjustment(named nameValue: JSONValue) throws -> LocalAdjustment {
        guard let name = nameValue.stringValue.map(LocalAdjustment.cleanName), let found = local.first(where: { $0.name.lowercased() == name.lowercased() }) else {
            throw StateError("there is no local adjustment named \(nameValue.described). Existing: \(local.isEmpty ? "none" : local.map(\.name).joined(separator: ", "))")
        }
        return found
    }

    public mutating func setCrop(_ settings: JSONValue) throws {
        let allowed = ["x", "y", "width", "height", "angle", "rotation", "flipHorizontal", "flipVertical"]
        let input = try checkKeys("crop", settings, allowed)
        var next = crop
        let unit = (min: 0.0, max: 1.0)
        let size = (min: Specs.minCropSize, max: 1.0)
        if let value = input["x"] { next.x = try checkNumber("crop.x", value, unit) }
        if let value = input["y"] { next.y = try checkNumber("crop.y", value, unit) }
        if let value = input["width"] { next.width = try checkNumber("crop.width", value, size) }
        if let value = input["height"] { next.height = try checkNumber("crop.height", value, size) }
        if let value = input["angle"] { next.angle = try checkNumber("crop.angle", value, (Specs.cropAngle.min, Specs.cropAngle.max)) }
        if let value = input["rotation"] {
            guard let number = value.doubleValue, [0, 90, 180, 270].contains(number) else {
                throw StateError("crop.rotation must be 0, 90, 180 or 270, got \(value.described)")
            }
            next.rotation = Int(number)
        }
        for key in ["flipHorizontal", "flipVertical"] {
            guard let value = input[key] else { continue }
            guard let flag = value.boolValue else { throw StateError("crop.\(key) must be true or false, got \(value.described)") }
            if key == "flipHorizontal" { next.flipHorizontal = flag } else { next.flipVertical = flag }
        }
        let epsilon = 1e-6
        if next.x + next.width > 1 + epsilon || next.y + next.height > 1 + epsilon {
            throw StateError(
                "crop rectangle leaves the frame: x + width and y + height must be at most 1 (got x \(formatNumber(next.x)), width \(formatNumber(next.width)), y \(formatNumber(next.y)), height \(formatNumber(next.height)))"
            )
        }
        crop = next
    }

    /// Puts one section (or everything) back to how the photo was opened.
    public mutating func reset(section: JSONValue = "all", defaults: PhotoDefaults) throws {
        guard let name = section.stringValue, DevelopSpecs.resetSections.contains(name) else {
            throw StateError("reset section must be one of \(DevelopSpecs.resetSections.map { "\"\($0)\"" }.joined(separator: ", ")), got \(section.described)")
        }
        let fresh = EditingState(defaults: defaults)
        switch name {
        case "all": self = fresh
        case "local": local = []
        case "frames": frames = fresh.frames
        case "crop": crop = fresh.crop
        case "profile": profile = nil
        default: develop.restore(DevelopSpecs.sections[name] ?? [], from: fresh.develop)
        }
    }

    /// Puts the named develop settings back to how the photo was opened.
    public mutating func reset(names: [String], defaults: PhotoDefaults) {
        develop.restore(names, from: EditingState(defaults: defaults).develop)
    }

    // MARK: JSON

    public var json: JSONValue {
        var members: [String: JSONValue] = [
            "develop": develop.json,
            "local": .array(local.map(\.json)),
            "crop": [
                "x": .number(crop.x), "y": .number(crop.y), "width": .number(crop.width), "height": .number(crop.height),
                "angle": .number(crop.angle), "rotation": .number(Double(crop.rotation)),
                "flipHorizontal": .bool(crop.flipHorizontal), "flipVertical": .bool(crop.flipVertical),
            ],
        ]
        if let frames { members["frames"] = frames.json }
        if let profile { members["profile"] = profile.json }
        return .object(members)
    }

    /// Rebuilds a state from untrusted data (a saved document), checking every value. A state
    /// saved before Oscuru used Camera Raw's names is read as Camera Raw settings.
    public init(json: JSONValue) throws {
        guard json.objectValue != nil else { throw StateError("editing state must be an object") }
        self.init()
        let legacy = LegacySettings.isLegacy(json)
        if legacy {
            try set(LegacySettings.develop(json))
        } else if let value = json["develop"] {
            try set(value)
        }
        if let value = json["local"] {
            guard let list = value.arrayValue else { throw StateError("local must be an array") }
            for item in list {
                var settings = item["settings"] ?? .null
                if LegacySettings.isLegacy(item) {
                    settings = LegacySettings.develop(item, numbers: "adjust", names: LegacySettings.local)
                }
                var members: [String: JSONValue] = ["settings": settings]
                if let mask = item["mask"] { members["mask"] = mask }
                try setLocal(name: item["name"] ?? .null, settings: .object(members))
            }
        }
        if let value = json["crop"] { try setCrop(value) }
        if let value = json["frames"], value != .null {
            frames = FrameMerge(way: .single(1))
            try setFrames(value, count: FrameMerge.maxFrames)
        }
        if let value = json["profile"], value != .null { profile = try CreativeProfile.parse("profile", value) }
    }

    // MARK: Codable

    /// Kept in the same JSON scripts and the model see, and read back through `init(json:)`, so a
    /// saved state is checked like any other and one saved before a setting existed still opens,
    /// with that setting as an untouched photo has it.
    public init(from decoder: Decoder) throws {
        try self.init(json: JSONValue(from: decoder))
    }

    public func encode(to encoder: Encoder) throws {
        try json.encode(to: encoder)
    }

    // MARK: Changes

    public struct Change: Equatable, Sendable {
        public let path: String
        public let from: JSONValue
        public let to: JSONValue

        public var json: JSONValue { ["path": .string(path), "from": from, "to": to] }
    }

    /// What differs from `before`, one entry per setting (a whole curve counts as one), in a stable order.
    public func changes(from before: EditingState) -> [Change] {
        var changes: [Change] = []
        func compare(_ path: String, _ old: JSONValue, _ new: JSONValue) {
            if let oldMembers = old.objectValue, let newMembers = new.objectValue {
                for key in newMembers.keys.sorted() {
                    compare(path.isEmpty ? key : "\(path).\(key)", oldMembers[key] ?? .null, newMembers[key]!)
                }
            } else if old != new {
                changes.append(Change(path: path, from: old, to: new))
            }
        }
        let old = before.json
        let new = json
        for section in ["develop", "local", "crop", "frames", "profile"] { compare(section, old[section] ?? .null, new[section] ?? .null) }
        return changes
    }

    /// How much of the frame survives straightening by `angle` degrees: the largest rectangle with
    /// the frame's own proportions that fits inside the turned frame, as a fraction of its sides.
    public static func straightenScale(angle: Double, aspect: Double) -> Double {
        let radians = abs(angle) * .pi / 180
        let long = Swift.max(aspect, 1 / aspect)
        return 1 / (cos(radians) + long * sin(radians))
    }
}


// MARK: Checks

func checkNumber(_ path: String, _ value: JSONValue, _ range: (min: Double, max: Double)) throws -> Double {
    guard let number = value.doubleValue, number.isFinite else {
        throw StateError("\(path) must be a finite number, got \(value.described)")
    }
    guard number >= range.min, number <= range.max else {
        throw StateError("\(path) must be between \(formatNumber(range.min)) and \(formatNumber(range.max)), got \(formatNumber(number))")
    }
    return number
}

func checkKeys(_ path: String, _ value: JSONValue, _ allowed: [String]) throws -> [String: JSONValue] {
    guard let members = value.objectValue else { throw StateError("\(path) must be an object, got \(value.described)") }
    for key in members.keys.sorted() where !allowed.contains(key) {
        throw StateError("\(path) has no setting \"\(key)\". Valid settings: \(allowed.joined(separator: ", "))")
    }
    return members
}

func checkNumbers(_ path: String, _ value: JSONValue, _ specs: [ParamSpec]) throws -> [String: Double] {
    let members = try checkKeys(path, value, specs.map(\.name))
    var result: [String: Double] = [:]
    for spec in specs {
        if let member = members[spec.name] { result[spec.name] = try checkNumber("\(path).\(spec.name)", member, (spec.min, spec.max)) }
    }
    return result
}


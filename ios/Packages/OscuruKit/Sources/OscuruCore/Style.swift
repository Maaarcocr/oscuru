import Foundation

/// The part of an edit that carries over to another photo: its look, as Camera Raw settings.
///
/// A look sets only the settings it has, as a Lightroom preset does. One saved from a photo has
/// every setting but the photo's own (exposure, white balance, sharpening, noise reduction), so it
/// replaces the whole look, and keeps white balance as a shift from the as-shot value, so "a
/// little warmer" stays a little warmer on a photo taken in different light. One imported from a
/// preset has what its author set, which may include exposure or a white balance of its own.
/// A look also carries the local adjustments whose masks fit any photo (the subject, people, a
/// radial or linear gradient, the whole frame, narrowed by tone, colour or distance); masks drawn
/// on one photo (an object tapped, an outline, brush strokes) and the crop stay with that photo.
public struct Look: Codable, Equatable, Sendable {
    /// Camera Raw settings by name, as `photo.current.set` takes them.
    public var settings: [String: JSONValue]
    /// Applied to the photo's as-shot white balance when `settings` has no Temperature (Tint) of its own.
    public var temperatureShift: Double
    public var tintShift: Double
    /// Local adjustments it adds to a photo, replacing any of the same name.
    public var local: [LocalAdjustment]
    /// A creative profile from a Lightroom preset, applied after the base rendering.
    public var profile: CreativeProfile?

    /// The photo's own: what a look saved from a photo leaves as it is.
    public static let ownSettings: Set<String> = [
        "Exposure2012", "Temperature", "Tint", "Sharpness", "LuminanceSmoothing", "ColorNoiseReduction",
        "SharpenRadius", "SharpenDetail", "SharpenEdgeMasking",
        "LuminanceNoiseReductionDetail", "LuminanceNoiseReductionContrast", "ColorNoiseReductionDetail", "ColorNoiseReductionSmoothness",
        // Perspective is how one photo was framed, like its crop.
        "PerspectiveVertical", "PerspectiveHorizontal", "PerspectiveRotate", "PerspectiveScale", "PerspectiveAspect", "PerspectiveX", "PerspectiveY",
    ]

    /// Mask areas found or placed afresh on each photo, so a local adjustment made of them suits any photo.
    public static let portableAreas: Set<String> = ["subject", "people", "sky", "radial", "linear", "frame"]

    public init(
        settings: [String: JSONValue], temperatureShift: Double = 0, tintShift: Double = 0, local: [LocalAdjustment] = [], profile: CreativeProfile? = nil
    ) {
        self.profile = profile
        self.settings = settings
        self.temperatureShift = temperatureShift
        self.tintShift = tintShift
        self.local = local
    }

    /// True when its mask fits any photo.
    public static func isPortable(_ adjustment: LocalAdjustment) -> Bool {
        let mask = adjustment.mask
        return (mask.areas + mask.subtract + mask.intersect).allSatisfy { portableAreas.contains($0.type) }
    }

    /// The whole look of a photo.
    public init(state: EditingState, defaults: PhotoDefaults) {
        let base = EditingState(defaults: defaults)
        self.init(
            settings: (state.develop.json.objectValue ?? [:]).filter { !Look.ownSettings.contains($0.key) },
            temperatureShift: state.value("Temperature") - base.value("Temperature"), tintShift: state.value("Tint") - base.value("Tint"),
            local: state.local.filter(Look.isPortable), profile: state.profile)
    }

    /// The photo's state with this look's settings in place of its own. Settings the look does
    /// not have stay as they were; a value out of range is brought inside it.
    public func applied(to state: EditingState, defaults: PhotoDefaults) -> EditingState {
        let base = EditingState(defaults: defaults)
        var result = state
        for (name, value) in settings {
            var value = value
            if let spec = DevelopSpecs.spec(named: name), let number = value.doubleValue { value = .number(min(spec.max, max(spec.min, number))) }
            try? result.set([name: value])
        }
        for (name, shift) in [("Temperature", temperatureShift), ("Tint", tintShift)] where settings[name] == nil {
            let spec = DevelopSpecs.spec(named: name)!
            try? result.set([name: .number(min(spec.max, max(spec.min, base.value(name) + shift)))])
        }
        result.profile = profile
        for adjustment in local {
            if let index = result.local.firstIndex(where: { $0.name.lowercased() == adjustment.name.lowercased() }) { result.local[index] = adjustment; continue }
            try? result.setLocal(name: .string(adjustment.name), settings: ["mask": adjustment.mask.json, "settings": adjustment.develop.changedJSON])
        }
        return result
    }


    /// Reads a saved look; one saved before Oscuru used Camera Raw's names has every setting it
    /// did not carry at its default, so it still replaces the whole look.
    public init(from decoder: Decoder) throws {
        let json = try JSONValue(from: decoder)
        if LegacySettings.isLegacy(json) {
            var full = Develop.photo
            try? full.set(LegacySettings.develop(json), path: "style")
            self.init(
                settings: (full.json.objectValue ?? [:]).filter { !Look.ownSettings.contains($0.key) }, temperatureShift: json["temperatureShift"]?.doubleValue ?? 0,
                tintShift: json["tintShift"]?.doubleValue ?? 0)
        } else {
            // Each local adjustment through the state's own checks; one that no longer passes is left out.
            let local = (json["local"]?.arrayValue ?? []).compactMap { item -> LocalAdjustment? in
                var state = EditingState()
                guard (try? state.setLocal(name: item["name"] ?? .null, settings: ["mask": item["mask"] ?? .null, "settings": item["settings"] ?? [:]])) != nil else { return nil }
                return state.local.first
            }
            self.init(
                settings: json["settings"]?.objectValue ?? [:], temperatureShift: json["temperatureShift"]?.doubleValue ?? 0,
                tintShift: json["tintShift"]?.doubleValue ?? 0, local: local,
                profile: json["profile"].flatMap { try? CreativeProfile.parse("profile", $0) })
        }
    }

    public func encode(to encoder: Encoder) throws { try json.encode(to: encoder) }

    public var json: JSONValue {
        var members: [String: JSONValue] = ["settings": .object(settings), "temperatureShift": .number(temperatureShift), "tintShift": .number(tintShift)]
        if !local.isEmpty { members["local"] = .array(local.map(\.json)) }
        if let profile { members["profile"] = profile.json }
        return .object(members)
    }
}

/// A style: a look with a name, to put on any photo. The assistant makes them, from a photo it
/// edited (`photo.styles.save`).
public struct Style: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var createdAt: Date
    public var look: Look

    public init(id: String, name: String, createdAt: Date, look: Look) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.look = look
    }

    /// The photo's settings with this style in place.
    public func applied(to state: EditingState, defaults: PhotoDefaults) -> EditingState {
        look.applied(to: state, defaults: defaults)
    }

    /// What the style is made of, as scripts read it (`photo.styles.get`): its settings in the photo
    /// API's own terms.
    public var json: JSONValue { ["name": .string(name), "look": look.json] }
}

/// The person's styles. Names are unique without regard to case; saving under an existing name
/// replaces that style.
public struct StyleCollection: Codable, Equatable, Sendable {
    public private(set) var styles: [Style] = []

    public init() {}

    public static func cleanName(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
    }

    public func named(_ name: String) -> Style? {
        let wanted = StyleCollection.cleanName(name).lowercased()
        return styles.first { $0.name.lowercased() == wanted }
    }

    /// Saves a style under a name. Returns nil when the name is empty.
    @discardableResult
    public mutating func save(name: String, look: Look, id: String, now: Date) -> Style? {
        let clean = StyleCollection.cleanName(name)
        guard !clean.isEmpty else { return nil }
        if let index = styles.firstIndex(where: { $0.name.lowercased() == clean.lowercased() }) {
            styles[index].name = clean
            styles[index].look = look
            return styles[index]
        }
        let style = Style(id: id, name: clean, createdAt: now, look: look)
        styles.append(style)
        return style
    }

    /// Renames a style. Returns false when the name is empty or belongs to another style.
    public mutating func rename(id: String, to name: String) -> Bool {
        let clean = StyleCollection.cleanName(name)
        guard !clean.isEmpty, let index = styles.firstIndex(where: { $0.id == id }) else { return false }
        if let other = named(clean), other.id != id { return false }
        styles[index].name = clean
        return true
    }

    public mutating func delete(id: String) {
        styles.removeAll { $0.id == id }
    }
}

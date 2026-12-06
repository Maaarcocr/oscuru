import Foundation

/// The part of an edit that carries over to another photo: its look.
///
/// The profile and calibration are part of the look and carry over.
/// Crop, detail and local adjustments belong to the photo they were made on and are left out, and
/// so is exposure: each photo needs its own. Grain and halation are part of the look and carry
/// over. White balance is kept as a shift from the as-shot value, so "a little warmer" stays a
/// little warmer on a photo taken in different light.
public struct Look: Codable, Equatable, Sendable {
    public var global: [String: Double]
    public var temperatureShift: Double
    public var tintShift: Double
    public var curves: [String: [[Double]]]
    public var hsl: [String: [String: Double]]
    public var grading: Grading
    public var grain: [String: Double]
    public var halation: [String: Double]
    /// Nil in styles saved before profiles and calibration existed: those were made on "neutral",
    /// with no calibration.
    public var profile: ProfileChoice?
    public var calibration: [String: Double]?

    /// The photo's own: what a look leaves as it is. White balance travels as a shift instead.
    static let ownGlobals: Set<String> = ["exposureEV", "temperature", "tint"]

    public init(state: EditingState, defaults: PhotoDefaults) {
        let base = EditingState(defaults: defaults)
        self.global = state.global.filter { !Look.ownGlobals.contains($0.key) }
        temperatureShift = state.value("temperature") - base.value("temperature")
        tintShift = state.value("tint") - base.value("tint")
        curves = state.curves
        hsl = state.hsl
        grading = state.grading
        grain = state.grain
        halation = state.halation
        profile = state.profile
        calibration = state.calibration
    }

    /// The photo's state with this look in place of its own. Its exposure, crop and detail settings stay.
    public func applied(to state: EditingState, defaults: PhotoDefaults) -> EditingState {
        let base = EditingState(defaults: defaults)
        var result = state
        for spec in Specs.global where !Look.ownGlobals.contains(spec.name) {
            result.global[spec.name] = min(spec.max, max(spec.min, global[spec.name] ?? spec.defaultValue))
        }
        let temperature = Specs.global[6]
        let tint = Specs.global[7]
        result.global["temperature"] = min(temperature.max, max(temperature.min, base.value("temperature") + temperatureShift))
        result.global["tint"] = min(tint.max, max(tint.min, base.value("tint") + tintShift))
        result.curves = curves
        result.hsl = hsl
        result.grading = grading
        result.grain = grain
        result.halation = halation
        let fresh = EditingState()
        result.profile = profile.flatMap { Profile.named($0.name) == nil ? nil : $0 } ?? fresh.profile
        result.calibration = fresh.calibration.merging(calibration ?? [:]) { $1 }.filter { fresh.calibration[$0.key] != nil }
        return result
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
    public var json: JSONValue {
        func numbers(_ values: [String: Double]) -> JSONValue { .object(values.mapValues { .number($0) }) }
        func curves(_ curves: [String: [[Double]]]) -> JSONValue {
            .object(curves.mapValues { points in .array(points.map { .array($0.map { .number($0) }) }) })
        }
        return [
            "name": .string(name),
            "look": [
                "global": numbers(look.global),
                "temperatureShift": .number(look.temperatureShift),
                "tintShift": .number(look.tintShift),
                "curves": curves(look.curves),
                "hsl": .object(look.hsl.mapValues(numbers)),
                "grading": [
                    "shadows": numbers(look.grading.shadows), "midtones": numbers(look.grading.midtones), "highlights": numbers(look.grading.highlights),
                    "blending": .number(look.grading.blending), "balance": .number(look.grading.balance),
                ],
                "grain": numbers(look.grain),
                "halation": numbers(look.halation),
                "profile": (look.profile ?? ProfileChoice()).json,
                "calibration": numbers(EditingState.defaults(Specs.calibration).merging(look.calibration ?? [:]) { $1 }),
            ],
        ]
    }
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

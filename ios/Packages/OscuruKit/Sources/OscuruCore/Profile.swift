import Foundation

/// A profile: the rendering a photo is developed through before any other tone or colour setting,
/// as a raw developer's camera profiles are (a standard rendering, a portrait one, a monochrome
/// one…). Each is Oscuru's own, defined here as a few plain numbers on the same scales as the
/// photo's own settings: a tone curve, a change of saturation, and moves of the eight HSL ranges.
/// None is derived from another program's profiles.
///
/// "neutral" is the light as the sensor measured it, which is how every photo opens; the others are
/// starting points for a kind of picture. A profile's amount scales it: 0 is neutral, 100 the
/// profile as defined, 200 twice as far.
public struct Profile: Sendable, Equatable {
    public let name: String
    /// One line on what it is for, for `photo.current.profile.list()`.
    public let about: String
    /// [input, output] points on display-referred values, as for a curve; nil for none.
    let tone: [[Double]]?
    /// Multiplies colourfulness: 1 is unchanged, 0 is black and white.
    let saturation: Double
    /// Moves of the HSL ranges, by name, on the HSL settings' own scale (−100 to 100).
    let hsl: [String: [String: Double]]

    public static let neutralName = "neutral"
    public static let defaultAmount = 100.0
    public static let amountRange = (min: 0.0, max: 200.0)

    public static let all: [Profile] = [
        Profile(
            name: "neutral",
            about: "the light as the sensor measured it, with nothing added: flat, every look still to make. How every photo opens.",
            tone: nil, saturation: 1, hsl: [:]),
        Profile(
            name: "standard",
            about: "a finished, everyday rendering: a gentle S of contrast with a soft toe and shoulder, a little more colour.",
            tone: [[0, 0], [0.12, 0.09], [0.3, 0.28], [0.5, 0.525], [0.7, 0.755], [0.88, 0.92], [1, 1]],
            saturation: 1.12, hsl: [:]),
        Profile(
            name: "portrait",
            about: "softer contrast than standard, and skin first: red a little toward orange, orange quieter and lighter.",
            tone: [[0, 0], [0.12, 0.1], [0.3, 0.29], [0.5, 0.52], [0.7, 0.735], [0.88, 0.905], [1, 1]],
            saturation: 1.05,
            hsl: [
                "red": ["hue": 6, "saturation": -8],
                "orange": ["saturation": -6, "luminance": 6],
                "yellow": ["saturation": -5],
            ]),
        Profile(
            name: "landscape",
            about: "crisper than standard, with richer greens, aquas and blues, and skies a little deeper.",
            tone: [[0, 0], [0.12, 0.085], [0.3, 0.27], [0.5, 0.52], [0.7, 0.765], [0.88, 0.93], [1, 1]],
            saturation: 1.15,
            hsl: [
                "yellow": ["saturation": 6],
                "green": ["saturation": 12, "luminance": -4],
                "aqua": ["saturation": 10],
                "blue": ["saturation": 12, "luminance": -8],
            ]),
        Profile(
            name: "vivid",
            about: "punchy: strong contrast and saturated colour, with skin held back from going orange.",
            tone: [[0, 0], [0.12, 0.075], [0.3, 0.25], [0.5, 0.52], [0.7, 0.79], [0.88, 0.945], [1, 1]],
            saturation: 1.3,
            hsl: ["orange": ["saturation": -12]]),
        Profile(
            name: "flat",
            about: "low contrast and quieter colour, blacks a little lifted and whites a little held: a base to grade from.",
            tone: [[0, 0.03], [0.25, 0.27], [0.5, 0.5], [0.75, 0.725], [1, 0.97]],
            saturation: 0.9, hsl: [:]),
        Profile(
            name: "monochrome",
            about: "black and white with standard's contrast, mixed as a light yellow filter would: skin bright, skies a little darker. HSL luminance still changes the mix; grading tones it.",
            tone: [[0, 0], [0.12, 0.09], [0.3, 0.28], [0.5, 0.525], [0.7, 0.755], [0.88, 0.92], [1, 1]],
            saturation: 0,
            hsl: [
                "red": ["luminance": 10],
                "orange": ["luminance": 12],
                "yellow": ["luminance": 8],
                "green": ["luminance": -5],
                "aqua": ["luminance": -10],
                "blue": ["luminance": -18],
                "purple": ["luminance": -10],
            ]),
    ]

    public static var names: [String] { all.map(\.name) }

    public static func named(_ name: String) -> Profile? { all.first { $0.name == name } }

    /// The profile's tone at an amount (`strength` 1 for 100), as a function of a display value;
    /// nil when it has no tone.
    func toneFunction(strength: Double) -> (@Sendable (Double) -> Double)? {
        guard let tone, strength != 0 else { return nil }
        let curve = ColorPipeline.curve(tone)
        return { x in ColorPipeline.clamp01(x + strength * (curve(x) - x)) }
    }

    /// The profile's saturation at an amount.
    func saturation(strength: Double) -> Double { max(0, 1 + strength * (saturation - 1)) }

    /// One of the HSL moves (`hue`, `saturation` or `luminance`) for each of the eight ranges, at an amount, in −1…1 per 100.
    func hslMoves(_ key: String, strength: Double) -> [Double] {
        Specs.colorRanges.map { strength * (hsl[$0]?[key] ?? 0) / 100 }
    }
}

/// Which profile a photo is developed through, and how strongly.
public struct ProfileChoice: Codable, Equatable, Sendable {
    public var name: String
    public var amount: Double

    public init(name: String = Profile.neutralName, amount: Double = Profile.defaultAmount) {
        self.name = name
        self.amount = amount
    }

    public var profile: Profile { Profile.named(name) ?? Profile.all[0] }
    /// The amount as a factor: 1 for 100.
    var strength: Double { amount / 100 }
    public var isNeutral: Bool { name == Profile.neutralName || amount == 0 }

    public var json: JSONValue { ["name": .string(name), "amount": .number(amount)] }
}

extension ColorPipeline {
    /// Linear Rec. 709 luma: the engine's working space, where the calibration matrix applies.
    static let linearLuma = [0.2126, 0.7152, 0.0722]

    /// Turns a colour around the grey axis by `degrees`; positive turns red toward yellow, as HSL hue does.
    static func rotateHue(_ rgb: [Double], degrees: Double) -> [Double] {
        let angle = degrees * .pi / 180
        let cosine = cos(angle)
        let k = (1 - cosine) / 3
        let s = sin(angle) / 3.0.squareRoot()
        let (r, g, b) = (rgb[0], rgb[1], rgb[2])
        return [
            r * (cosine + k) + g * (k - s) + b * (k + s),
            r * (k + s) + g * (cosine + k) + b * (k - s),
            r * (k - s) + g * (k + s) + b * (cosine + k),
        ]
    }

    /// Degrees a primary's hue turns at ±100.
    public static let calibrationHueDegrees = 30.0

    /// The calibration of the red, green and blue primaries as a 3×3 matrix (row-major) on linear
    /// light in the engine's working space, or nil when it changes nothing.
    ///
    /// Each primary is turned around the grey axis by its hue and has its colourfulness scaled by
    /// its saturation, keeping its luma; every colour is a mix of the three, so it moves with them.
    /// Then the matrix is corrected so that white (and every grey) stays exactly where it was:
    /// calibration changes colours, never the white balance.
    public static func calibrationMatrix(_ calibration: [String: Double]) -> [Double]? {
        let primaries = ["red", "green", "blue"]
        if primaries.allSatisfy({ (calibration["\($0)Hue"] ?? 0) == 0 && (calibration["\($0)Saturation"] ?? 0) == 0 }) { return nil }
        var columns: [[Double]] = []
        for (index, primary) in primaries.enumerated() {
            let y = linearLuma[index]
            var chroma = [-y, -y, -y]
            chroma[index] += 1
            var turned = rotateHue(chroma, degrees: (calibration["\(primary)Hue"] ?? 0) / 100 * calibrationHueDegrees)
            let drift = zip(turned, linearLuma).map { $0 * $1 }.reduce(0, +)
            turned = turned.map { $0 - drift }
            let factor = max(0, 1 + (calibration["\(primary)Saturation"] ?? 0) / 100)
            columns.append(turned.map { y + factor * $0 })
        }
        // Where white goes now; take the difference back out of each primary in proportion to its
        // luma, which leaves every primary's luma as it was (the difference has none).
        let white = (0..<3).map { row in columns.reduce(0) { $0 + $1[row] } }
        for index in 0..<3 {
            for row in 0..<3 { columns[index][row] -= linearLuma[index] * (white[row] - 1) }
        }
        return (0..<3).flatMap { row in (0..<3).map { column in columns[column][row] } }
    }
}

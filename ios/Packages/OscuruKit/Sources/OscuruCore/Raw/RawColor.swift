import Foundation

/// The camera's colours to scene-linear ProPhoto, the colour step of stage 1: the white of a
/// setting, the camera's response to it, and the matrix from camera colours to linear ProPhoto
/// (ROMM, D50) that takes that response to white. The maths is the DNG SDK's (chapter 6 of the DNG
/// specification), so a file's colour matrices, camera calibration and analog balance mean here
/// what they mean in Camera Raw. For measured cameras, the fitted matrices replace the file's
/// generic transform in colour plans. The same calibration controls follow either transform.
/// This is the one way Oscuru turns a raw file's colours into the working space.
///
/// A neutral at the sensor's clip point (the camera white, largest channel 1) lands on ProPhoto
/// white, Y = 1.
public struct RawColor: Equatable, Sendable {
    /// For one white: the camera's response to a neutral under it (largest channel 1), and
    /// camera colours to linear ProPhoto, 3 rows of `planes` (row-major).
    public struct Transform: Equatable, Sendable {
        public var white: Chromaticity
        public var cameraWhite: [Double]
        public var cameraToProPhoto: [Double]
    }

    let spec: CameraColorSpec
    private let cameraName: String
    public let planes: Int
    /// The shot's white as the file gives it: its as-shot neutral, else its as-shot white, else
    /// D55 (as the DNG SDK takes a file with neither).
    public let asShotWhite: Chromaticity

    public init(_ negative: RawNegative) throws {
        guard let profile = negative.color else { throw RawNegative.Failure.unsupported("it has no colour matrices") }
        spec = try CameraColorSpec(profile)
        cameraName = negative.uniqueCameraModel
        planes = profile.planes
        if let neutral = negative.asShotNeutral, neutral.count == profile.planes, neutral.allSatisfy({ $0 > 0 }) {
            asShotWhite = spec.neutralToXY(neutral)
        } else if let white = negative.asShotWhite {
            asShotWhite = white
        } else {
            asShotWhite = .d55
        }
    }

    /// The white a setting asks for.
    public func white(_ balance: RenderPlan.RawDevelopment.WhiteBalance) -> Chromaticity {
        switch balance {
        case .asShot: return asShotWhite
        case .temperature(let kelvin, let tint): return WhiteTemperature(kelvin: kelvin, tint: tint).chromaticity
        }
    }

    /// The shot's white as Camera Raw's temperature (kelvin) and tint.
    public var asShotTemperature: WhiteTemperature { WhiteTemperature(asShotWhite) }

    /// Camera colours to linear ProPhoto for `white`, without calibration.
    public func transform(white: Chromaticity) throws -> Transform {
        let (cameraWhite, cameraToPCS) = try spec.transform(white: white)
        let m = ProPhoto.fromXYZ * cameraToPCS
        return Transform(white: white, cameraWhite: cameraWhite, cameraToProPhoto: m.values)
    }

    /// Camera colours to linear ProPhoto for a stage's settings: its white, and its calibration of
    /// the camera's primaries.
    public func transform(_ settings: RenderPlan.RawDevelopment) throws -> Transform {
        let measured = settings.response.flatMap { $0.name == cameraName && planes == 3 ? $0.transform() : nil }
        var t = try measured ?? transform(white: white(settings.whiteBalance))
        if planes == 3, let calibration = RawColor.calibration(t, settings) { t.cameraToProPhoto = calibration }
        return t
    }

    /// Camera colours to linear ProPhoto for a file and a white (as-shot when nil).
    public static func cameraToProPhoto(_ negative: RawNegative, white: Chromaticity? = nil) throws -> [Double] {
        let color = try RawColor(negative)
        return try color.transform(white: white ?? color.asShotWhite).cameraToProPhoto
    }

    // MARK: Calibration

    /// Degrees a primary turns at ±100 of its hue.
    public static var calibrationHueDegrees: Double { ColorPipeline.calibrationHueDegrees }
    /// How much a primary's colourfulness changes at ±100 of its saturation (1 doubles it).
    public static let calibrationSaturationScale = 1.0

    /// Camera calibration (`redHue`…`blueSaturation`): the camera's own primaries, as linear
    /// ProPhoto colours once white-balanced (the columns of the transform times the camera white),
    /// each turned around the grey axis by its hue and made more or less colourful by its
    /// saturation, keeping its luminance; then corrected so that the camera white stays ProPhoto
    /// white. Nil when the settings change nothing.
    static func calibration(_ t: Transform, _ s: RenderPlan.RawDevelopment) -> [Double]? {
        let hues = [s.redHue, s.greenHue, s.blueHue], saturations = [s.redSaturation, s.greenSaturation, s.blueSaturation]
        if hues.allSatisfy({ $0 == 0 }) && saturations.allSatisfy({ $0 == 0 }) { return nil }
        let luma = ProPhoto.luminance
        func dot(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        // Each white-balanced primary: a column of the transform scaled by the camera white.
        var columns = (0..<3).map { c in (0..<3).map { r in t.cameraToProPhoto[r * 3 + c] * t.cameraWhite[c] } }
        let white = (0..<3).map { r in columns.reduce(0) { $0 + $1[r] } }
        for index in 0..<3 {
            let primary = columns[index]
            let y = dot(primary, luma)
            // Its colour apart from grey of its luminance, turned and scaled, with any luminance
            // the turn brings taken back out.
            var chroma = primary.map { $0 - y }
            chroma = ColorPipeline.rotateHue(chroma, degrees: hues[index] / 100 * calibrationHueDegrees)
            let drift = dot(chroma, luma)
            let factor = max(0, 1 + saturations[index] / 100 * calibrationSaturationScale)
            columns[index] = chroma.map { y + factor * ($0 - drift) }
        }
        // Put white back: the difference comes out of each primary in proportion to its luminance,
        // which leaves every primary's luminance as it was.
        let moved = (0..<3).map { r in columns.reduce(0) { $0 + $1[r] } }
        let lumas = (0..<3).map { c in dot((0..<3).map { r in t.cameraToProPhoto[r * 3 + c] * t.cameraWhite[c] }, luma) }
        let total = lumas.reduce(0, +)
        guard total > 0 else { return nil }
        for index in 0..<3 {
            for r in 0..<3 { columns[index][r] -= lumas[index] / total * (moved[r] - white[r]) }
        }
        // Back to unbalanced camera colours.
        return (0..<3).flatMap { r in (0..<3).map { c in columns[c][r] / t.cameraWhite[c] } }
    }
}

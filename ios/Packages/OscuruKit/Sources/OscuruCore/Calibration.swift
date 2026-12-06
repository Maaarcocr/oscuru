import Foundation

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

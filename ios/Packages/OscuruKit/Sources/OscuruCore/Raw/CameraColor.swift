import Foundation

// The colour maths of the DNG specification (chapter 6, "Mapping Camera Color Space to CIE XYZ
// Space"), ported from Adobe's DNG SDK 1.7.1 (dng_color_spec, dng_temperature, dng_xy_coord,
// dng_camera_profile, dng_matrix), so a raw file's colour comes out as Adobe's own reader gives it.
//
// Copyright 2006-2023 Adobe Systems Incorporated. All Rights Reserved. This product includes DNG
// technology under license by Adobe Systems Incorporated.

// MARK: - Matrices

/// A small dense matrix, row by row: the camera's colour matrices have as many rows or columns as
/// the camera has colours (three, sometimes four).
struct RawMatrix: Equatable, Sendable {
    var rows: Int
    var columns: Int
    var values: [Double]

    init(rows: Int, columns: Int, values: [Double]) {
        precondition(values.count == rows * columns)
        self.rows = rows
        self.columns = columns
        self.values = values
    }

    /// `values` as a matrix of `rows` rows, or nil when they don't fill one.
    init?(rows: Int, values: [Double]) {
        guard rows > 0, !values.isEmpty, values.count % rows == 0 else { return nil }
        self.init(rows: rows, columns: values.count / rows, values: values)
    }

    static func identity(_ size: Int) -> RawMatrix { diagonal([Double](repeating: 1, count: size)) }

    static func diagonal(_ entries: [Double]) -> RawMatrix {
        var values = [Double](repeating: 0, count: entries.count * entries.count)
        for (index, entry) in entries.enumerated() { values[index * entries.count + index] = entry }
        return RawMatrix(rows: entries.count, columns: entries.count, values: values)
    }

    subscript(row: Int, column: Int) -> Double {
        get { values[row * columns + column] }
        set { values[row * columns + column] = newValue }
    }

    var isSquare: Bool { rows == columns }
    var maxEntry: Double { values.max() ?? 0 }

    var transposed: RawMatrix {
        var out = RawMatrix(rows: columns, columns: rows, values: values)
        for row in 0..<rows { for column in 0..<columns { out[column, row] = self[row, column] } }
        return out
    }

    static func * (a: RawMatrix, b: RawMatrix) -> RawMatrix {
        precondition(a.columns == b.rows, "matrix sizes don't match")
        var out = RawMatrix(rows: a.rows, columns: b.columns, values: [Double](repeating: 0, count: a.rows * b.columns))
        for row in 0..<a.rows {
            for column in 0..<b.columns {
                var sum = 0.0
                for k in 0..<a.columns { sum += a[row, k] * b[k, column] }
                out[row, column] = sum
            }
        }
        return out
    }

    static func * (m: RawMatrix, v: [Double]) -> [Double] {
        precondition(m.columns == v.count, "matrix and vector sizes don't match")
        return (0..<m.rows).map { row in (0..<m.columns).reduce(0.0) { $0 + m[row, $1] * v[$1] } }
    }

    static func * (scale: Double, m: RawMatrix) -> RawMatrix { RawMatrix(rows: m.rows, columns: m.columns, values: m.values.map { $0 * scale }) }

    static func + (a: RawMatrix, b: RawMatrix) -> RawMatrix {
        precondition(a.rows == b.rows && a.columns == b.columns, "matrix sizes don't match")
        return RawMatrix(rows: a.rows, columns: a.columns, values: zip(a.values, b.values).map { $0 + $1 })
    }

    /// Rounded to `1 / steps` (Adobe keeps its matrices to four decimals).
    func rounded(_ steps: Double) -> RawMatrix { RawMatrix(rows: rows, columns: columns, values: values.map { ($0 * steps).rounded() / steps }) }

    /// The inverse of a square matrix, or the pseudo-inverse (AᵀA)⁻¹Aᵀ of a tall or wide one; nil
    /// when it has none.
    func inverted() -> RawMatrix? {
        guard rows >= 2, columns >= 2 else { return nil }
        if !isSquare {
            let t = transposed
            return (t * self).inverted().map { $0 * t }
        }
        // Gauss-Jordan with partial pivoting.
        let n = rows
        var a = values
        var inverse = RawMatrix.identity(n).values
        for column in 0..<n {
            var pivot = column
            for row in column..<n where abs(a[row * n + column]) > abs(a[pivot * n + column]) { pivot = row }
            let value = a[pivot * n + column]
            guard abs(value) > 1e-12 else { return nil }
            if pivot != column {
                for k in 0..<n {
                    a.swapAt(pivot * n + k, column * n + k)
                    inverse.swapAt(pivot * n + k, column * n + k)
                }
            }
            for k in 0..<n {
                a[column * n + k] /= value
                inverse[column * n + k] /= value
            }
            for row in 0..<n where row != column {
                let factor = a[row * n + column]
                if factor == 0 { continue }
                for k in 0..<n {
                    a[row * n + k] -= factor * a[column * n + k]
                    inverse[row * n + k] -= factor * inverse[column * n + k]
                }
            }
        }
        return RawMatrix(rows: n, columns: n, values: inverse)
    }

    /// The inverse, using `hint` (a reduction matrix) to choose one when a camera has more colours
    /// than three and the inverse isn't unique.
    func inverted(hint: RawMatrix?) -> RawMatrix? {
        if let hint, !isSquare, rows == hint.columns, columns == hint.rows { return (hint * self).inverted().map { $0 * hint } }
        return inverted()
    }
}

// MARK: - Chromaticities and temperatures

/// A colour's chromaticity, CIE 1931 x and y.
public struct Chromaticity: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let d50 = Chromaticity(x: 0.3457, y: 0.3585)
    public static let d55 = Chromaticity(x: 0.3324, y: 0.3474)
    public static let d65 = Chromaticity(x: 0.3127, y: 0.3290)
    public static let d75 = Chromaticity(x: 0.2990, y: 0.3149)
    public static let standardA = Chromaticity(x: 0.4476, y: 0.4074)

    /// XYZ with Y = 1, kept inside the range of real chromaticities so extreme temperatures and
    /// tints don't make the maths misbehave.
    var xyz: [Double] {
        var x = min(max(self.x, 0.000001), 0.999999)
        var y = min(max(self.y, 0.000001), 0.999999)
        if x + y > 0.999999 {
            let scale = 0.999999 / (x + y)
            x *= scale
            y *= scale
        }
        return [x / y, 1, (1 - x - y) / y]
    }

    /// The chromaticity of an XYZ colour; D50 for one with no light.
    init(xyz: [Double]) {
        let total = xyz[0] + xyz[1] + xyz[2]
        self = total > 0 ? Chromaticity(x: xyz[0] / total, y: xyz[1] / total) : .d50
    }
}

/// The white of the profile connection space: D50.
let pcsWhite = Chromaticity.d50.xyz

/// A white as a correlated colour temperature and Adobe's tint (its distance from the black-body
/// locus, scaled so it reads like Camera Raw's Tint slider): Robertson's method on Wyszecki and
/// Stiles's table, as the DNG SDK has it.
public struct WhiteTemperature: Equatable, Sendable {
    public var kelvin: Double
    public var tint: Double

    public init(kelvin: Double, tint: Double) {
        self.kelvin = kelvin
        self.tint = tint
    }

    /// Scales distances in uv to tint.
    static let tintScale = -3000.0

    /// Wyszecki & Stiles, "Color Science", second edition, page 228: reciprocal megakelvin, u, v
    /// and the slope of the isotemperature line.
    static let table: [(r: Double, u: Double, v: Double, t: Double)] = [
        (0, 0.18006, 0.26352, -0.24341), (10, 0.18066, 0.26589, -0.25479), (20, 0.18133, 0.26846, -0.26876),
        (30, 0.18208, 0.27119, -0.28539), (40, 0.18293, 0.27407, -0.30470), (50, 0.18388, 0.27709, -0.32675),
        (60, 0.18494, 0.28021, -0.35156), (70, 0.18611, 0.28342, -0.37915), (80, 0.18740, 0.28668, -0.40955),
        (90, 0.18880, 0.28997, -0.44278), (100, 0.19032, 0.29326, -0.47888), (125, 0.19462, 0.30141, -0.58204),
        (150, 0.19962, 0.30921, -0.70471), (175, 0.20525, 0.31647, -0.84901), (200, 0.21142, 0.32312, -1.0182),
        (225, 0.21807, 0.32909, -1.2168), (250, 0.22511, 0.33439, -1.4512), (275, 0.23247, 0.33904, -1.7298),
        (300, 0.24010, 0.34308, -2.0637), (325, 0.24702, 0.34655, -2.4681), (350, 0.25591, 0.34951, -2.9641),
        (375, 0.26400, 0.35200, -3.5814), (400, 0.27218, 0.35407, -4.3633), (425, 0.28039, 0.35577, -5.3762),
        (450, 0.28863, 0.35714, -6.7262), (475, 0.29685, 0.35823, -8.5955), (500, 0.30505, 0.35907, -11.324),
        (525, 0.31320, 0.35968, -15.628), (550, 0.32129, 0.36011, -23.325), (575, 0.32931, 0.36038, -40.770),
        (600, 0.33724, 0.36051, -116.45),
    ]

    public init(_ white: Chromaticity) {
        let table = WhiteTemperature.table
        let u = 2 * white.x / (1.5 - white.x + 6 * white.y)
        let v = 3 * white.y / (1.5 - white.x + 6 * white.y)
        var lastDt = 0.0, lastDu = 0.0, lastDv = 0.0
        kelvin = 0
        tint = 0
        for index in 1...30 {
            // The isotemperature line's direction, of length 1.
            var du = 1.0, dv = table[index].t
            var length = (1 + dv * dv).squareRoot()
            du /= length
            dv /= length
            // Distance above or below the line; below it, the white lies between this line and the last.
            var uu = u - table[index].u, vv = v - table[index].v
            var dt = -uu * dv + vv * du
            if dt <= 0 || index == 30 {
                if dt > 0 { dt = 0 }
                dt = -dt
                let f = index == 1 ? 0 : dt / (lastDt + dt)
                kelvin = 1.0e6 / (table[index - 1].r * f + table[index].r * (1 - f))
                uu = u - (table[index - 1].u * f + table[index].u * (1 - f))
                vv = v - (table[index - 1].v * f + table[index].v * (1 - f))
                du = du * (1 - f) + lastDu * f
                dv = dv * (1 - f) + lastDv * f
                length = (du * du + dv * dv).squareRoot()
                du /= length
                dv /= length
                tint = (uu * du + vv * dv) * WhiteTemperature.tintScale
                break
            }
            lastDt = dt
            lastDu = du
            lastDv = dv
        }
    }

    public var chromaticity: Chromaticity {
        let table = WhiteTemperature.table
        let r = 1.0e6 / kelvin
        let offset = tint / WhiteTemperature.tintScale
        for index in 0...29 where r < table[index + 1].r || index == 29 {
            let f = (table[index + 1].r - r) / (table[index + 1].r - table[index].r)
            var u = table[index].u * f + table[index + 1].u * (1 - f)
            var v = table[index].v * f + table[index + 1].v * (1 - f)
            let length1 = (1 + table[index].t * table[index].t).squareRoot()
            let length2 = (1 + table[index + 1].t * table[index + 1].t).squareRoot()
            var uu = (1 / length1) * f + (1 / length2) * (1 - f)
            var vv = (table[index].t / length1) * f + (table[index + 1].t / length2) * (1 - f)
            let length = (uu * uu + vv * vv).squareRoot()
            uu /= length
            vv /= length
            u += uu * offset
            v += vv * offset
            return Chromaticity(x: 1.5 * u / (u - 4 * v + 2), y: v / (u - 4 * v + 2))
        }
        return .d50
    }
}

// MARK: - Illuminants

/// A light a camera's colour was measured under, as EXIF's LightSource names it, or (255) one the
/// file describes by its chromaticity.
public struct CalibrationIlluminant: Equatable, Sendable {
    /// EXIF LightSource: 17 standard light A, 21 D65, 23 D50, 255 other, …
    public var code: Int
    /// Its white.
    public var white: Chromaticity
    /// The colour temperature the DNG SDK interpolates the matrices by (0 when unknown).
    public var kelvin: Double

    public init(code: Int, data: Chromaticity? = nil) {
        self.code = code
        white = CalibrationIlluminant.white(code: code, data: data)
        kelvin = CalibrationIlluminant.kelvin(code: code, data: data)
    }

    static func white(code: Int, data: Chromaticity?) -> Chromaticity {
        let white: Chromaticity
        switch code {
        case 17, 2: white = .standardA
        case 24: white = WhiteTemperature(kelvin: 3200, tint: 0).chromaticity
        case 18: white = Chromaticity(x: 0.348483, y: 0.351747)
        case 19: white = Chromaticity(x: 0.310061, y: 0.316150)
        case 23: white = .d50
        case 20, 1, 9, 4: white = .d55
        case 21, 10: white = .d65
        case 22, 11: white = .d75
        case 12: white = Chromaticity(x: 0.31310, y: 0.33727)
        case 13: white = Chromaticity(x: 0.34588, y: 0.35875)
        case 14: white = Chromaticity(x: 0.37417, y: 0.37281)
        case 3: white = Chromaticity(x: 0.37208, y: 0.37529)
        case 15: white = Chromaticity(x: 0.40910, y: 0.39430)
        case 16: white = Chromaticity(x: 0.44018, y: 0.40329)
        case 255: white = data ?? .d50
        default: white = .d50
        }
        // Cleaned up by a round trip through XYZ, as the SDK stores it.
        return Chromaticity(xyz: white.xyz)
    }

    static func kelvin(code: Int, data: Chromaticity?) -> Double {
        switch code {
        case 17, 2: return 2850
        case 24: return 3200
        case 23: return 5000
        case 20, 1, 9, 4, 18: return 5500
        case 21, 19, 10: return 6500
        case 22, 11: return 7500
        case 12: return (5700 + 7100) * 0.5
        case 13: return (4600 + 5500) * 0.5
        case 14, 3: return (3800 + 4500) * 0.5
        case 15: return (3250 + 3800) * 0.5
        case 16: return (2600 + 3250) * 0.5
        case 255: return data.map { WhiteTemperature($0).kelvin } ?? 0
        default: return 0
        }
    }
}

// MARK: - The camera's colour

/// How a camera's colours relate to the CIE's, as its raw file says: for each light it was measured
/// under, a matrix from XYZ to the camera's colours (ColorMatrix), the unit's own correction
/// (CameraCalibration) and, for cameras of four colours, a ReductionMatrix; and the gains the
/// camera's analog stage applied (AnalogBalance).
///
/// A file's ForwardMatrix is not used. In the profiles Adobe writes (Adobe Standard, which the DNG
/// Converter embeds) it is made to go with the profile's hue/saturation map, and without it is
/// 6 to 7 ΔE2000 from the colour matrices on a ColorChecker (up to 12); with the map, the two agree
/// within 1. Oscuru's profile stage replaces those maps with its own, fitted on colours from the
/// colour matrices, so stage 1 gives every file colours by its colour matrices.
public struct CameraColorProfile: Equatable, Sendable {
    public struct Calibration: Equatable, Sendable {
        public var illuminant: CalibrationIlluminant
        /// XYZ to camera: as many rows as the camera has colours, three columns.
        var colorMatrix: RawMatrix
        var reductionMatrix: RawMatrix?
        /// The individual camera's correction, square; identity when none applies.
        var cameraCalibration: RawMatrix

        init(illuminant: CalibrationIlluminant, colorMatrix: RawMatrix, reductionMatrix: RawMatrix? = nil, cameraCalibration: RawMatrix? = nil) {
            self.illuminant = illuminant
            self.colorMatrix = colorMatrix
            self.reductionMatrix = reductionMatrix
            self.cameraCalibration = cameraCalibration ?? .identity(colorMatrix.rows)
        }
    }

    /// The camera's number of colours (ColorPlanes).
    public var planes: Int
    /// One to three, as the file gives them.
    public var calibrations: [Calibration]
    public var analogBalance: [Double]

    init(planes: Int, calibrations: [Calibration], analogBalance: [Double]? = nil) {
        self.planes = planes
        self.calibrations = calibrations
        self.analogBalance = analogBalance?.count == planes ? analogBalance! : [Double](repeating: 1, count: planes)
    }

    /// ColorMatrix as the SDK keeps it: scaled so D50 white reaches at most 1 in the camera (when
    /// it's off by more than 1%), rounded to four decimals.
    static func normalizedColorMatrix(_ m: RawMatrix) -> RawMatrix {
        var m = m
        let largest = (m * pcsWhite).max() ?? 0
        if largest > 0, largest < 0.99 || largest > 1.01 { m = (1 / largest) * m }
        return m.rounded(10000)
    }
}

/// The DNG SDK's dng_color_spec: the camera's matrices for any white, found by interpolating
/// between the lights they were measured under.
struct CameraColorSpec: Equatable, Sendable {
    let planes: Int
    private(set) var temperature1 = 0.0
    private(set) var temperature2 = 0.0
    private var lights: [CalibrationIlluminant] = []
    private var colorMatrices: [RawMatrix] = []
    private var reductionMatrices: [RawMatrix?] = []
    private let analogBalance: RawMatrix
    /// How many lights the matrices are interpolated between: 1, 2 or 3.
    private(set) var illuminants = 1

    enum Failure: Error { case badProfile(String) }

    init(_ profile: CameraColorProfile) throws {
        planes = profile.planes
        analogBalance = .diagonal(profile.analogBalance)
        guard let first = profile.calibrations.first else { throw Failure.badProfile("it has no colour matrix") }
        for calibration in profile.calibrations {
            guard calibration.colorMatrix.rows == planes, calibration.colorMatrix.columns == 3 else { throw Failure.badProfile("a colour matrix is the wrong size") }
        }
        func set(_ c: CameraColorProfile.Calibration) {
            lights.append(c.illuminant)
            reductionMatrices.append(c.reductionMatrix)
            colorMatrices.append(analogBalance * c.cameraCalibration * c.colorMatrix)
        }
        temperature1 = first.illuminant.kelvin
        temperature2 = profile.calibrations.count > 1 ? profile.calibrations[1].illuminant.kelvin : 0
        if profile.calibrations.count < 2 || temperature1 <= 0 || temperature2 <= 0 || temperature1 == temperature2 {
            // One light: the first set of matrices serves for every white.
            temperature1 = 5000
            temperature2 = 5000
            set(first)
            illuminants = 1
        } else if profile.calibrations.count == 2 {
            var pair = Array(profile.calibrations.prefix(2))
            if temperature1 > temperature2 {
                swap(&temperature1, &temperature2)
                pair.reverse()
            }
            pair.forEach(set)
            illuminants = 2
        } else {
            profile.calibrations.prefix(3).forEach(set)
            illuminants = 3
        }
    }

    /// The matrices for `white`: XYZ to camera (with the unit's calibration and analog balance),
    /// and the reduction matrix interpolated alike.
    func xyzToCamera(_ white: Chromaticity) -> (colorMatrix: RawMatrix, reduction: RawMatrix?) {
        let weights = self.weights(white)
        func mix(_ matrices: [RawMatrix]) -> RawMatrix {
            var out: RawMatrix?
            for (matrix, weight) in zip(matrices, weights) where weight > 0 {
                out = out.map { $0 + weight * matrix } ?? weight * matrix
            }
            return out ?? matrices[0]
        }
        func mixOptional(_ matrices: [RawMatrix?]) -> RawMatrix? {
            let present = matrices.compactMap { $0 }
            if present.isEmpty { return nil }
            if present.count < matrices.count {
                // The SDK takes whichever one there is when only some lights have one.
                if illuminants == 3 { return nil }
                return present[0]
            }
            return mix(present)
        }
        return (mix(colorMatrices), mixOptional(reductionMatrices))
    }

    /// How much each light's matrices count for `white`.
    func weights(_ white: Chromaticity) -> [Double] {
        switch illuminants {
        case 1: return [1]
        case 2:
            let kelvin = WhiteTemperature(white).kelvin
            if kelvin <= temperature1 { return [1, 0] }
            if kelvin >= temperature2 { return [0, 1] }
            let g = (1 / kelvin - 1 / temperature2) / (1 / temperature1 - 1 / temperature2)
            return [g, 1 - g]
        default:
            return CameraColorSpec.tripleWeights(white, lights.map(\.white))
        }
    }

    /// Weights of three lights for a white, by distance in a space of reciprocal temperature and
    /// tint, smoothed, with small weights dropped.
    static func tripleWeights(_ white: Chromaticity, _ lights: [Chromaticity]) -> [Double] {
        func point(_ c: Chromaticity) -> (Double, Double) {
            let t = WhiteTemperature(c)
            return (min(1500 / t.kelvin, 1), t.tint / 200)
        }
        let p = point(white)
        var w = lights.map { light -> Double in
            let q = point(light)
            let d = (p.0 - q.0) * (p.0 - q.0) + (p.1 - q.1) * (p.1 - q.1)
            return 1 / (d + 1.0e-8)
        }
        var sum = w.reduce(0, +)
        w = w.map { $0 / sum }
        w = w.map { $0 * $0 * (3 - 2 * $0) }
        let minimum = 0.02
        w = w.map { min(max(($0 - minimum) / (1 - minimum), 0), 1) }
        sum = w.reduce(0, +)
        let w1 = w[0] / sum, w2 = w[1] / sum
        return [w1, w2, max(1 - w1 - w2, 0)]
    }

    /// The white whose camera response is `neutral` (camera values of a neutral, any scale).
    func neutralToXY(_ neutral: [Double]) -> Chromaticity {
        var last = Chromaticity.d50
        for pass in 0..<30 {
            guard let inverse = xyzToCamera(last).colorMatrix.inverted() else { return last }
            var next = Chromaticity(xyz: inverse * neutral)
            if abs(next.x - last.x) + abs(next.y - last.y) < 0.0000001 { return next }
            // Without converging, it's most likely swinging between two: take their average.
            if pass == 29 { next = Chromaticity(x: (last.x + next.x) / 2, y: (last.y + next.y) / 2) }
            last = next
        }
        return last
    }

    /// For a white: the camera's response to it (largest entry 1, none below 0.001), and the
    /// matrix from camera colours to XYZ D50 that maps that response to D50 white.
    func transform(white: Chromaticity) throws -> (cameraWhite: [Double], cameraToPCS: RawMatrix) {
        let found = xyzToCamera(white)
        var cameraWhite = found.colorMatrix * white.xyz
        let largest = cameraWhite.max() ?? 0
        guard largest > 0 else { throw Failure.badProfile("white has no camera response") }
        cameraWhite = cameraWhite.map { min(max($0 / largest, 0.001), 1) }

        // PCS to camera, scaled so PCS white is just reached when the first channel saturates.
        guard let adapt = CameraColorSpec.mapWhite(from: .d50, to: white) else { throw Failure.badProfile("white can't be adapted") }
        var pcsToCamera = found.colorMatrix * adapt
        let scale = (pcsToCamera * pcsWhite).max() ?? 0
        guard scale != 0 else { throw Failure.badProfile("white has no camera response") }
        pcsToCamera = (1 / scale) * pcsToCamera

        guard let cameraToPCS = pcsToCamera.inverted(hint: found.reduction) else { throw Failure.badProfile("colour matrix can't be inverted") }
        return (cameraWhite, cameraToPCS)
    }

    /// Bradford chromatic adaptation from one white to another, linearized, with each cone's
    /// scale kept between 0.1 and 10.
    static func mapWhite(from white1: Chromaticity, to white2: Chromaticity) -> RawMatrix? {
        let bradford = RawMatrix(rows: 3, columns: 3, values: [0.8951, 0.2664, -0.1614, -0.7502, 1.7135, 0.0367, 0.0389, -0.0685, 1.0296])
        let w1 = (bradford * white1.xyz).map { max($0, 0) }
        let w2 = (bradford * white2.xyz).map { max($0, 0) }
        let scales = (0..<3).map { min(max(w1[$0] > 0 ? w2[$0] / w1[$0] : 10, 0.1), 10) }
        return bradford.inverted().map { $0 * RawMatrix.diagonal(scales) * bradford }
    }
}

// MARK: - ProPhoto

/// Linear ProPhoto RGB (ROMM, D50), the developed image's colours.
enum ProPhoto {
    /// ProPhoto to XYZ D50, from its primaries and white, as the rest of the pipeline has it.
    static let toXYZ: RawMatrix = {
        let primaries = [Chromaticity(x: 0.7347, y: 0.2653), Chromaticity(x: 0.1596, y: 0.8404), Chromaticity(x: 0.0366, y: 0.0001)]
        let columns = primaries.map { p in [p.x / p.y, 1, (1 - p.x - p.y) / p.y] }
        let m = RawMatrix(rows: 3, columns: 3, values: (0..<3).flatMap { row in columns.map { $0[row] } })
        let white = [Chromaticity.d50.x / Chromaticity.d50.y, 1, (1 - Chromaticity.d50.x - Chromaticity.d50.y) / Chromaticity.d50.y]
        let scales = m.inverted()! * white
        return m * RawMatrix.diagonal(scales)
    }()

    static let fromXYZ: RawMatrix = toXYZ.inverted()!

    /// Relative luminance of a linear ProPhoto colour (the middle row of `toXYZ`).
    static var luminance: [Double] { [toXYZ[1, 0], toXYZ[1, 1], toXYZ[1, 2]] }
}

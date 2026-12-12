import Foundation
import XCTest

@testable import OscuruCore
import RawTestFiles

/// The profile's gain table map (DNG 1.6 ProfileGainTableMap, DNG 1.7 ProfileGainTableMap2), which
/// stage 1 applies after the baseline exposure as the specification says: on linear ProPhoto, over
/// the active area as the file's warp corrects it.
final class GainTableMapTests: XCTestCase {
    static let width = 96, height = 64

    /// Smooth light, each colour its own, dark to bright so that the tables' entries all get used.
    static func light(_ x: Int, _ y: Int) -> SIMD3<Double> {
        let u = Double(x) / Double(width), v = Double(y) / Double(height)
        return SIMD3(0.02 + 0.5 * u, 0.04 + 0.45 * v, 0.03 + 0.3 * u * v)
    }

    func raw(orientation: Int = 1, crop: (x: Int, y: Int, width: Int, height: Int)? = nil, opcodes: [TestOpcodes.Opcode]? = nil) -> TestRaw {
        var raw = TestRaw(
            width: Self.width, height: Self.height, samples: TestRaw.planes(width: Self.width, height: Self.height, light: Self.light), planes: 3, white: 65535)
        raw.orientation = orientation
        raw.defaultCrop = crop
        raw.baselineExposure = 0.5
        raw.opcodeList3 = opcodes.map(TestOpcodes.list)
        return raw
    }

    /// A map as the specification describes it, and its method written out on its own: the table
    /// input from the weights, clamped to 0…1, raised to gamma, times the entries a table has;
    /// linear between entries, bilinear between tables, the edge tables held beyond the grid.
    struct Map {
        var points: (v: Int, h: Int)
        var spacing: (v: Double, h: Double)
        var origin: (v: Double, h: Double)
        var entries: Int
        var weights: [Double]
        var gamma = 1.0
        var gains: [Double]

        func gain(_ rgb: SIMD3<Double>, u: Double, v: Double) -> Double {
            let w = weights
            var t = w[0] * rgb.x + w[1] * rgb.y + w[2] * rgb.z + w[3] * rgb.min() + w[4] * rgb.max()
            t = pow(min(max(t, 0), 1), gamma)
            let index = t * Double(entries)
            let i0 = min(Int(index), entries - 1), i1 = min(i0 + 1, entries - 1)
            let f = index - Double(i0)
            func table(_ row: Int, _ column: Int) -> Double {
                let first = (row * points.h + column) * entries
                return gains[first + i0] * (1 - f) + gains[first + i1] * f
            }
            let x = min(max((u - origin.h) / spacing.h, 0), Double(points.h - 1))
            let y = min(max((v - origin.v) / spacing.v, 0), Double(points.v - 1))
            let x0 = Int(x), y0 = Int(y), x1 = min(x0 + 1, points.h - 1), y1 = min(y0 + 1, points.v - 1)
            let fx = x - Double(x0), fy = y - Double(y0)
            let top = table(y0, x0) * (1 - fx) + table(y0, x1) * fx
            let bottom = table(y1, x0) * (1 - fx) + table(y1, x1) * fx
            return top * (1 - fy) + bottom * fy
        }

        var version1: [UInt8] {
            TestGainTables.version1(points: points, spacing: spacing, origin: origin, entries: entries, weights: weights, gains: gains)
        }

        /// Gains that rise with the table input, differently at each grid point.
        static func rising(points: (v: Int, h: Int), entries: Int) -> [Double] {
            var gains: [Double] = []
            for row in 0..<points.v {
                for column in 0..<points.h {
                    for i in 0..<entries {
                        let t = Double(i) / Double(entries - 1)
                        let slope: Double = 0.4 + 0.25 * Double(row) + 0.15 * Double(column)
                        let step: Double = 0.1 * Double((row + 2 * column) % 3)
                        gains.append(0.6 + slope * t * t + step)
                    }
                }
            }
            return gains
        }
    }

    /// Where upright pixel (i, j) of the developed image is in the active area, for the file's
    /// orientation and crop.
    func active(_ i: Int, _ j: Int, orientation: Int, crop: (x: Int, y: Int, width: Int, height: Int)) -> (x: Int, y: Int) {
        let (w, h) = (crop.width, crop.height)
        let s: (Int, Int)
        switch orientation {
        case 6: s = (j, h - 1 - i)
        case 8: s = (w - 1 - j, i)
        case 3: s = (w - 1 - i, h - 1 - j)
        default: s = (i, j)
        }
        return (s.0 + crop.x, s.1 + crop.y)
    }

    /// The developed image with `tags`, against the one without, pixel by pixel: the gain `map`
    /// gives at the place `place` takes each active-area pixel to.
    func check(
        _ tags: [Int: [UInt8]], map: Map, orientation: Int = 1, crop: (x: Int, y: Int, width: Int, height: Int)? = nil, opcodes: [TestOpcodes.Opcode]? = nil,
        lensCorrections: Bool = true, place: ((Double, Double) -> (x: Double, y: Double))? = nil, _ message: String
    ) throws {
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.lensProfileEnable = lensCorrections
        let plainFile = raw(orientation: orientation, crop: crop, opcodes: opcodes)
        var mapped = plainFile
        mapped.tags = tags
        let plain = try RawDeveloper(data: plainFile.data()).develop(settings)
        let developed = try RawDeveloper(data: mapped.data()).develop(settings)
        XCTAssertEqual(developed.width, plain.width)
        let area = crop ?? (0, 0, Self.width, Self.height)
        var worst = 0.0, changed = 0.0
        for j in 0..<plain.height {
            for i in 0..<plain.width {
                let a = active(i, j, orientation: orientation, crop: area)
                let at = place?(Double(a.x), Double(a.y)) ?? (x: Double(a.x), y: Double(a.y))
                let p = plain[i, j], q = developed[i, j]
                let rgb = SIMD3(Double(p[0]), Double(p[1]), Double(p[2]))
                let g = map.gain(rgb, u: (at.x + 0.5) / Double(Self.width), v: (at.y + 0.5) / Double(Self.height))
                for c in 0..<3 {
                    worst = max(worst, abs(Double(q[c]) - rgb[c] * g) / max(rgb[c] * g, 1e-3))
                    changed = max(changed, abs(Double(q[c]) - rgb[c]) / max(rgb[c], 1e-3))
                }
            }
        }
        XCTAssertLessThan(worst, 2e-5, message)
        XCTAssertGreaterThan(changed, 0.1, "\(message): the map changes the picture")
    }

    func testTheMapAppliesToTheExposedProPhotoLight() throws {
        let map = Map(
            points: (3, 4), spacing: (0.5, 1.0 / 3), origin: (0, 0), entries: 8, weights: [0.25, 0.5, 0.25, 0, 0],
            gains: Map.rising(points: (3, 4), entries: 8))
        try check([TestGainTables.tag1: map.version1], map: map, "a grid over the picture")
    }

    func testAGridPartlyOffThePictureHoldsItsEdgeTables() throws {
        let map = Map(
            points: (2, 3), spacing: (0.4, 0.25), origin: (-0.1, 0.2), entries: 5, weights: [0, 0, 0, 0.3, 0.7],
            gains: Map.rising(points: (2, 3), entries: 5))
        try check([TestGainTables.tag1: map.version1], map: map, orientation: 6, crop: (5, 3, 80, 56), "turned and cropped")
    }

    /// ProfileGainTableMap2 supersedes ProfileGainTableMap; its 8-bit values span its minimum to
    /// maximum gain, and its gamma bends the table input.
    func testTheNewerTagWinsWithItsGammaAndIntegerGains() throws {
        // Spelled out: the Mac compiler can't type-check the one-line map in reasonable time.
        var stored: [Double] = []
        for i in 0..<24 { stored.append(Double((i * 37 + 11) % 256)) }
        var map = Map(points: (2, 2), spacing: (1, 1), origin: (0, 0), entries: 6, weights: [0.1, 0.6, 0.3, 0, 0], gamma: 0.5, gains: [])
        map.gains = stored.map { (s: Double) -> Double in 0.5 + s / 255 * 2.5 }
        let older = Map(points: (1, 1), spacing: (1, 1), origin: (0, 0), entries: 2, weights: [1, 0, 0, 0, 0], gains: [3, 3])
        let newer = TestGainTables.version2(
            points: map.points, spacing: map.spacing, origin: map.origin, entries: map.entries, weights: map.weights, type: 0, gamma: 0.5, low: 0.5, high: 3,
            stored: stored)
        try check([TestGainTables.tag1: older.version1, TestGainTables.tag2: newer], map: map, "8-bit gains with gamma")
    }

    /// With a warp in list 3 the map lies on the corrected picture, so each pixel takes the gain at
    /// the place the warp brings it to, with lens corrections on or off.
    func testTheMapLiesOnThePictureTheWarpCorrects() throws {
        let warp = TestOpcodes.warpRectilinear([(radial: [1.02, -0.12, 0.03, 0], tangential: [0.002, -0.001])], centre: (0.47, 0.52))
        let developer = try RawDeveloper(data: raw(opcodes: [warp]).data())
        let shared = try XCTUnwrap(developer.lens?.shared)
        let map = Map(
            points: (3, 3), spacing: (0.5, 0.5), origin: (0, 0), entries: 4, weights: [0.3, 0.4, 0.3, 0, 0],
            gains: Map.rising(points: (3, 3), entries: 4))
        for on in [true, false] {
            try check(
                [TestGainTables.tag1: map.version1], map: map, opcodes: [warp], lensCorrections: on, place: { shared.place($0, $1) },
                "lens corrections \(on ? "on" : "off")")
        }
    }
}

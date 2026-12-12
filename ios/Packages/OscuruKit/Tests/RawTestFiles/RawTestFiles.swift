import Foundation

import OscuruCore

/// Builds small DNG files for the raw developer's tests (the CPU reference's and the GPU
/// developer's), written by `DNGWriter`: one directory holding the raw picture in one strip, with
/// what stage 1 reads (pattern, levels, a colour matrix, the as-shot neutral).
package struct TestRaw {
    package var width: Int
    package var height: Int
    /// Stored samples, `planes` to a pixel, rows top to bottom.
    package var samples: [UInt16]
    package var planes = 1
    /// The 2×2 pattern, row by row (0 red, 1 green, 2 blue).
    package var cfa: [UInt8] = [0, 1, 1, 2]
    package var black = 0
    package var white = 4095
    /// XYZ to camera, for D65 (CalibrationIlluminant1 21).
    package var colorMatrix = TestRaw.camera
    package var asShotNeutral: [Double] = [0.5, 1, 0.6]
    package var orientation = 1
    package var baselineExposure = 0.0
    package var defaultCrop: (x: Int, y: Int, width: Int, height: Int)?
    package var opcodeList3: [UInt8]?
    /// Bits a sample: 16 as little-endian words, any other number packed most significant bit
    /// first, each row starting on a whole byte.
    package var bits = 16
    /// The Compression tag. The strip holds the samples as `bits` says whatever it is (for a
    /// compression the platform decodes, the tests' own decoder reads them back), unless `strip`
    /// is given.
    package var compression = 1
    /// The strip's bytes as they are, in place of the samples: a picture compressed elsewhere.
    package var strip: [UInt8]?
    /// More tags, written as UNDEFINED bytes (a ProfileGainTableMap, say).
    package var tags: [Int: [UInt8]] = [:]
    /// SubTileBlockSize: the strip (samples or `strip`) is stored in blocks of this many rows and columns.
    package var subTileBlock: (rows: Int, columns: Int)?

    package init(
        width: Int, height: Int, samples: [UInt16], planes: Int = 1, cfa: [UInt8] = [0, 1, 1, 2], black: Int = 0, white: Int = 4095,
        colorMatrix: [Double] = TestRaw.camera, asShotNeutral: [Double] = [0.5, 1, 0.6], orientation: Int = 1, baselineExposure: Double = 0,
        defaultCrop: (x: Int, y: Int, width: Int, height: Int)? = nil, opcodeList3: [UInt8]? = nil
    ) {
        self.width = width
        self.height = height
        self.samples = samples
        self.planes = planes
        self.cfa = cfa
        self.black = black
        self.white = white
        self.colorMatrix = colorMatrix
        self.asShotNeutral = asShotNeutral
        self.orientation = orientation
        self.baselineExposure = baselineExposure
        self.defaultCrop = defaultCrop
        self.opcodeList3 = opcodeList3
    }

    /// XYZ (D65) to a camera whose channels are linear sRGB's, scaled by the as-shot neutral so
    /// that D65 white reads (0.5, 1, 0.6).
    package static let camera = DNGWriter.camera

    /// A mosaic whose photosites see `light(x, y)` (white-balanced camera light, 1 = the clip of a
    /// channel whose neutral is 1), clipped at white like a sensor.
    package static func mosaic(width: Int, height: Int, neutral: [Double] = [0.5, 1, 0.6], cfa: [UInt8] = [0, 1, 1, 2], black: Int = 0, white: Int = 4095,
                       light: (Int, Int) -> SIMD3<Double>) -> [UInt16] {
        var out = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let c = Int(cfa[(y & 1) * 2 + (x & 1)])
                let v = light(x, y)[c] * neutral[c]
                out[y * width + x] = UInt16(clamping: Int((Double(black) + min(max(v, 0), 1) * Double(white - black)).rounded()))
            }
        }
        return out
    }

    package func data() -> Data {
        var writer = DNGWriter(width: width, height: height, colorMatrix: colorMatrix, asShotNeutral: asShotNeutral)
        writer.planes = planes
        writer.bits = bits
        writer.compression = compression
        writer.cfa = cfa
        writer.black = black
        writer.white = white
        writer.orientation = orientation
        writer.baselineExposure = baselineExposure
        writer.defaultCrop = defaultCrop
        writer.opcodeList3 = opcodeList3
        writer.tags = tags
        writer.subTileBlock = subTileBlock
        return writer.data(strip: strip ?? writer.strip(samples))
    }
}

extension TestRaw {
    /// Samples of a three-plane (linear) raw whose pixels see `light(x, y)` (white-balanced camera
    /// light, 1 = the clip of a channel whose neutral is 1).
    package static func planes(width: Int, height: Int, neutral: [Double] = [0.5, 1, 0.6], white: Int = 65535, light: (Int, Int) -> SIMD3<Double>) -> [UInt16] {
        var out = [UInt16](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let v = light(x, y)
                for c in 0..<3 { out[(y * width + x) * 3 + c] = UInt16(clamping: Int((min(max(v[c] * neutral[c], 0), 1) * Double(white)).rounded())) }
            }
        }
        return out
    }
}

/// DNG opcode lists, as files store them (big-endian).
package enum TestOpcodes {
    package struct Opcode {
        package var id: Int
        package var optional = false
        package var parameters: [UInt8]

        package init(id: Int, optional: Bool = false, parameters: [UInt8]) {
            self.id = id
            self.optional = optional
            self.parameters = parameters
        }
    }

    package static func u32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    package static func f64(_ v: Double) -> [UInt8] { (0..<8).map { UInt8(v.bitPattern >> (56 - 8 * UInt64($0)) & 0xFF) } }

    package static func list(_ opcodes: [Opcode]) -> [UInt8] {
        var out = u32(opcodes.count)
        for o in opcodes { out += u32(o.id) + u32(0x0103_0000) + u32(o.optional ? 1 : 0) + u32(o.parameters.count) + o.parameters }
        return out
    }

    /// WarpRectilinear: one (kr0…kr3, kt0, kt1) per plane.
    package static func warpRectilinear(_ planes: [(radial: [Double], tangential: [Double])], centre: (Double, Double)) -> Opcode {
        var p = u32(planes.count)
        for plane in planes { p += (plane.radial + plane.tangential).flatMap(f64) }
        p += f64(centre.0) + f64(centre.1)
        return Opcode(id: 1, parameters: p)
    }

    /// WarpRectilinear2: one (kr0…kr14, kt0, kt1, valid radius) per plane.
    package static func warpRectilinear2(_ planes: [(radial: [Double], tangential: [Double], valid: (Double, Double))], centre: (Double, Double), reciprocal: Bool) -> Opcode {
        var p = u32(planes.count)
        for plane in planes {
            let radial = plane.radial + [Double](repeating: 0, count: 15 - plane.radial.count)
            p += (radial + plane.tangential + [plane.valid.0, plane.valid.1]).flatMap(f64)
        }
        p += f64(centre.0) + f64(centre.1) + u32(reciprocal ? 1 : 0)
        return Opcode(id: 14, parameters: p)
    }

    /// WarpFisheye: one (kr0…kr3) per plane.
    package static func warpFisheye(_ planes: [[Double]], centre: (Double, Double)) -> Opcode {
        var p = u32(planes.count)
        for plane in planes { p += plane.flatMap(f64) }
        p += f64(centre.0) + f64(centre.1)
        return Opcode(id: 2, parameters: p)
    }

    /// FixVignetteRadial around `centre`: five coefficients as a file stores them, those not given 0.
    package static func fixVignetteRadial(_ k: [Double], centre: (Double, Double)) -> Opcode {
        precondition(k.count <= 5)
        return Opcode(id: 3, parameters: (k + Array(repeating: 0, count: 5 - k.count) + [centre.0, centre.1]).flatMap(f64))
    }
}

/// ProfileGainTableMap and ProfileGainTableMap2 tags as a little-endian file stores them.
package enum TestGainTables {
    package static let tag1 = 52525
    package static let tag2 = 52544

    static func u32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }
    static func f32(_ v: Double) -> [UInt8] { u32(Int(Float(v).bitPattern)) }
    static func f64(_ v: Double) -> [UInt8] { (0..<8).map { UInt8(v.bitPattern >> (8 * UInt64($0)) & 0xFF) } }

    static func header(points: (v: Int, h: Int), spacing: (v: Double, h: Double), origin: (v: Double, h: Double), entries: Int, weights: [Double]) -> [UInt8] {
        u32(points.v) + u32(points.h) + f64(spacing.v) + f64(spacing.h) + f64(origin.v) + f64(origin.h) + u32(entries) + weights.flatMap(f32)
    }

    /// Version 1: `gains` are 32-bit floats, row of tables after row, each table's entries in turn.
    package static func version1(points: (v: Int, h: Int), spacing: (v: Double, h: Double), origin: (v: Double, h: Double), entries: Int, weights: [Double], gains: [Double]) -> [UInt8] {
        header(points: points, spacing: spacing, origin: origin, entries: entries, weights: weights) + gains.flatMap(f32)
    }

    /// Version 2 with 8-bit (`type` 0) or 16-bit (`type` 1) values between `low` and `high`, or
    /// 32-bit floats (`type` 3); `stored` as the file holds them.
    package static func version2(
        points: (v: Int, h: Int), spacing: (v: Double, h: Double), origin: (v: Double, h: Double), entries: Int, weights: [Double], type: Int, gamma: Double,
        low: Double, high: Double, stored: [Double]
    ) -> [UInt8] {
        var bytes = header(points: points, spacing: spacing, origin: origin, entries: entries, weights: weights) + u32(type) + f32(gamma) + f32(low) + f32(high)
        for v in stored {
            switch type {
            case 0: bytes.append(UInt8(v))
            case 1: bytes += [UInt8(Int(v) & 0xFF), UInt8(Int(v) >> 8 & 0xFF)]
            default: bytes += f32(v)
            }
        }
        return bytes
    }
}

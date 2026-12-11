import Foundation

import OscuruCore

/// Builds small DNG files for the raw developer's tests (the CPU reference's and the GPU developer's): one directory holding the raw picture in
/// strips, with what stage 1 reads (pattern, levels, a colour matrix, the as-shot neutral).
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
    package static let camera: [Double] = {
        let xyzToSRGB: [Double] = [3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252]
        let scale = [0.5, 1, 0.6]
        return (0..<9).map { xyzToSRGB[$0] * scale[$0 / 3] }
    }()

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
        var entries: [(tag: Int, type: Int, count: Int, bytes: [UInt8])] = []
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func le32(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)] }
        func short(_ tag: Int, _ values: [Int]) { entries.append((tag, 3, values.count, values.flatMap(le16))) }
        func long(_ tag: Int, _ values: [Int]) { entries.append((tag, 4, values.count, values.flatMap(le32))) }
        func bytes(_ tag: Int, _ type: Int, _ values: [UInt8]) { entries.append((tag, type, values.count, values)) }
        func rational(_ tag: Int, _ values: [Double], signed: Bool) {
            let b = values.flatMap { v -> [UInt8] in
                let d = 1_000_000
                return le32(Int((v * Double(d)).rounded()) & 0xFFFF_FFFF) + le32(d)
            }
            entries.append((tag, signed ? 10 : 5, values.count, b))
        }
        var pixels: [UInt8] = []
        if let strip {
            pixels = strip
        } else if bits == 16 {
            pixels = samples.flatMap { le16(Int($0)) }
        } else {
            for row in 0..<height {
                var buffer: UInt64 = 0, held = 0
                for v in samples[(row * width * planes)..<((row + 1) * width * planes)] {
                    buffer = buffer << UInt64(bits) | UInt64(v)
                    held += bits
                    while held >= 8 {
                        pixels.append(UInt8(buffer >> UInt64(held - 8) & 0xFF))
                        held -= 8
                    }
                }
                if held > 0 { pixels.append(UInt8(buffer << UInt64(8 - held) & 0xFF)) }
            }
        }
        short(TIFFTag.newSubfileType, [0])
        long(TIFFTag.imageWidth, [width])
        long(TIFFTag.imageLength, [height])
        short(TIFFTag.bitsPerSample, [Int](repeating: bits, count: planes))
        short(TIFFTag.compression, [compression])
        short(TIFFTag.photometric, [planes == 1 ? 32803 : 34892])
        short(TIFFTag.orientation, [orientation])
        short(TIFFTag.samplesPerPixel, [planes])
        long(TIFFTag.rowsPerStrip, [height])
        long(TIFFTag.stripByteCounts, [pixels.count])
        long(TIFFTag.stripOffsets, [0])   // set below
        if planes == 1 {
            short(TIFFTag.cfaRepeatPatternDim, [2, 2])
            bytes(TIFFTag.cfaPattern, 1, cfa)
        }
        bytes(TIFFTag.dngVersion, 1, [1, 6, 0, 0])
        bytes(TIFFTag.uniqueCameraModel, 2, Array("Test camera".utf8) + [0])
        long(TIFFTag.blackLevel, [black])
        long(TIFFTag.whiteLevel, [white])
        rational(TIFFTag.colorMatrix1, colorMatrix, signed: true)
        rational(TIFFTag.asShotNeutral, asShotNeutral, signed: false)
        rational(TIFFTag.baselineExposure, [baselineExposure], signed: true)
        short(50778, [21])   // CalibrationIlluminant1: D65
        if let crop = defaultCrop {
            long(TIFFTag.defaultCropOrigin, [crop.x, crop.y])
            long(TIFFTag.defaultCropSize, [crop.width, crop.height])
        }
        if let list = opcodeList3 { bytes(51022, 7, list) }
        for (tag, value) in tags { bytes(tag, 7, value) }
        entries.sort { $0.tag < $1.tag }
        // Header, the directory, its values, then the picture.
        let directorySize = 2 + entries.count * 12 + 4
        var valuesAt = 8 + directorySize
        var directory: [UInt8] = le16(entries.count)
        var values: [UInt8] = []
        var stripOffsetEntry = 0
        for (index, e) in entries.enumerated() {
            directory += le16(e.tag) + le16(e.type) + le32(e.count)
            if e.tag == TIFFTag.stripOffsets { stripOffsetEntry = 8 + 2 + index * 12 + 8 }
            if e.bytes.count <= 4 {
                directory += e.bytes + [UInt8](repeating: 0, count: 4 - e.bytes.count)
            } else {
                directory += le32(valuesAt)
                values += e.bytes
                if e.bytes.count % 2 == 1 { values.append(0) }
                valuesAt = 8 + directorySize + values.count
            }
        }
        directory += le32(0)
        var file: [UInt8] = [0x49, 0x49] + le16(42) + le32(8) + directory + values
        let pictureAt = file.count
        file += pixels
        file.replaceSubrange(stripOffsetEntry..<(stripOffsetEntry + 4), with: le32(pictureAt))
        return Data(file)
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

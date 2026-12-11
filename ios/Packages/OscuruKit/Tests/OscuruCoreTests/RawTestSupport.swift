import Foundation

@testable import OscuruCore

/// Builds small DNG files for the raw developer's tests: one directory holding the raw picture in
/// strips, with what stage 1 reads (pattern, levels, a colour matrix, the as-shot neutral).
struct TestRaw {
    var width: Int
    var height: Int
    /// Stored samples, `planes` to a pixel, rows top to bottom.
    var samples: [UInt16]
    var planes = 1
    /// The 2×2 pattern, row by row (0 red, 1 green, 2 blue).
    var cfa: [UInt8] = [0, 1, 1, 2]
    var black = 0
    var white = 4095
    /// XYZ to camera, for D65 (CalibrationIlluminant1 21).
    var colorMatrix = TestRaw.camera
    var asShotNeutral: [Double] = [0.5, 1, 0.6]
    var orientation = 1
    var baselineExposure = 0.0
    var defaultCrop: (x: Int, y: Int, width: Int, height: Int)?
    var opcodeList3: [UInt8]?

    /// XYZ (D65) to a camera whose channels are linear sRGB's, scaled by the as-shot neutral so
    /// that D65 white reads (0.5, 1, 0.6).
    static let camera: [Double] = {
        let xyzToSRGB: [Double] = [3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252]
        let scale = [0.5, 1, 0.6]
        return (0..<9).map { xyzToSRGB[$0] * scale[$0 / 3] }
    }()

    /// A mosaic whose photosites see `light(x, y)` (white-balanced camera light, 1 = the clip of a
    /// channel whose neutral is 1), clipped at white like a sensor.
    static func mosaic(width: Int, height: Int, neutral: [Double] = [0.5, 1, 0.6], cfa: [UInt8] = [0, 1, 1, 2], black: Int = 0, white: Int = 4095,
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

    func data() -> Data {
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
        let pixels = samples.flatMap { le16(Int($0)) }
        short(TIFFTag.newSubfileType, [0])
        long(TIFFTag.imageWidth, [width])
        long(TIFFTag.imageLength, [height])
        short(TIFFTag.bitsPerSample, [Int](repeating: 16, count: planes))
        short(TIFFTag.compression, [1])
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

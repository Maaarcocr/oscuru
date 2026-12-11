import Foundation

/// A DNG file of one directory holding the raw picture in one strip, with what stage 1 reads: the
/// pattern (for a mosaic), black and white levels, a colour matrix, the as-shot neutral. The speed
/// test's made-up raw files and the developer's tests are written by it, laid out as phones write
/// theirs (a make and model, DNG 1.4 readable from 1.1, a level for each plane) so that Apple's
/// decoder reads them too.
package struct DNGWriter {
    package var width: Int
    package var height: Int
    /// 1 for a mosaic, 3 for a linear (demosaiced) picture.
    package var planes = 1
    package var bits = 16
    /// The Compression tag; the strip is written as it is given.
    package var compression = 1
    /// The 2×2 pattern, row by row (0 red, 1 green, 2 blue).
    package var cfa: [UInt8] = [0, 1, 1, 2]
    package var black = 0
    package var white = 4095
    /// XYZ to camera, for D65 (CalibrationIlluminant1 21).
    package var colorMatrix: [Double]
    package var asShotNeutral: [Double]
    package var orientation = 1
    package var baselineExposure = 0.0
    package var defaultCrop: (x: Int, y: Int, width: Int, height: Int)?
    package var opcodeList3: [UInt8]?
    /// More tags, written as UNDEFINED bytes (a ProfileGainTableMap, say).
    package var tags: [Int: [UInt8]] = [:]
    /// SubTileBlockSize: the strip is stored in blocks of this many rows and columns.
    package var subTileBlock: (rows: Int, columns: Int)?
    package var make = "Oscuru"
    package var model = "Test camera"

    package init(width: Int, height: Int, colorMatrix: [Double] = DNGWriter.camera, asShotNeutral: [Double] = DNGWriter.neutral) {
        self.width = width
        self.height = height
        self.colorMatrix = colorMatrix
        self.asShotNeutral = asShotNeutral
    }

    /// A made-up camera's as-shot neutral under D65.
    package static let neutral: [Double] = [0.5, 1, 0.6]

    /// XYZ (D65) to a made-up camera whose channels are linear sRGB's, scaled by `neutral` so that
    /// D65 white reads it.
    package static let camera: [Double] = {
        let xyzToSRGB: [Double] = [3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252]
        return (0..<9).map { xyzToSRGB[$0] * neutral[$0 / 3] }
    }()

    /// Samples as a strip of `bits`-bit values: 16 as little-endian words, any other number packed
    /// most significant bit first, each row starting on a whole byte.
    package func strip(_ samples: [UInt16]) -> [UInt8] {
        var out: [UInt8] = []
        if bits == 16 {
            out.reserveCapacity(samples.count * 2)
            for v in samples {
                out.append(UInt8(v & 0xFF))
                out.append(UInt8(v >> 8))
            }
            return out
        }
        for row in 0..<height {
            var buffer: UInt64 = 0, held = 0
            for v in samples[(row * width * planes)..<((row + 1) * width * planes)] {
                buffer = buffer << UInt64(bits) | UInt64(v)
                held += bits
                while held >= 8 {
                    out.append(UInt8(buffer >> UInt64(held - 8) & 0xFF))
                    held -= 8
                }
            }
            if held > 0 { out.append(UInt8(buffer << UInt64(8 - held) & 0xFF)) }
        }
        return out
    }

    /// The file, its picture `strip`.
    package func data(strip pixels: [UInt8]) -> Data {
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
        long(TIFFTag.newSubfileType, [0])
        long(TIFFTag.imageWidth, [width])
        long(TIFFTag.imageLength, [height])
        short(TIFFTag.bitsPerSample, [Int](repeating: bits, count: planes))
        short(TIFFTag.compression, [compression])
        short(TIFFTag.photometric, [planes == 1 ? 32803 : 34892])
        bytes(TIFFTag.make, 2, Array(make.utf8) + [0])
        bytes(TIFFTag.model, 2, Array(model.utf8) + [0])
        short(TIFFTag.orientation, [orientation])
        short(TIFFTag.samplesPerPixel, [planes])
        long(TIFFTag.rowsPerStrip, [height])
        long(TIFFTag.stripByteCounts, [pixels.count])
        long(TIFFTag.stripOffsets, [0])  // set below
        short(TIFFTag.planarConfiguration, [1])
        if planes == 1 {
            short(TIFFTag.cfaRepeatPatternDim, [2, 2])
            bytes(TIFFTag.cfaPattern, 1, cfa)
        }
        bytes(TIFFTag.dngVersion, 1, [1, 4, 0, 0])
        bytes(TIFFTag.dngBackwardVersion, 1, [1, 1, 0, 0])
        bytes(TIFFTag.uniqueCameraModel, 2, Array("\(make) \(model)".utf8) + [0])
        long(TIFFTag.blackLevel, [Int](repeating: black, count: planes))
        long(TIFFTag.whiteLevel, [Int](repeating: white, count: planes))
        rational(TIFFTag.colorMatrix1, colorMatrix, signed: true)
        rational(TIFFTag.asShotNeutral, asShotNeutral, signed: false)
        rational(TIFFTag.baselineExposure, [baselineExposure], signed: true)
        short(TIFFTag.calibrationIlluminant1, [21])  // D65
        if let crop = defaultCrop {
            long(TIFFTag.defaultCropOrigin, [crop.x, crop.y])
            long(TIFFTag.defaultCropSize, [crop.width, crop.height])
        }
        if let list = opcodeList3 { bytes(TIFFTag.opcodeList3, 7, list) }
        if let block = subTileBlock { long(TIFFTag.subTileBlockSize, [block.rows, block.columns]) }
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
        var file = Data([0x49, 0x49] + le16(42) + le32(8) + directory + values)
        let pictureAt = file.count
        file.append(contentsOf: pixels)
        file.replaceSubrange(stripOffsetEntry..<(stripOffsetEntry + 4), with: le32(pictureAt))
        return file
    }
}

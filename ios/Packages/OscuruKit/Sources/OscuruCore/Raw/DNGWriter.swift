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
    /// `data(samples:)` writes the picture in lossless JPEG tiles of this size, as cameras do (a
    /// Bayer tile as two components side by side, its precision the white level's bits), rather
    /// than in one strip.
    package var tile: (width: Int, height: Int)?
    package var make = "Oscuru"
    package var model = "Test camera"
    /// Camera profile identifier when the DNG distinguishes lenses on one device.
    package var uniqueCameraModel: String?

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
        var matrix = [Double](repeating: 0, count: 9)
        for i in 0..<9 { matrix[i] = xyzToSRGB[i] * neutral[i / 3] }
        return matrix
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

    /// The file, its picture `samples` (`planes` a pixel, rows top to bottom): in lossless JPEG
    /// tiles if `tile` says so, else in one strip as `bits` says.
    package func data(samples: [UInt16]) -> Data {
        guard let tile else { return data(strip: strip(samples)) }
        precondition(planes > 1 || tile.width % 2 == 0, "a Bayer tile is two components side by side")
        let across = (width + tile.width - 1) / tile.width, down = (height + tile.height - 1) / tile.height
        let precision = max(2, Int.bitWidth - white.leadingZeroBitCount)
        var tiles = [[UInt8]](repeating: [], count: across * down)
        tiles.withUnsafeMutableBufferPointer { out in
            let out = out.baseAddress!
            Demosaic.each(across * down) { index in
                let left = index % across * tile.width, top = index / across * tile.height
                // Tiles past the picture's edge are whole, filled out with the samples at its edge.
                var piece = [UInt16](repeating: 0, count: tile.width * tile.height * planes)
                for y in 0..<tile.height {
                    let row = min(top + y, height - 1)
                    for x in 0..<tile.width {
                        let column = min(left + x, width - 1)
                        for p in 0..<planes { piece[(y * tile.width + x) * planes + p] = samples[(row * width + column) * planes + p] }
                    }
                }
                let components = planes == 1 ? 2 : planes
                out[index] = LosslessJPEG.encode(piece, columns: tile.width * planes / components, rows: tile.height, components: components, precision: precision)
            }
        }
        return file(pieces: tiles, tiled: true)
    }

    /// The file, its picture `strip` (stored as it is given, compressed as `compression` says).
    package func data(strip pixels: [UInt8]) -> Data { file(pieces: [pixels], tiled: false) }

    /// The file: a header, the directory, its values, then the picture's pieces (one strip, or
    /// tiles of `tile`'s size).
    private func file(pieces: [[UInt8]], tiled: Bool) -> Data {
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
        short(TIFFTag.bitsPerSample, [Int](repeating: tiled ? 16 : bits, count: planes))
        short(TIFFTag.compression, [tiled ? 7 : compression])
        short(TIFFTag.photometric, [planes == 1 ? 32803 : 34892])
        bytes(TIFFTag.make, 2, Array(make.utf8) + [0])
        bytes(TIFFTag.model, 2, Array(model.utf8) + [0])
        short(TIFFTag.orientation, [orientation])
        short(TIFFTag.samplesPerPixel, [planes])
        // Where the pieces are, set below.
        let offsetsTag = tiled ? TIFFTag.tileOffsets : TIFFTag.stripOffsets
        if let tile, tiled {
            long(TIFFTag.tileWidth, [tile.width])
            long(TIFFTag.tileLength, [tile.height])
            long(TIFFTag.tileByteCounts, pieces.map(\.count))
        } else {
            long(TIFFTag.rowsPerStrip, [height])
            long(TIFFTag.stripByteCounts, pieces.map(\.count))
        }
        long(offsetsTag, [Int](repeating: 0, count: pieces.count))
        short(TIFFTag.planarConfiguration, [1])
        if planes == 1 {
            short(TIFFTag.cfaRepeatPatternDim, [2, 2])
            bytes(TIFFTag.cfaPattern, 1, cfa)
        }
        bytes(TIFFTag.dngVersion, 1, [1, 4, 0, 0])
        bytes(TIFFTag.dngBackwardVersion, 1, [1, 1, 0, 0])
        bytes(TIFFTag.uniqueCameraModel, 2, Array((uniqueCameraModel ?? "\(make) \(model)").utf8) + [0])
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
        // Header, the directory, its values, then the pieces: where they start is known once the
        // values are laid out (the offsets take the same room whatever they are).
        let directorySize = 2 + entries.count * 12 + 4
        var at = 8 + directorySize
        for e in entries where e.bytes.count > 4 { at += (e.bytes.count + 1) / 2 * 2 }
        var offsets: [Int] = []
        for piece in pieces {
            offsets.append(at)
            at += piece.count
        }
        if let index = entries.firstIndex(where: { $0.tag == offsetsTag }) { entries[index].bytes = offsets.flatMap(le32) }
        var valuesAt = 8 + directorySize
        var directory: [UInt8] = le16(entries.count)
        var values: [UInt8] = []
        for e in entries {
            directory += le16(e.tag) + le16(e.type) + le32(e.count)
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
        var file = Data(capacity: at)
        file.append(contentsOf: [0x49, 0x49, 42, 0, 8, 0, 0, 0])
        file.append(contentsOf: directory)
        file.append(contentsOf: values)
        for piece in pieces { file.append(contentsOf: piece) }
        return file
    }
}

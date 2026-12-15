import Dispatch
import Foundation

/// A raw file in memory: its description and its bytes, from which its samples are decoded.
public final class RawFile: Sendable {
    public let negative: RawNegative
    let bytes: [UInt8]
    private let camera: CameraMosaic?

    public init(data: Data) throws {
        let bytes = [UInt8](data)
        let file: TIFFFile
        do { file = try TIFFFile(bytes: bytes) } catch { throw RawNegative.Failure.notRaw }
        negative = try RawNegative(file: file)
        self.bytes = bytes
        camera = nil
    }

    /// Camera codecs expose active sensor sites, before any black subtraction or colour work.
    /// They learn the black levels while unpacking. Use those same sites for the first render.
    package init(negative: RawNegative, sites: [UInt16],
                 expand: (@Sendable ([UInt16]) throws -> [UInt16])? = nil,
                 unpack: @escaping @Sendable () throws -> [UInt16]) throws {
        guard (negative.cfa?.isBayer == true && expand == nil) || (negative.isXTrans && expand != nil),
            negative.width > 0, negative.height > 0,
            negative.width <= Int.max / negative.height, negative.width * negative.height == sites.count
        else { throw RawNegative.Failure.damaged("the samples do not fill the sensor") }
        self.negative = negative
        bytes = []
        camera = CameraMosaic(sites, expand: expand, unpack: unpack)
    }

    private final class CameraMosaic: @unchecked Sendable {
        private let lock = NSLock()
        private var first: [UInt16]?
        let expand: (@Sendable ([UInt16]) throws -> [UInt16])?
        private let unpack: @Sendable () throws -> [UInt16]

        init(_ sites: [UInt16], expand: (@Sendable ([UInt16]) throws -> [UInt16])?,
             unpack: @escaping @Sendable () throws -> [UInt16]) {
            self.expand = expand
            first = sites
            self.unpack = unpack
        }

        func takeFirst() -> [UInt16]? {
            lock.withLock {
                defer { first = nil }
                return first
            }
        }

        func read() throws -> [UInt16] { try takeFirst() ?? unpack() }
    }

    package func releaseCameraSites() { _ = camera?.takeFirst() }

    /// The raw picture's samples as stored (the DNG SDK's stage 1), planes interleaved, row after
    /// row, with opcode list 1 applied. `codecs` decodes what this core doesn't: JPEG XL tiles and
    /// lossy JPEG, from the platform.
    public func stored(codecs: RawCodecs = RawCodecs()) throws -> StoredPicture {
        if let camera {
            let sites = try camera.read()
            guard sites.count == negative.width * negative.height else { throw RawNegative.Failure.damaged("the sensor size changed") }
            let channels = try camera.expand?(sites) ?? sites
            guard channels.count == sites.count * negative.planes else { throw RawNegative.Failure.damaged("incomplete camera image") }
            return StoredPicture(width: negative.width, height: negative.height, planes: negative.planes, integers: channels, floats: [])
        }
        var picture = try RawDecoder(file: self, codecs: codecs).decode()
        if !negative.opcodes1.isEmpty { picture.apply(negative.opcodes1, negative: negative) }
        return picture
    }

    /// Whether `stored(codecs:)` can read the picture's samples (their compression, the platform
    /// decoders it needs, their size), found without decoding them: throws what it would.
    public func checkStored(codecs: RawCodecs = RawCodecs()) throws {
        if camera == nil { try RawDecoder(file: self, codecs: codecs).check() }
    }
}

/// Decoders the platform provides for compressions this core doesn't read itself.
public struct RawCodecs: Sendable {
    /// A decoded tile: its size, samples per pixel, and samples (as their stored values, 0…65535
    /// for integers, or floats as stored).
    public struct Tile: Sendable {
        public var width: Int
        public var height: Int
        public var planes: Int
        public var samples: [Float]

        public init(width: Int, height: Int, planes: Int, samples: [Float]) {
            self.width = width
            self.height = height
            self.planes = planes
            self.samples = samples
        }
    }

    /// JPEG XL (DNG 1.7, compression 52546).
    public var jpegXL: (@Sendable (Data) throws -> Tile)?
    /// Lossy JPEG (compression 34892).
    public var lossyJPEG: (@Sendable (Data) throws -> Tile)?

    public init(jpegXL: (@Sendable (Data) throws -> Tile)? = nil, lossyJPEG: (@Sendable (Data) throws -> Tile)? = nil) {
        self.jpegXL = jpegXL
        self.lossyJPEG = lossyJPEG
    }
}

/// The stored samples of a raw picture: whole numbers of up to 16 bits, or floats (for floating
/// point DNGs and integers of more than 16 bits), planes interleaved, row after row.
public struct StoredPicture: Sendable {
    public var width: Int
    public var height: Int
    public var planes: Int
    public var integers: [UInt16]
    public var floats: [Float]

    public var isFloat: Bool { !floats.isEmpty }

    @inline(__always)
    public func value(_ x: Int, _ y: Int, _ plane: Int) -> Float {
        let index = (y * width + x) * planes + plane
        return isFloat ? floats[index] : Float(integers[index])
    }

    /// Applies opcode list 1 (logical range 0…65535 for integers).
    mutating func apply(_ opcodes: [RawOpcode], negative: RawNegative) {
        var image = RawImage(width: width, height: height, planes: planes, samples: isFloat ? floats : integers.map(Float.init))
        for opcode in opcodes { opcode.apply(to: &image, bounds: (width, height), cfa: negative.cfa, stage: isFloat ? 3 : 1) }
        if isFloat {
            floats = image.samples
        } else {
            integers = image.samples.map { UInt16(min(max($0.rounded(), 0), 65535)) }
        }
    }
}

/// Reads the samples of a raw picture out of its strips or tiles.
struct RawDecoder {
    let file: RawFile
    let codecs: RawCodecs

    var negative: RawNegative { file.negative }
    var storage: RawStorage { file.negative.storage }

    enum Failure: Error { case damaged(String), unsupported(String) }

    /// Throws what `decode` would for a picture it can't read, without decoding it.
    func check() throws {
        let s = storage
        let bits = s.bitsPerSample[0]
        let floating = s.sampleFormat == 3
        guard [1, 7, 8, 34892, 52546].contains(s.compression) else { throw RawNegative.Failure.unsupported("its compression (\(s.compression)) is not read") }
        if s.compression == 52546, codecs.jpegXL == nil { throw RawNegative.Failure.unsupported("its JPEG XL compression needs the platform's decoder") }
        if s.compression == 34892, codecs.lossyJPEG == nil { throw RawNegative.Failure.unsupported("its lossy JPEG needs the platform's decoder") }
        if s.subTileBlockRows > 1 || s.subTileBlockColumns > 1 {
            guard s.compression == 1 else { throw RawNegative.Failure.unsupported("its tiles are made of blocks") }
            guard s.pieceHeight % s.subTileBlockRows == 0, s.pieceWidth % s.subTileBlockColumns == 0 else {
                throw RawNegative.Failure.damaged("its tiles are not made of whole blocks")
            }
        }
        // What `unpack` reads (uncompressed and deflated pieces).
        if [1, 8].contains(s.compression), !(floating ? [16, 24, 32].contains(bits) : (1...32).contains(bits)) {
            throw RawNegative.Failure.unsupported("its samples are \(bits)-bit\(floating ? " floats" : "")")
        }
    }

    func decode() throws -> StoredPicture {
        try check()
        let n = negative
        let s = storage
        let bits = s.bitsPerSample[0]
        let floating = s.sampleFormat == 3
        // Whole numbers of up to 16 bits are kept as such, whichever way they are compressed
        // (a platform decoder's tiles too); floats and wider numbers as floats.
        let wide = floating || bits > 16

        let width = n.width, height = n.height, planes = n.planes
        let separate = s.planarConfiguration == 2 && planes > 1
        let piecePlanes = separate ? 1 : planes
        let across = (width + s.pieceWidth - 1) / s.pieceWidth
        let down = (height + s.pieceHeight - 1) / s.pieceHeight
        let piecesPerPlane = across * down
        // Pieces stored block by block (SubTileBlockSize); blocks one row high are rows already.
        let blocks = s.subTileBlockRows > 1
        var integers = wide ? [UInt16]() : [UInt16](repeating: 0, count: width * height * planes)
        var floats = wide ? [Float](repeating: 0, count: width * height * planes) : [Float]()
        let failure = DecodeFailure()

        integers.withUnsafeMutableBufferPointer { integerBuffer in
            floats.withUnsafeMutableBufferPointer { floatBuffer in
                let out = Destination(integers: integerBuffer.baseAddress, floats: floatBuffer.baseAddress)
                DispatchQueue.concurrentPerform(iterations: piecesPerPlane * (separate ? planes : 1)) { index in
                    do {
                        let plane = separate ? index / piecesPerPlane : 0
                        let piece = index % piecesPerPlane
                        let left = (piece % across) * s.pieceWidth
                        let top = (piece / across) * s.pieceHeight
                        // Strips are as tall as the rows left; tiles are always whole.
                        let rows = s.tiled ? s.pieceHeight : min(s.pieceHeight, height - top)
                        let columns = s.pieceWidth
                        let validRows = min(rows, height - top), validColumns = min(columns, width - left)
                        // Uncompressed 16-bit samples go straight into the picture, unless they are
                        // stored in blocks.
                        if s.compression == 1, bits == 16, !floating, !blocks {
                            let offset = s.offsets[index], count = s.counts[index]
                            guard count >= columns * rows * piecePlanes * 2 else { throw RawNegative.Failure.damaged("a piece of its raw picture is too short") }
                            let big = s.bigEndian
                            self.file.bytes.withUnsafeBufferPointer { all in
                                let words = UnsafeRawPointer(all.baseAddress! + offset)
                                let picture = out.integers!
                                Demosaic.rows(validRows) { row in
                                    let to = picture + ((top + row) * width + left) * planes + plane
                                    for column in 0..<validColumns {
                                        for p in 0..<piecePlanes {
                                            let word = words.loadUnaligned(fromByteOffset: 2 * ((row * columns + column) * piecePlanes + p), as: UInt16.self)
                                            to[column * planes + p] = big ? UInt16(bigEndian: word) : UInt16(littleEndian: word)
                                        }
                                    }
                                }
                            }
                            return
                        }
                        var samples = try self.piece(index, columns: columns, rows: rows, planes: piecePlanes)
                        if blocks {
                            guard rows % s.subTileBlockRows == 0 else { throw RawNegative.Failure.damaged("a piece of its raw picture is not made of whole blocks") }
                            let block = (rows: s.subTileBlockRows, columns: s.subTileBlockColumns)
                            switch samples {
                            case .integers(let values): samples = .integers(RawDecoder.unblocked(values, columns: columns, rows: rows, planes: piecePlanes, block: block))
                            case .floats(let values): samples = .floats(RawDecoder.unblocked(values, columns: columns, rows: rows, planes: piecePlanes, block: block))
                            }
                        }
                        // Row by row into the picture: whole runs when the piece holds every plane,
                        // else one plane's samples `planes` apart.
                        func place<T>(_ values: [T], into picture: UnsafeMutablePointer<T>) {
                            values.withUnsafeBufferPointer { v in
                                for row in 0..<validRows {
                                    let from = v.baseAddress! + row * columns * piecePlanes
                                    let to = picture + ((top + row) * width + left) * planes + plane
                                    if piecePlanes == planes {
                                        to.update(from: from, count: validColumns * planes)
                                    } else {
                                        for column in 0..<validColumns { to[column * planes] = from[column] }
                                    }
                                }
                            }
                        }
                        switch samples {
                        case .integers(let values):
                            place(values, into: out.integers!)
                        case .floats(let values) where wide:
                            place(values, into: out.floats!)
                        case .floats(let values):
                            place(values.map { UInt16(min(max($0.rounded(), 0), 65535)) }, into: out.integers!)
                        }
                    } catch {
                        failure.record(error)
                    }
                }
            }
        }
        if let error = failure.error { throw error }
        var picture = StoredPicture(width: width, height: height, planes: planes, integers: integers, floats: floats)
        if s.rowInterleave > 1 || s.columnInterleave > 1 { picture = deinterleave(picture, rows: s.rowInterleave, columns: s.columnInterleave) }
        return picture
    }

    enum Samples {
        case integers([UInt16])
        case floats([Float])
    }

    /// A piece's samples (`columns` × `rows` pixels, `planes` a pixel) stored as SubTileBlockSize
    /// says, block by block (each `block.rows` × `block.columns` pixels, row by row), the blocks
    /// row by row, put back into rows, as the DNG SDK reorders them.
    static func unblocked<T>(_ values: [T], columns: Int, rows: Int, planes: Int, block: (rows: Int, columns: Int)) -> [T] {
        var out = values
        let run = block.columns * planes
        var from = 0
        for blockTop in stride(from: 0, to: rows, by: block.rows) {
            for blockLeft in stride(from: 0, to: columns, by: block.columns) {
                for row in blockTop..<(blockTop + block.rows) {
                    let to = (row * columns + blockLeft) * planes
                    for i in 0..<run { out[to + i] = values[from + i] }
                    from += run
                }
            }
        }
        return out
    }

    /// The samples of one strip or tile, `columns` × `rows` × `planes`, row after row.
    func piece(_ index: Int, columns: Int, rows: Int, planes: Int) throws -> Samples {
        let s = storage
        let offset = s.offsets[index], count = s.counts[index]
        let bytes = file.bytes
        let expected = columns * rows * planes
        switch s.compression {
        case 1:
            return try bytes.withUnsafeBufferPointer { all in
                try unpack(UnsafeBufferPointer(rebasing: all[offset..<(offset + count)]), columns: columns, rows: rows, planes: planes)
            }
        case 7:
            let values = try bytes.withUnsafeBufferPointer { all in
                try LosslessJPEG.decode(UnsafeBufferPointer(rebasing: all[offset..<(offset + count)]), quirk16: s.losslessJPEG16BitQuirk)
            }
            guard values.count >= expected else {
                // A strip may hold fewer rows than RowsPerStrip says when the picture ends.
                if !s.tiled, values.count % (columns * planes) == 0 { return .integers(values + [UInt16](repeating: 0, count: expected - values.count)) }
                throw RawNegative.Failure.damaged("a piece of its raw picture is too short")
            }
            return .integers(values.count == expected ? values : Array(values.prefix(expected)))
        case 8:
            let bytesPerSample = (s.bitsPerSample[0] + 7) / 8
            let inflated = try Inflate.zlib(Array(bytes[offset..<(offset + count)]), expectedSize: expected * bytesPerSample)
            guard inflated.count >= expected * bytesPerSample else { throw RawNegative.Failure.damaged("a deflated piece is too short") }
            return try undoPredictor(inflated, columns: columns, rows: rows, planes: planes)
        case 52546:
            let tile = try codecs.jpegXL!(Data(bytes[offset..<(offset + count)]))
            return .floats(try fit(tile, columns: columns, rows: rows, planes: planes))
        default:
            let tile = try codecs.lossyJPEG!(jpegWithTables(Data(bytes[offset..<(offset + count)])))
            return .floats(try fit(tile, columns: columns, rows: rows, planes: planes))
        }
    }

    /// A platform-decoded tile's samples laid out as the piece's.
    func fit(_ tile: RawCodecs.Tile, columns: Int, rows: Int, planes: Int) throws -> [Float] {
        guard tile.planes == planes, tile.width >= 1, tile.height >= 1 else { throw RawNegative.Failure.damaged("a tile decodes to the wrong number of planes") }
        if tile.width == columns, tile.height == rows { return tile.samples }
        var out = [Float](repeating: 0, count: columns * rows * planes)
        for row in 0..<min(rows, tile.height) {
            for column in 0..<min(columns, tile.width) {
                for p in 0..<planes { out[(row * columns + column) * planes + p] = tile.samples[(row * tile.width + column) * planes + p] }
            }
        }
        return out
    }

    /// A lossy JPEG tile with the IFD's shared tables (JPEGTables) put in front of its own markers.
    func jpegWithTables(_ data: Data) -> Data {
        guard let tables = storage.jpegTables, tables.count > 4, data.count > 2 else { return data }
        // Tables: SOI, tables, EOI. Tile: SOI, its own markers. Result: SOI, tables, the tile's rest.
        var out = Data(tables.prefix(tables.count - 2))
        out.append(data.dropFirst(2))
        return out
    }

    /// Uncompressed samples of any bit depth: 8, 16 and 32 as stored in the file's byte order,
    /// half and 24-bit floats, and other depths packed most significant bit first, each row
    /// starting on a whole byte.
    func unpack(_ input: UnsafeBufferPointer<UInt8>, columns: Int, rows: Int, planes: Int) throws -> Samples {
        let s = storage
        let bits = s.bitsPerSample[0]
        let floating = s.sampleFormat == 3
        let perRow = columns * planes
        let count = perRow * rows
        let big = s.bigEndian
        func need(_ bytes: Int) throws { guard input.count >= bytes else { throw RawNegative.Failure.damaged("a piece of its raw picture is too short") } }
        switch (bits, floating) {
        case (8, false):
            try need(count)
            return .integers((0..<count).map { UInt16(input[$0]) })
        case (16, false):
            try need(count * 2)
            var out = [UInt16](repeating: 0, count: count)
            out.withUnsafeMutableBufferPointer { o in
                let op = o.baseAddress!, words = UnsafeRawPointer(input.baseAddress!)
                Demosaic.rows(rows) { row in
                    for i in (row * perRow)..<((row + 1) * perRow) {
                        let word = words.loadUnaligned(fromByteOffset: 2 * i, as: UInt16.self)
                        op[i] = big ? UInt16(bigEndian: word) : UInt16(littleEndian: word)
                    }
                }
            }
            return .integers(out)
        case (16, true):
            try need(count * 2)
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count { out[i] = Float(Float16(bitPattern: RawDecoder.word(input, 2 * i, big))) }
            return .floats(out)
        case (24, true):
            try need(count * 3)
            return .floats((0..<count).map { i in
                let b = big ? (input[3 * i], input[3 * i + 1], input[3 * i + 2]) : (input[3 * i + 2], input[3 * i + 1], input[3 * i])
                return RawDecoder.fp24(b.0, b.1, b.2)
            })
        case (32, _):
            try need(count * 4)
            return .floats((0..<count).map { i in
                let b0 = UInt32(input[4 * i]), b1 = UInt32(input[4 * i + 1]), b2 = UInt32(input[4 * i + 2]), b3 = UInt32(input[4 * i + 3])
                let word = big ? b0 << 24 | b1 << 16 | b2 << 8 | b3 : b3 << 24 | b2 << 16 | b1 << 8 | b0
                return floating ? Float(bitPattern: word) : Float(word)
            })
        case (1...31, false):
            let rowBytes = (perRow * bits + 7) / 8
            try need(rowBytes * rows)
            var out = [UInt16](repeating: 0, count: bits > 16 ? 0 : count)
            var wider = [Float](repeating: 0, count: bits > 16 ? count : 0)
            let mask = UInt64((1 << bits) - 1)
            for row in 0..<rows {
                var buffer: UInt64 = 0, held = 0, at = row * rowBytes
                for column in 0..<perRow {
                    while held < bits {
                        buffer = buffer << 8 | UInt64(input[at])
                        at += 1
                        held += 8
                    }
                    let value = (buffer >> UInt64(held - bits)) & mask
                    held -= bits
                    if bits > 16 { wider[row * perRow + column] = Float(value) } else { out[row * perRow + column] = UInt16(truncatingIfNeeded: value) }
                }
            }
            // Wider than 16 bits: as floats, as `decode` keeps them.
            return bits > 16 ? .floats(wider) : .integers(out)
        default:
            throw RawNegative.Failure.unsupported("its samples are \(bits)-bit\(floating ? " floats" : "")")
        }
    }

    @inline(__always)
    static func word(_ input: UnsafeBufferPointer<UInt8>, _ at: Int, _ big: Bool) -> UInt16 {
        let first = UInt16(input[at]), second = UInt16(input[at + 1])
        return big ? first << 8 | second : second << 8 | first
    }

    /// DNG's 24-bit float: sign, 7-bit exponent (bias 64), 16-bit mantissa.
    static func fp24(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8) -> Float {
        let sign = UInt32(b0 >> 7)
        var exponent = Int(b0 & 0x7F)
        var mantissa = UInt32(b1) << 8 | UInt32(b2)
        if exponent == 0 {
            if mantissa == 0 { return sign == 1 ? -0 : 0 }
            // Denormal: normalize.
            while mantissa & 0x10000 == 0 {
                mantissa <<= 1
                exponent -= 1
            }
            exponent += 1
            mantissa &= 0xFFFF
        } else if exponent == 0x7F {
            return mantissa == 0 ? (sign == 1 ? -.infinity : .infinity) : .nan
        }
        let bits = sign << 31 | UInt32(exponent - 64 + 127) << 23 | mantissa << 7
        return Float(bitPattern: bits)
    }

    /// Deflated samples with their predictor undone: none, horizontal differences (every sample,
    /// every second or every fourth), or the floating point predictor's byte planes.
    func undoPredictor(_ data: [UInt8], columns: Int, rows: Int, planes: Int) throws -> Samples {
        let s = storage
        let bits = s.bitsPerSample[0]
        let bytesPerSample = (bits + 7) / 8
        let perRow = columns * planes
        var data = data
        switch s.predictor {
        case 3, 34894, 34895:
            let factor = s.predictor == 34894 ? 2 : (s.predictor == 34895 ? 4 : 1)
            let stride = planes * factor
            let rowBytes = perRow * bytesPerSample
            var out = [Float](repeating: 0, count: perRow * rows)
            for row in 0..<rows {
                let base = row * rowBytes
                // Undo the byte differences, every `stride` bytes.
                if rowBytes > stride {
                    for i in stride..<rowBytes { data[base + i] = data[base + i] &+ data[base + i - stride] }
                }
                // Reassemble: byte planes, most significant first.
                for i in 0..<perRow {
                    var word: UInt32 = 0
                    for b in 0..<bytesPerSample { word = word << 8 | UInt32(data[base + b * perRow + i]) }
                    switch bytesPerSample {
                    case 2: out[row * perRow + i] = Float(Float16(bitPattern: UInt16(word)))
                    case 3: out[row * perRow + i] = RawDecoder.fp24(UInt8(word >> 16), UInt8(word >> 8 & 0xFF), UInt8(word & 0xFF))
                    default: out[row * perRow + i] = Float(bitPattern: word)
                    }
                }
            }
            return .floats(out)
        case 1, 2, 34892, 34893:
            let samples = try data.withUnsafeBufferPointer { try unpack($0, columns: columns, rows: rows, planes: planes) }
            let factor = s.predictor == 34892 ? 2 : (s.predictor == 34893 ? 4 : 1)
            let stride = planes * factor
            guard s.predictor != 1, perRow > stride else { return samples }
            switch samples {
            case .integers(var values):
                let mask: UInt32 = bits >= 16 ? 0xFFFF : (1 << bits) - 1
                for row in 0..<rows {
                    let base = row * perRow
                    for i in stride..<perRow { values[base + i] = UInt16((UInt32(values[base + i]) &+ UInt32(values[base + i - stride])) & mask) }
                }
                return .integers(values)
            case .floats(var values):
                // Differences of 32-bit integers (stored as floats here only by type).
                for row in 0..<rows {
                    let base = row * perRow
                    for i in stride..<perRow { values[base + i] = Float(UInt32(values[base + i]) &+ UInt32(values[base + i - stride])) }
                }
                return .floats(values)
            }
        default:
            throw RawNegative.Failure.unsupported("its predictor (\(s.predictor)) is not read")
        }
    }

    /// Rows (and columns) stored as interleaved fields put back in order, as the DNG SDK does.
    func deinterleave(_ picture: StoredPicture, rows rowFactor: Int, columns columnFactor: Int) -> StoredPicture {
        var out = picture
        let w = picture.width, h = picture.height, p = picture.planes
        func storedRow(_ y: Int) -> Int {
            let field = y % rowFactor
            return field * (h / rowFactor) + min(field, h % rowFactor) + y / rowFactor
        }
        func storedColumn(_ x: Int) -> Int {
            let field = x % columnFactor
            return field * (w / columnFactor) + min(field, w % columnFactor) + x / columnFactor
        }
        for y in 0..<h {
            let sy = storedRow(y)
            for x in 0..<w {
                let sx = storedColumn(x)
                for plane in 0..<p {
                    let from = (sy * w + sx) * p + plane, to = (y * w + x) * p + plane
                    if picture.isFloat { out.floats[to] = picture.floats[from] } else { out.integers[to] = picture.integers[from] }
                }
            }
        }
        return out
    }
}

/// Where decoded pieces go, each into its own part of the picture.
private struct Destination: @unchecked Sendable {
    let integers: UnsafeMutablePointer<UInt16>?
    let floats: UnsafeMutablePointer<Float>?
}

/// The first thing that went wrong among pieces decoded at once.
final class DecodeFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Error?

    var error: Error? { lock.withLock { first } }

    func record(_ error: Error) { lock.withLock { if first == nil { first = error } } }
}

import Foundation

/// A TIFF file's directories and values, read in place: what DNG files (and many cameras' own raw
/// formats) are built on. Nothing is copied out of the file until a value is asked for, and every
/// read is checked against the file's end, so a damaged file throws rather than crashes.
struct TIFFFile {
    let bytes: [UInt8]
    let bigEndian: Bool

    enum Failure: Error, Equatable {
        case notTIFF
        case damaged(String)
    }

    init(bytes: [UInt8]) throws {
        guard bytes.count >= 8 else { throw Failure.notTIFF }
        switch (bytes[0], bytes[1]) {
        case (0x4D, 0x4D): bigEndian = true
        case (0x49, 0x49): bigEndian = false
        default: throw Failure.notTIFF
        }
        self.bytes = bytes
        // 42 is TIFF; Panasonic's and Olympus's raw formats change it but keep the layout.
        let magic = try u16(2)
        guard magic == 42 || magic == 0x55 || magic == 0x4F52 || magic == 0x5352 else { throw Failure.notTIFF }
    }

    // MARK: Numbers in the file's byte order

    func u8(_ at: Int) throws -> Int {
        guard at >= 0, at < bytes.count else { throw Failure.damaged("a value lies outside the file") }
        return Int(bytes[at])
    }

    func u16(_ at: Int) throws -> Int {
        guard at >= 0, at + 2 <= bytes.count else { throw Failure.damaged("a value lies outside the file") }
        return bigEndian ? Int(bytes[at]) << 8 | Int(bytes[at + 1]) : Int(bytes[at + 1]) << 8 | Int(bytes[at])
    }

    func u32(_ at: Int) throws -> Int {
        guard at >= 0, at + 4 <= bytes.count else { throw Failure.damaged("a value lies outside the file") }
        let b0 = Int(bytes[at]), b1 = Int(bytes[at + 1]), b2 = Int(bytes[at + 2]), b3 = Int(bytes[at + 3])
        return bigEndian ? b0 << 24 | b1 << 16 | b2 << 8 | b3 : b3 << 24 | b2 << 16 | b1 << 8 | b0
    }

    func u64(_ at: Int) throws -> UInt64 {
        let first = UInt64(try u32(at)), second = UInt64(try u32(at + 4))
        return bigEndian ? first << 32 | second : second << 32 | first
    }

    // MARK: Directories

    /// The first directory's position.
    func firstOffset() throws -> Int { try u32(4) }

    func directory(at offset: Int) throws -> TIFFDirectory {
        let count = try u16(offset)
        guard count > 0, count < 4096, offset + 2 + count * 12 + 4 <= bytes.count else { throw Failure.damaged("a directory lies outside the file") }
        var entries: [Int: TIFFEntry] = [:]
        entries.reserveCapacity(count)
        for index in 0..<count {
            let at = offset + 2 + index * 12
            let tag = try u16(at)
            let type = try u16(at + 2)
            let values = try u32(at + 4)
            let size = TIFFEntry.size(of: type) * values
            // Values of four bytes or fewer sit in the entry itself; others are pointed to.
            let position = size <= 4 ? at + 8 : try u32(at + 8)
            // An entry that points outside the file is left out rather than failing the file: some
            // cameras write a few broken maker tags next to good image data.
            guard values >= 0, position >= 0, position + size <= bytes.count else { continue }
            entries[tag] = TIFFEntry(tag: tag, type: type, count: values, offset: position, field: at + 8)
        }
        return TIFFDirectory(offset: offset, entries: entries, next: try u32(offset + 2 + count * 12))
    }

    /// Every directory reachable from the first: the chain from the header, each one's SubIFDs and
    /// their chains, in file order of discovery. The EXIF directory is not among them (it holds no
    /// pictures); `exif(of:)` reads it.
    func allDirectories() throws -> [TIFFDirectory] {
        var found: [TIFFDirectory] = []
        var visited = Set<Int>()
        func walk(_ offset: Int, depth: Int) throws {
            var next = offset
            while next != 0, depth < 8, visited.insert(next).inserted, visited.count <= 256 {
                let directory = try self.directory(at: next)
                found.append(directory)
                if let children = directory[TIFFTag.subIFDs] {
                    for child in try integers(children) where child > 0 { try walk(child, depth: depth + 1) }
                }
                next = directory.next
            }
        }
        try walk(try firstOffset(), depth: 0)
        return found
    }

    /// The EXIF directory a directory points to, if any.
    func exif(of directory: TIFFDirectory) throws -> TIFFDirectory? {
        guard let entry = directory[TIFFTag.exifIFD], let offset = try integers(entry).first, offset > 0 else { return nil }
        return try? self.directory(at: offset)
    }

    // MARK: Values

    /// An entry's values as whole numbers (bytes, shorts, longs, and the IFD type).
    func integers(_ entry: TIFFEntry) throws -> [Int] {
        var values: [Int] = []
        values.reserveCapacity(entry.count)
        for index in 0..<entry.count { values.append(try integer(entry, index)) }
        return values
    }

    func integer(_ entry: TIFFEntry, _ index: Int) throws -> Int {
        switch entry.type {
        case 1, 7: return try u8(entry.offset + index)
        case 6: return Int(Int8(truncatingIfNeeded: try u8(entry.offset + index)))
        case 3: return try u16(entry.offset + index * 2)
        case 8: return Int(Int16(truncatingIfNeeded: try u16(entry.offset + index * 2)))
        case 4, 13: return try u32(entry.offset + index * 4)
        case 9: return Int(Int32(truncatingIfNeeded: try u32(entry.offset + index * 4)))
        case 16, 18: return Int(truncatingIfNeeded: try u64(entry.offset + index * 8))
        case 17: return Int(Int64(bitPattern: try u64(entry.offset + index * 8)))
        default: return Int(try number(entry, index))
        }
    }

    /// An entry's values as numbers, whatever their type.
    func numbers(_ entry: TIFFEntry) throws -> [Double] {
        var values: [Double] = []
        values.reserveCapacity(entry.count)
        for index in 0..<entry.count { values.append(try number(entry, index)) }
        return values
    }

    func number(_ entry: TIFFEntry, _ index: Int) throws -> Double {
        switch entry.type {
        case 5:
            let top = try u32(entry.offset + index * 8), bottom = try u32(entry.offset + index * 8 + 4)
            return bottom == 0 ? 0 : Double(top) / Double(bottom)
        case 10:
            let top = Int32(truncatingIfNeeded: try u32(entry.offset + index * 8))
            let bottom = Int32(truncatingIfNeeded: try u32(entry.offset + index * 8 + 4))
            return bottom == 0 ? 0 : Double(top) / Double(bottom)
        case 11: return Double(Float(bitPattern: UInt32(try u32(entry.offset + index * 4))))
        case 12: return Double(bitPattern: try u64(entry.offset + index * 8))
        default: return Double(try integer(entry, index))
        }
    }

    /// An entry's raw bytes (its values as stored, for UNDEFINED data such as opcode lists).
    func data(_ entry: TIFFEntry) -> ArraySlice<UInt8> {
        let size = TIFFEntry.size(of: entry.type) * entry.count
        return bytes[entry.offset..<(entry.offset + size)]
    }

    /// An ASCII (or BYTE) entry as text, up to its first zero.
    func string(_ entry: TIFFEntry) -> String {
        let raw = data(entry)
        let end = raw.firstIndex(of: 0) ?? raw.endIndex
        let text = String(decoding: raw[raw.startIndex..<end], as: UTF8.self)
        return text.trimmingCharacters(in: .whitespaces)
    }
}

/// One directory: its entries by tag.
struct TIFFDirectory {
    let offset: Int
    let entries: [Int: TIFFEntry]
    /// The next directory in its chain, 0 for none.
    let next: Int

    subscript(tag: Int) -> TIFFEntry? { entries[tag] }
}

struct TIFFEntry {
    let tag: Int
    let type: Int
    let count: Int
    /// Where its values are.
    let offset: Int
    /// Where its four-byte value field is (for rewriting it in place).
    let field: Int

    /// Bytes per value of each TIFF type.
    static func size(of type: Int) -> Int {
        switch type {
        case 3, 8: return 2
        case 4, 9, 11, 13: return 4
        case 5, 10, 12, 16, 17, 18: return 8
        default: return 1
        }
    }
}

/// The tags read here, by name. TIFF 6, TIFF/EP, EXIF and DNG 1.7.1.
enum TIFFTag {
    static let newSubfileType = 254
    static let imageWidth = 256
    static let imageLength = 257
    static let bitsPerSample = 258
    static let compression = 259
    static let photometric = 262
    static let make = 271
    static let model = 272
    static let stripOffsets = 273
    static let orientation = 274
    static let samplesPerPixel = 277
    static let rowsPerStrip = 278
    static let stripByteCounts = 279
    static let planarConfiguration = 284
    static let software = 305
    static let dateTime = 306
    static let predictor = 317
    static let tileWidth = 322
    static let tileLength = 323
    static let tileOffsets = 324
    static let tileByteCounts = 325
    static let subIFDs = 330
    static let sampleFormat = 339
    static let jpegTables = 347
    static let xmp = 700
    static let cfaRepeatPatternDim = 33421
    static let cfaPattern = 33422
    static let exifIFD = 34665
    static let iso = 34855

    // EXIF
    static let exposureTime = 33434
    static let fNumber = 33437
    static let dateTimeOriginal = 36867
    static let focalLength = 37386
    static let focalLength35mm = 41989
    static let lensMake = 42035
    static let lensModel = 42036

    // DNG
    static let dngVersion = 50706
    static let dngBackwardVersion = 50707
    static let uniqueCameraModel = 50708
    static let localizedCameraModel = 50709
    static let cfaPlaneColor = 50710
    static let cfaLayout = 50711
    static let linearizationTable = 50712
    static let blackLevelRepeatDim = 50713
    static let blackLevel = 50714
    static let blackLevelDeltaH = 50715
    static let blackLevelDeltaV = 50716
    static let whiteLevel = 50717
    static let defaultScale = 50718
    static let defaultCropOrigin = 50719
    static let defaultCropSize = 50720
    static let colorMatrix1 = 50721
    static let colorMatrix2 = 50722
    static let cameraCalibration1 = 50723
    static let cameraCalibration2 = 50724
    static let reductionMatrix1 = 50725
    static let reductionMatrix2 = 50726
    static let analogBalance = 50727
    static let asShotNeutral = 50728
    static let asShotWhiteXY = 50729
    static let baselineExposure = 50730
    static let baselineNoise = 50731
    static let baselineSharpness = 50732
    static let bayerGreenSplit = 50733
    static let linearResponseLimit = 50734
    static let lensInfo = 50736
    static let chromaBlurRadius = 50737
    static let antiAliasStrength = 50738
    static let shadowScale = 50739
    static let calibrationIlluminant1 = 50778
    static let calibrationIlluminant2 = 50779
    static let bestQualityScale = 50780
    static let activeArea = 50829
    static let maskedAreas = 50830
    static let asShotICCProfile = 50831
    static let cameraCalibrationSignature = 50931
    static let profileCalibrationSignature = 50932
    static let extraCameraProfiles = 50933
    static let asShotProfileName = 50934
    static let noiseReductionApplied = 50935
    static let profileName = 50936
    static let profileHueSatMapDims = 50937
    static let profileHueSatMapData1 = 50938
    static let profileHueSatMapData2 = 50939
    static let profileToneCurve = 50940
    static let profileEmbedPolicy = 50941
    static let profileCopyright = 50942
    static let previewColorSpace = 50970
    static let profileLookTableDims = 50981
    static let profileLookTableData = 50982
    static let opcodeList1 = 51008
    static let opcodeList2 = 51009
    static let opcodeList3 = 51022
    static let noiseProfile = 51041
    static let defaultUserCrop = 51125
    static let defaultBlackRender = 51110
    static let baselineExposureOffset = 51109
    static let profileLookTableEncoding = 51108
    static let profileHueSatMapEncoding = 51107
    static let newRawImageDigest = 51111
    static let profileGainTableMap = 52525
    static let semanticName = 52526
    static let semanticInstanceID = 52528
    static let calibrationIlluminant3 = 52529
    static let cameraCalibration3 = 52530
    static let colorMatrix3 = 52531
    static let illuminantData1 = 52533
    static let illuminantData2 = 52534
    static let illuminantData3 = 52535
    static let maskSubArea = 52536
    static let profileHueSatMapData3 = 52537
    static let reductionMatrix3 = 52538
    static let rgbTables = 52543
    static let profileGainTableMap2 = 52544
    static let columnInterleaveFactor = 52547
    static let imageSequenceInfo = 52548
    static let imageStats = 52550
    static let profileDynamicRange = 52551
    static let profileGroupName = 52552
    static let jxlDistance = 52553
    static let jxlEffort = 52554
    static let jxlDecodeSpeed = 52555
    static let rowInterleaveFactor = 50975
}

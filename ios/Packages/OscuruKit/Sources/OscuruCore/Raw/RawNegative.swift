import Foundation

#if canImport(Android)
    import Android
#endif

/// What a raw file says about its picture: everything developing it needs. Where the sensor's
/// samples are and how they are stored, what their numbers mean (linearization, black and white
/// levels), the colour filter pattern, the crop, the camera's colour (matrices, white), the
/// corrections the camera asks for (DNG opcode lists), its noise, its own embedded profile and the
/// capture's details. Read from a DNG here; other makers' raw formats are described the same way.
///
/// Positions follow the DNG SDK: the stored picture is `width` × `height`; `activeArea` is the part
/// of it with image data, and everything after linearization (opcode lists 2 and 3, the crop, gain
/// maps) is in the active area's coordinates, from its top-left corner.
public struct RawNegative: Sendable {
    public enum Failure: Error, Equatable {
        case notRaw
        /// A raw file this reader can't develop: what it is.
        case unsupported(String)
        case damaged(String)
    }

    // MARK: The camera

    public var make = ""
    public var model = ""
    public var uniqueCameraModel = ""
    public var software = ""
    /// The DNG version, as its four numbers (1, 4, 0, 0); empty for other formats.
    public var dngVersion: [Int] = []

    // MARK: The stored picture

    public var width = 0
    public var height = 0
    /// Samples per pixel: 1 for a mosaic (or a monochrome sensor), 3 for a linear raw picture.
    public var planes = 1
    /// The colour filters over the sensor; nil for a linear raw or monochrome picture.
    public var cfa: ColorFilterArray?
    /// How the samples are stored in the file.
    var storage = RawStorage()

    // MARK: What the numbers mean

    /// Stored value to linear value, for values below its count (larger ones take its last entry).
    public var linearizationTable: [UInt16] = []
    public var black = BlackLevels()
    /// The level at which each plane saturates.
    public var whiteLevels: [Double] = []

    // MARK: Areas, in pixels

    /// The part of the stored picture with image data.
    public var activeArea = RawRect(x: 0, y: 0, width: 0, height: 0)
    /// Covered pixels around it, as the file lists them.
    public var maskedAreas: [RawRect] = []
    /// The crop the camera means, in the active area's pixels (DefaultCropOrigin, DefaultCropSize).
    public var defaultCrop = (x: 0.0, y: 0.0, width: 0.0, height: 0.0)
    /// Pixel aspect: how much wider (h) and taller (v) each pixel should be drawn.
    public var defaultScale = (h: 1.0, v: 1.0)
    public var bestQualityScale = 1.0
    /// The crop the photographer chose in camera, as fractions of the default crop (top, left,
    /// bottom, right).
    public var defaultUserCrop = (top: 0.0, left: 0.0, bottom: 1.0, right: 1.0)
    /// How the picture is turned to stand upright, as TIFF says it (1 as it is, 3 half a turn, 6 a
    /// quarter turn clockwise, 8 a quarter turn anticlockwise; 2, 4, 5, 7 also mirrored).
    public var orientation = 1

    // MARK: Colour

    /// The matrices, illuminants and analog balance of chapter 6, from the file's own profile.
    public var color: CameraColorProfile?
    /// The camera's neutral under the shot's light (AsShotNeutral), in camera colours.
    public var asShotNeutral: [Double]?
    /// The shot's white as a chromaticity (AsShotWhiteXY), when the file gives that instead.
    public var asShotWhite: Chromaticity?
    /// Green split: how much the two greens of a Bayer sensor differ (0 none, 5000 a lot).
    public var bayerGreenSplit = 0.0

    // MARK: Exposure, noise and detail

    /// How far to move the exposure (EV) for the zero point of an exposure slider.
    public var baselineExposure = 0.0
    /// ShadowScale: how strongly a renderer's default black (Camera Raw's "Blacks") acts, 1 normally.
    public var shadowScale = 1.0
    public var baselineNoise = 1.0
    public var baselineSharpness = 1.0
    /// The fraction of the encoding range above which the response may be non-linear.
    public var linearResponseLimit = 1.0
    public var chromaBlurRadius: Double?
    public var antiAliasStrength = 1.0
    /// The noise model: for each plane (or one for all), the variance per unit of signal and at
    /// no signal, on the scale where black is 0 and white is 1: N(x) = √(scale · x + offset).
    public var noiseProfile: [NoiseModel] = []
    /// How much noise reduction the camera already applied (0 none, 1 full); nil when unknown.
    public var noiseReductionApplied: Double?

    // MARK: Corrections the file asks for

    /// Applied to the stored samples as read.
    public var opcodes1: [RawOpcode] = []
    /// Applied just after linearization.
    public var opcodes2: [RawOpcode] = []
    /// Applied just after demosaicing.
    public var opcodes3: [RawOpcode] = []

    /// Lightroom's response to a single FixVignetteRadial on these Bayer cameras.
    /// Changing the polynomial on a flat field gives the same maximum gain of 2.5 at r = 1.
    /// The whole field scales about unity, including points well inside the corners.
    var lensOpcodes: [RawOpcode] {
        guard opcodes3.count == 1, case let .fixVignetteRadial(k, centre) = opcodes3[0].operation,
              isMosaic, make.lowercased() == "apple" else { return opcodes3 }
        switch uniqueCameraModel {
        case "iPhone8,2 back camera", "iPhone8,4 back camera",
             "iPhone9,3 back camera", "iPhone9,4 back camera",
             "iPhone10,1 back camera", "iPhone11,2 back camera", "iPhone12,1 back camera":
            let excess = k.reduce(0, +)
            guard excess.isFinite, excess > 1.5 else { return opcodes3 }
            let scale = 1.5 / excess
            var radial = opcodes3[0]
            radial.operation = .fixVignetteRadial(coefficients: k.map { $0 * scale }, centre: centre)
            return [radial]
        default:
            return opcodes3
        }
    }

    // MARK: The file's own profile, reported for the stages that use it

    public var profile = EmbeddedProfile()

    // MARK: The capture

    public var capture = CaptureDetails()

    /// The camera's number of colours.
    public var colorPlanes: Int { color?.planes ?? (cfa.map { Set($0.colors).count } ?? planes) }

    /// The sensor was a mosaic even if the native unpacker expands it to camera planes.
    public var isMosaic: Bool { cfa != nil || isXTrans }
    package private(set) var isXTrans = false
}

// MARK: - Parts

/// A rectangle of pixels.
public struct RawRect: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public func intersection(_ other: RawRect) -> RawRect {
        let left = max(x, other.x), top = max(y, other.y)
        let right = min(maxX, other.maxX), bottom = min(maxY, other.maxY)
        return RawRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }

    public func insetBy(_ amount: Int) -> RawRect { RawRect(x: x + amount, y: y + amount, width: width - 2 * amount, height: height - 2 * amount) }
    public func offsetBy(x dx: Int, y dy: Int) -> RawRect { RawRect(x: x + dx, y: y + dy, width: width, height: height) }

    public var description: String { "(\(x), \(y), \(width)×\(height))" }
}

/// The repeating pattern of colour filters over the sensor.
public struct ColorFilterArray: Equatable, Sendable {
    /// Rows and columns of the repeating pattern: 2 × 2 for Bayer, 6 × 6 for X-Trans.
    public var rows: Int
    public var columns: Int
    /// The colour plane behind each place of the pattern, row after row (0 red, 1 green, 2 blue
    /// for an RGB camera; planes in `CFAPlaneColor` order otherwise).
    public var colors: [Int]

    public init(rows: Int, columns: Int, colors: [Int]) {
        self.rows = rows
        self.columns = columns
        self.colors = colors
    }

    /// The plane behind the photosite (x, y) of the active area, whose top-left corner is at
    /// (`originX`, `originY`) in the stored picture where the pattern starts.
    @inline(__always)
    public func color(_ x: Int, _ y: Int) -> Int {
        let row = ((y % rows) + rows) % rows, column = ((x % columns) + columns) % columns
        return colors[row * columns + column]
    }

    /// Whether it is a two-by-two pattern of red, two greens and blue.
    public var isBayer: Bool { rows == 2 && columns == 2 && colors.sorted() == [0, 1, 1, 2] }

    /// The same pattern seen from (dx, dy) on: the pattern of a crop that starts there.
    public func shifted(x dx: Int, y dy: Int) -> ColorFilterArray {
        var shifted = colors
        for row in 0..<rows { for column in 0..<columns { shifted[row * columns + column] = color(column + dx, row + dy) } }
        return ColorFilterArray(rows: rows, columns: columns, colors: shifted)
    }
}

/// The level of no light, as DNG describes it: a small repeating pattern of levels (per plane),
/// plus a level for each column and each row of the active area.
public struct BlackLevels: Equatable, Sendable {
    public var repeatRows = 1
    public var repeatColumns = 1
    /// Row after row of the pattern, each place's levels for every plane.
    public var levels: [Double] = [0]
    /// One for each column of the active area (BlackLevelDeltaH); empty for none.
    public var deltaH: [Double] = []
    /// One for each row of the active area (BlackLevelDeltaV); empty for none.
    public var deltaV: [Double] = []

    public init() {}

    /// The black at (x, y) of the active area, for `plane` of `planes`.
    @inline(__always)
    public func level(_ x: Int, _ y: Int, plane: Int = 0, planes: Int = 1) -> Double {
        let index = ((y % repeatRows) * repeatColumns + (x % repeatColumns)) * planes + plane
        var level = index < levels.count ? levels[index] : (levels.last ?? 0)
        if x < deltaH.count { level += deltaH[x] }
        if y < deltaV.count { level += deltaV[y] }
        return level
    }

    /// The largest black of a plane anywhere (white is measured from it).
    public func maximum(plane: Int = 0, planes: Int = 1) -> Double {
        var largest = -Double.infinity
        for place in 0..<(repeatRows * repeatColumns) {
            let index = place * planes + plane
            largest = max(largest, index < levels.count ? levels[index] : (levels.last ?? 0))
        }
        return largest + (deltaH.max() ?? 0) + (deltaV.max() ?? 0)
    }
}

/// Noise as a function of signal for one plane: variance = scale · signal + offset, on the scale
/// where black is 0 and white is 1.
public struct NoiseModel: Equatable, Sendable {
    public var scale: Double
    public var offset: Double

    public init(scale: Double, offset: Double) {
        self.scale = scale
        self.offset = offset
    }

    public func deviation(at signal: Double) -> Double { max(scale * max(signal, 0) + offset, 0).squareRoot() }
}

/// The details of the shot, from EXIF.
public struct CaptureDetails: Equatable, Sendable {
    public var iso: Double?
    public var exposureTime: Double?
    public var fNumber: Double?
    public var focalLength: Double?
    public var focalLength35mm: Double?
    public var lensMake: String?
    public var lensModel: String?
    /// Shortest and longest focal length, and their apertures (LensInfo).
    public var lensInfo: [Double] = []
    public var dateTimeOriginal: String?

    public init() {}
}

/// The profile the file carries (in its first directory), reported for the stages after stage 1:
/// its name and tables. The matrices are in `RawNegative.color`.
public struct EmbeddedProfile: Equatable, Sendable {
    public var name: String?
    public var copyright: String?
    /// 0 allow copying, 1 embed if used, 2 never embed, 3 no restrictions.
    public var embedPolicy = 0
    public var calibrationSignature = ""
    /// Hue, saturation and value divisions of the hue/saturation map; its data for each
    /// calibration illuminant (hue shift in degrees, saturation scale, value scale per node).
    public var hueSatMapDims: [Int] = []
    public var hueSatMaps: [[Float]] = []
    /// 0 linear, 1 sRGB-encoded value axis.
    public var hueSatMapEncoding = 0
    public var lookTableDims: [Int] = []
    public var lookTable: [Float] = []
    public var lookTableEncoding = 0
    /// Input and output pairs, 0…1.
    public var toneCurve: [Float] = []
    /// EV added to BaselineExposure when rendering with this profile.
    public var baselineExposureOffset = 0.0
    /// 0 auto, 1 none.
    public var defaultBlackRender = 0
    /// ProRAW's local tone map: spatially varying gain tables (ProfileGainTableMap2, else the older
    /// ProfileGainTableMap). Stage 1 applies it.
    public var gainTableMap: GainTableMap?
    /// The RGBTables tag's bytes, for the creative profile stage to read as it reads a preset's.
    public var rgbTables: Data?
    /// ProfileDynamicRange's bytes: version, dynamic range (0 standard, 1 high), hint maximum.
    public var dynamicRange: Data?
    public var groupName: String?

    public init() {}
}

/// A grid of gain tables over the image (ProfileGainTableMap): at each point, the table input is a
/// weighted mix of R, G, B, min and max, and the gain looked up multiplies the colour.
public struct GainTableMap: Equatable, Sendable {
    public var pointsV: Int
    public var pointsH: Int
    public var spacingV: Double
    public var spacingH: Double
    public var originV: Double
    public var originH: Double
    /// Entries per table.
    public var pointsN: Int
    public var inputWeights: [Float]
    public var gamma: Float = 1
    /// Every table's gains, row after row of tables.
    public var gains: [Float]
}

/// How a raw picture's samples are laid out and compressed in the file.
struct RawStorage: Sendable {
    var compression = 1
    var bitsPerSample: [Int] = [16]
    /// 1 unsigned integer, 3 floating point.
    var sampleFormat = 1
    var predictor = 1
    /// 1 interleaved planes, 2 separate planes.
    var planarConfiguration = 1
    var pieceWidth = 0
    var pieceHeight = 0
    var offsets: [Int] = []
    var counts: [Int] = []
    var tiled = false
    var bigEndian = false
    var jpegTables: Data?
    var subTileBlockRows = 1
    var subTileBlockColumns = 1
    var rowInterleave = 1
    var columnInterleave = 1
    /// DNG files before 1.1 store a 16-bit lossless JPEG's difference of −32768 with 16 more bits.
    var losslessJPEG16BitQuirk = false
}

extension RawNegative {
    /// A camera unpacker supplies the active area in sensor order, with the original CFA
    /// and one XYZ-to-camera calibration under daylight. The shared developer does the rest.
    package init(
        sensorWidth width: Int, height: Int, orientation: Int, bayer: [Int]?, black: [Double],
        white: Double, gains: [Double], xyzToCamera: [Double]
    ) throws {
        let cfa = bayer.map { ColorFilterArray(rows: 2, columns: 2, colors: $0) }
        guard (16...65535).contains(width), (16...65535).contains(height), (1...8).contains(orientation),
            cfa?.isBayer != false, white > 0, white <= 65535, black.count == (bayer == nil ? 3 : 4), black.allSatisfy({ $0 >= 0 && $0 < white }),
            gains.count == 3, gains.allSatisfy({ $0.isFinite && $0 > 0 }), let minimum = gains.min(),
            xyzToCamera.count == 9, xyzToCamera.allSatisfy(\.isFinite),
            let matrix = RawMatrix(rows: 3, values: xyzToCamera), matrix.inverted() != nil
        else { throw Failure.unsupported("incomplete camera calibration") }
        self.width = width
        self.height = height
        self.orientation = orientation
        self.cfa = cfa
        if bayer == nil {
            isXTrans = true
            planes = 3
        } else {
            self.black.repeatRows = 2
            self.black.repeatColumns = 2
        }
        self.black.levels = black
        whiteLevels = Array(repeating: white, count: planes)
        activeArea = RawRect(x: 0, y: 0, width: width, height: height)
        defaultCrop = (0, 0, Double(width), Double(height))
        asShotNeutral = gains.map { minimum / $0 }
        let daylight = CameraColorProfile.Calibration(
            illuminant: CalibrationIlluminant(code: 21), colorMatrix: CameraColorProfile.normalizedColorMatrix(matrix))
        color = CameraColorProfile(planes: 3, calibrations: [daylight])
    }
}

// MARK: - Reading a DNG

extension RawNegative {
    /// Reads a DNG's description of its raw picture (none of its samples yet).
    public init(dng data: Data) throws {
        let file: TIFFFile
        do { file = try TIFFFile(bytes: [UInt8](data)) } catch { throw Failure.notRaw }
        try self.init(file: file)
    }

    init(file: TIFFFile) throws {
        let directories: [TIFFDirectory]
        do { directories = try file.allDirectories() } catch { throw Failure.damaged("its directories can't be read") }
        guard let first = directories.first else { throw Failure.notRaw }
        func one(_ directory: TIFFDirectory, _ tag: Int) -> Int? { directory[tag].flatMap { try? file.integer($0, 0) } }

        // The raw picture: the main image (NewSubfileType 0) whose samples are a mosaic or linear raw.
        let raws = directories.filter { directory in
            let kind = one(directory, TIFFTag.newSubfileType) ?? 0
            let photometric = one(directory, TIFFTag.photometric) ?? 0
            return kind == 0 && (photometric == 32803 || photometric == 34892)
        }
        guard let raw = raws.first ?? directories.first(where: { (one($0, TIFFTag.photometric) ?? 0) == 32803 }) else {
            throw Failure.unsupported("it has no raw picture")
        }
        let exif = try? file.exif(of: first)

        /// A tag from the raw directory, else the first, else EXIF.
        func entry(_ tag: Int) -> TIFFEntry? { raw[tag] ?? first[tag] ?? exif?[tag] }
        func number(_ tag: Int) -> Double? { entry(tag).flatMap { try? file.number($0, 0) } }
        func numbers(_ tag: Int) -> [Double]? { entry(tag).flatMap { try? file.numbers($0) } }
        func integers(_ tag: Int) -> [Int]? { entry(tag).flatMap { try? file.integers($0) } }
        func text(_ tag: Int) -> String? { entry(tag).map { file.string($0) } }
        /// Only from the raw directory: what describes one picture's samples.
        func rawInteger(_ tag: Int) -> Int? { one(raw, tag) }
        func rawIntegers(_ tag: Int) -> [Int]? { raw[tag].flatMap { try? file.integers($0) } }
        func rawNumbers(_ tag: Int) -> [Double]? { raw[tag].flatMap { try? file.numbers($0) } }

        make = text(TIFFTag.make) ?? ""
        model = text(TIFFTag.model) ?? ""
        uniqueCameraModel = text(TIFFTag.uniqueCameraModel) ?? ""
        software = text(TIFFTag.software) ?? ""
        dngVersion = first[TIFFTag.dngVersion].flatMap { try? file.integers($0) } ?? []
        guard !dngVersion.isEmpty else { throw Failure.notRaw }

        // The stored picture.
        guard let width = rawInteger(TIFFTag.imageWidth), let height = rawInteger(TIFFTag.imageLength), width > 0, height > 0,
            width <= 65535, height <= 65535
        else { throw Failure.damaged("its raw picture has no usable size") }
        self.width = width
        self.height = height
        planes = rawInteger(TIFFTag.samplesPerPixel) ?? 1
        guard (1...4).contains(planes) else { throw Failure.unsupported("its raw picture has \(planes) samples a pixel") }
        let photometric = rawInteger(TIFFTag.photometric) ?? 0

        storage.compression = rawInteger(TIFFTag.compression) ?? 1
        storage.bitsPerSample = rawIntegers(TIFFTag.bitsPerSample) ?? [1]
        if storage.bitsPerSample.count < planes { storage.bitsPerSample += [Int](repeating: storage.bitsPerSample.last ?? 16, count: planes - storage.bitsPerSample.count) }
        storage.sampleFormat = rawInteger(TIFFTag.sampleFormat) ?? 1
        storage.predictor = rawInteger(TIFFTag.predictor) ?? 1
        storage.planarConfiguration = rawInteger(TIFFTag.planarConfiguration) ?? 1
        storage.bigEndian = file.bigEndian
        storage.jpegTables = raw[TIFFTag.jpegTables].map { Data(file.data($0)) }
        if let block = rawIntegers(TIFFTag.subTileBlockSize), block.count == 2, block[0] > 0, block[1] > 0 {
            storage.subTileBlockRows = block[0]
            storage.subTileBlockColumns = block[1]
        }
        storage.rowInterleave = max(1, rawInteger(TIFFTag.rowInterleaveFactor) ?? 1)
        storage.columnInterleave = max(1, rawInteger(TIFFTag.columnInterleaveFactor) ?? 1)
        storage.losslessJPEG16BitQuirk = dngVersion.count == 4 && (dngVersion[0] < 1 || (dngVersion[0] == 1 && dngVersion[1] < 1))
        if let offsets = rawIntegers(TIFFTag.tileOffsets), let counts = rawIntegers(TIFFTag.tileByteCounts) {
            storage.tiled = true
            storage.pieceWidth = rawInteger(TIFFTag.tileWidth) ?? 0
            storage.pieceHeight = rawInteger(TIFFTag.tileLength) ?? 0
            storage.offsets = offsets
            storage.counts = counts
        } else if let offsets = rawIntegers(TIFFTag.stripOffsets), let counts = rawIntegers(TIFFTag.stripByteCounts) {
            storage.pieceWidth = width
            storage.pieceHeight = min(height, max(1, rawInteger(TIFFTag.rowsPerStrip) ?? height))
            storage.offsets = offsets
            storage.counts = counts
        }
        guard storage.pieceWidth > 0, storage.pieceHeight > 0, storage.offsets.count == storage.counts.count, !storage.offsets.isEmpty else {
            throw Failure.damaged("its raw picture is not laid out in strips or tiles")
        }
        let across = (width + storage.pieceWidth - 1) / storage.pieceWidth
        let down = (height + storage.pieceHeight - 1) / storage.pieceHeight
        let pieces = across * down * (storage.planarConfiguration == 2 ? planes : 1)
        guard storage.offsets.count >= pieces else { throw Failure.damaged("its raw picture has too few pieces") }
        for (offset, count) in zip(storage.offsets, storage.counts) where offset < 0 || count < 0 || offset + count > file.bytes.count {
            throw Failure.damaged("part of its raw picture lies outside the file")
        }

        switch photometric {
        case 32803:
            guard planes == 1 else { throw Failure.unsupported("its mosaic has \(planes) samples a pixel") }
            let dims = rawIntegers(TIFFTag.cfaRepeatPatternDim) ?? [2, 2]
            guard dims.count == 2, (1...16).contains(dims[0]), (1...16).contains(dims[1]) else { throw Failure.damaged("its colour filter pattern has no size") }
            let pattern = rawIntegers(TIFFTag.cfaPattern) ?? [0, 1, 1, 2]
            guard pattern.count == dims[0] * dims[1] else { throw Failure.damaged("its colour filter pattern has the wrong size") }
            let planeColors = integers(TIFFTag.cfaPlaneColor) ?? [0, 1, 2]
            let colors = try pattern.map { value -> Int in
                guard let plane = planeColors.firstIndex(of: value) else { throw Failure.damaged("its colour filter pattern names a colour it has no plane for") }
                return plane
            }
            guard (rawInteger(TIFFTag.cfaLayout) ?? 1) == 1 else { throw Failure.unsupported("its colour filters are not on a square grid") }
            cfa = ColorFilterArray(rows: dims[0], columns: dims[1], colors: colors)
        case 34892:
            break
        default:
            throw Failure.unsupported("its raw picture is neither a mosaic nor linear raw")
        }

        // What the numbers mean.
        let bits = storage.bitsPerSample[0]
        let floating = storage.sampleFormat == 3
        linearizationTable = (rawIntegers(TIFFTag.linearizationTable) ?? []).map { UInt16(clamping: $0) }
        let repeatDims = rawIntegers(TIFFTag.blackLevelRepeatDim) ?? [1, 1]
        if repeatDims.count == 2, repeatDims[0] > 0, repeatDims[1] > 0 {
            black.repeatRows = repeatDims[0]
            black.repeatColumns = repeatDims[1]
        }
        let blackCount = black.repeatRows * black.repeatColumns * planes
        var levels = rawNumbers(TIFFTag.blackLevel) ?? [0]
        if levels.count < blackCount { levels += [Double](repeating: levels.last ?? 0, count: blackCount - levels.count) }
        black.levels = Array(levels.prefix(blackCount))
        let defaultWhite = floating ? 1.0 : Double((1 << min(bits, 32)) - 1)
        var whites = rawNumbers(TIFFTag.whiteLevel) ?? [defaultWhite]
        if whites.count < planes { whites += [Double](repeating: whites.last ?? defaultWhite, count: planes - whites.count) }
        whiteLevels = Array(whites.prefix(planes))

        // Areas.
        if let area = rawIntegers(TIFFTag.activeArea), area.count == 4, area[2] > area[0], area[3] > area[1], area[2] <= height, area[3] <= width {
            activeArea = RawRect(x: area[1], y: area[0], width: area[3] - area[1], height: area[2] - area[0])
        } else {
            activeArea = RawRect(x: 0, y: 0, width: width, height: height)
        }
        black.deltaH = Array((rawNumbers(TIFFTag.blackLevelDeltaH) ?? []).prefix(activeArea.width))
        black.deltaV = Array((rawNumbers(TIFFTag.blackLevelDeltaV) ?? []).prefix(activeArea.height))
        if let masked = rawIntegers(TIFFTag.maskedAreas), masked.count % 4 == 0 {
            maskedAreas = stride(from: 0, to: masked.count, by: 4).map { RawRect(x: masked[$0 + 1], y: masked[$0], width: masked[$0 + 3] - masked[$0 + 1], height: masked[$0 + 2] - masked[$0]) }
        }
        let origin = rawNumbers(TIFFTag.defaultCropOrigin) ?? [0, 0]
        let size = rawNumbers(TIFFTag.defaultCropSize) ?? [Double(activeArea.width), Double(activeArea.height)]
        if origin.count == 2, size.count == 2, size[0] > 0, size[1] > 0 {
            defaultCrop = (origin[0], origin[1], size[0], size[1])
        } else {
            defaultCrop = (0, 0, Double(activeArea.width), Double(activeArea.height))
        }
        // A crop past the active area is pulled in, as the SDK does.
        defaultCrop.x = min(max(defaultCrop.x, 0), Double(activeArea.width) - 1)
        defaultCrop.y = min(max(defaultCrop.y, 0), Double(activeArea.height) - 1)
        defaultCrop.width = min(defaultCrop.width, Double(activeArea.width) - defaultCrop.x)
        defaultCrop.height = min(defaultCrop.height, Double(activeArea.height) - defaultCrop.y)
        if let scale = rawNumbers(TIFFTag.defaultScale), scale.count == 2, scale[0] > 0, scale[1] > 0 { defaultScale = (scale[0], scale[1]) }
        bestQualityScale = max(1, rawNumbers(TIFFTag.bestQualityScale)?.first ?? 1)
        if let crop = rawNumbers(TIFFTag.defaultUserCrop), crop.count == 4, crop[2] > crop[0], crop[3] > crop[1] {
            defaultUserCrop = (crop[0], crop[1], crop[2], crop[3])
        }
        orientation = one(first, TIFFTag.orientation) ?? rawInteger(TIFFTag.orientation) ?? 1
        if !(1...8).contains(orientation) { orientation = 1 }

        // Colour.
        let colorPlanes = cfa.map { Set($0.colors).count } ?? planes
        if colorPlanes > 1 { color = try RawNegative.readColor(file: file, first: first, raw: raw, planes: colorPlanes) }
        asShotNeutral = numbers(TIFFTag.asShotNeutral).flatMap { $0.count == colorPlanes && $0.allSatisfy { $0 > 0 } ? $0 : nil }
        if let xy = numbers(TIFFTag.asShotWhiteXY), xy.count == 2, xy[0] > 0, xy[1] > 0 { asShotWhite = Chromaticity(x: xy[0], y: xy[1]) }
        bayerGreenSplit = number(TIFFTag.bayerGreenSplit) ?? 0

        // Exposure, noise and detail.
        baselineExposure = number(TIFFTag.baselineExposure) ?? 0
        shadowScale = number(TIFFTag.shadowScale) ?? 1
        baselineNoise = number(TIFFTag.baselineNoise) ?? 1
        baselineSharpness = number(TIFFTag.baselineSharpness) ?? 1
        linearResponseLimit = number(TIFFTag.linearResponseLimit) ?? 1
        chromaBlurRadius = number(TIFFTag.chromaBlurRadius)
        antiAliasStrength = number(TIFFTag.antiAliasStrength) ?? 1
        if let noise = numbers(TIFFTag.noiseProfile), noise.count >= 2, noise.count % 2 == 0 {
            noiseProfile = stride(from: 0, to: noise.count, by: 2).map { NoiseModel(scale: noise[$0], offset: noise[$0 + 1]) }
        }
        noiseReductionApplied = number(TIFFTag.noiseReductionApplied)

        // Opcode lists.
        opcodes1 = try raw[TIFFTag.opcodeList1].map { try RawOpcode.list(Array(file.data($0))) } ?? []
        opcodes2 = try raw[TIFFTag.opcodeList2].map { try RawOpcode.list(Array(file.data($0))) } ?? []
        opcodes3 = try raw[TIFFTag.opcodeList3].map { try RawOpcode.list(Array(file.data($0))) } ?? []
        // A correction the file requires that this reader doesn't know, or can't read, would leave
        // the picture wrong: such a file is refused (as the DNG SDK refuses it), not developed without.
        if let unknown = (opcodes1 + opcodes2 + opcodes3).first(where: { !$0.optional && $0.operation == .unknown }) {
            throw Failure.unsupported("a correction this developer doesn't know (opcode \(unknown.id))")
        }

        // The embedded profile.
        profile = RawNegative.readProfile(file: file, first: first, raw: raw)

        // The capture.
        capture.iso = number(TIFFTag.iso) ?? number(34867)
        capture.exposureTime = number(TIFFTag.exposureTime)
        capture.fNumber = number(TIFFTag.fNumber)
        capture.focalLength = number(TIFFTag.focalLength)
        capture.focalLength35mm = number(TIFFTag.focalLength35mm)
        capture.lensMake = text(TIFFTag.lensMake)
        capture.lensModel = text(TIFFTag.lensModel)
        capture.lensInfo = numbers(TIFFTag.lensInfo) ?? []
        capture.dateTimeOriginal = text(TIFFTag.dateTimeOriginal)
    }

    /// The camera's colour, from the profile in the first directory.
    static func readColor(file: TIFFFile, first: TIFFDirectory, raw: TIFFDirectory, planes: Int) throws -> CameraColorProfile? {
        func numbers(_ tag: Int) -> [Double]? { (first[tag] ?? raw[tag]).flatMap { try? file.numbers($0) } }
        func integer(_ tag: Int) -> Int? { (first[tag] ?? raw[tag]).flatMap { try? file.integer($0, 0) } }
        func text(_ tag: Int) -> String { (first[tag] ?? raw[tag]).map { file.string($0) } ?? "" }
        func illuminantData(_ tag: Int) -> Chromaticity? {
            // Only the chromaticity form (type 0) is read; a spectrum falls back to D50.
            guard let entry = first[tag] ?? raw[tag], entry.count >= 18 else { return nil }
            let bytes = Array(file.data(entry))
            func u16(_ at: Int) -> Int { file.bigEndian ? Int(bytes[at]) << 8 | Int(bytes[at + 1]) : Int(bytes[at + 1]) << 8 | Int(bytes[at]) }
            func u32(_ at: Int) -> Int {
                let b = bytes[at..<(at + 4)].map(Int.init)
                return file.bigEndian ? b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3] : b[3] << 24 | b[2] << 16 | b[1] << 8 | b[0]
            }
            guard u16(0) == 0 else { return nil }
            let x = Double(u32(2)) / Double(max(u32(6), 1)), y = Double(u32(10)) / Double(max(u32(14), 1))
            guard x > 0, x < 1, y > 0, y < 1 else { return nil }
            return Chromaticity(x: x, y: y)
        }
        let profileSignature = text(TIFFTag.profileCalibrationSignature)
        let cameraSignature = text(TIFFTag.cameraCalibrationSignature)
        let calibrationApplies = profileSignature == cameraSignature
        let sets: [(matrix: Int, reduction: Int, calibration: Int, illuminant: Int, data: Int)] = [
            (TIFFTag.colorMatrix1, TIFFTag.reductionMatrix1, TIFFTag.cameraCalibration1, TIFFTag.calibrationIlluminant1, TIFFTag.illuminantData1),
            (TIFFTag.colorMatrix2, TIFFTag.reductionMatrix2, TIFFTag.cameraCalibration2, TIFFTag.calibrationIlluminant2, TIFFTag.illuminantData2),
            (TIFFTag.colorMatrix3, TIFFTag.reductionMatrix3, TIFFTag.cameraCalibration3, TIFFTag.calibrationIlluminant3, TIFFTag.illuminantData3),
        ]
        var calibrations: [CameraColorProfile.Calibration] = []
        for set in sets {
            guard let values = numbers(set.matrix), values.count == planes * 3, let matrix = RawMatrix(rows: planes, values: values) else { break }
            let code = integer(set.illuminant) ?? 0
            let illuminant = CalibrationIlluminant(code: code, data: code == 255 ? illuminantData(set.data) : nil)
            let reduction = numbers(set.reduction).flatMap { $0.count == 3 * planes ? RawMatrix(rows: 3, values: $0)?.rounded(10000) : nil }
            let calibration = calibrationApplies ? numbers(set.calibration).flatMap { $0.count == planes * planes ? RawMatrix(rows: planes, values: $0) : nil } : nil
            calibrations.append(
                CameraColorProfile.Calibration(
                    illuminant: illuminant, colorMatrix: CameraColorProfile.normalizedColorMatrix(matrix), reductionMatrix: reduction,
                    cameraCalibration: calibration))
        }
        guard !calibrations.isEmpty else { return nil }
        let analog = numbers(TIFFTag.analogBalance).flatMap { $0.count == planes && $0.allSatisfy { $0 > 0 } ? $0 : nil }
        return CameraColorProfile(planes: planes, calibrations: calibrations, analogBalance: analog)
    }

    static func readProfile(file: TIFFFile, first: TIFFDirectory, raw: TIFFDirectory) -> EmbeddedProfile {
        var profile = EmbeddedProfile()
        func entry(_ tag: Int) -> TIFFEntry? { first[tag] ?? raw[tag] }
        func integers(_ tag: Int) -> [Int]? { entry(tag).flatMap { try? file.integers($0) } }
        func floats(_ tag: Int) -> [Float]? { entry(tag).flatMap { try? file.numbers($0).map { Float($0) } } }
        profile.name = entry(TIFFTag.profileName).map { file.string($0) }
        profile.copyright = entry(TIFFTag.profileCopyright).map { file.string($0) }
        profile.embedPolicy = integers(TIFFTag.profileEmbedPolicy)?.first ?? 0
        profile.calibrationSignature = entry(TIFFTag.profileCalibrationSignature).map { file.string($0) } ?? ""
        if let dims = integers(TIFFTag.profileHueSatMapDims), dims.count >= 2 {
            let full = dims.count == 3 ? dims : dims + [1]
            profile.hueSatMapDims = full
            let count = full.reduce(1, *) * 3
            profile.hueSatMaps = [TIFFTag.profileHueSatMapData1, TIFFTag.profileHueSatMapData2, TIFFTag.profileHueSatMapData3].compactMap { tag in
                floats(tag).flatMap { $0.count == count ? $0 : nil }
            }
        }
        profile.hueSatMapEncoding = integers(TIFFTag.profileHueSatMapEncoding)?.first ?? 0
        if let dims = integers(TIFFTag.profileLookTableDims), dims.count == 3, let data = floats(TIFFTag.profileLookTableData), data.count == dims.reduce(1, *) * 3 {
            profile.lookTableDims = dims
            profile.lookTable = data
        }
        profile.lookTableEncoding = integers(TIFFTag.profileLookTableEncoding)?.first ?? 0
        if let curve = floats(TIFFTag.profileToneCurve), curve.count >= 4, curve.count % 2 == 0 { profile.toneCurve = curve }
        profile.baselineExposureOffset = entry(TIFFTag.baselineExposureOffset).flatMap { try? file.number($0, 0) } ?? 0
        profile.defaultBlackRender = integers(TIFFTag.defaultBlackRender)?.first ?? 0
        if let table = entry(TIFFTag.profileGainTableMap2).flatMap({ GainTableMap(version2: Array(file.data($0)), bigEndian: file.bigEndian) }) {
            profile.gainTableMap = table
        } else if let table = raw[TIFFTag.profileGainTableMap].flatMap({ GainTableMap(version1: Array(file.data($0)), bigEndian: file.bigEndian) }) {
            profile.gainTableMap = table
        } else if let table = first[TIFFTag.profileGainTableMap].flatMap({ GainTableMap(version1: Array(file.data($0)), bigEndian: file.bigEndian) }) {
            profile.gainTableMap = table
        }
        profile.rgbTables = entry(TIFFTag.rgbTables).map { Data(file.data($0)) }
        profile.dynamicRange = entry(TIFFTag.profileDynamicRange).map { Data(file.data($0)) }
        profile.groupName = entry(TIFFTag.profileGroupName).map { file.string($0) }
        return profile
    }
}

// MARK: - Byte streams inside tags

/// Reads numbers from a tag's bytes. Opcode lists are always big-endian; a gain table map
/// follows the file's byte order (as the DNG SDK reads it).
struct ByteReader {
    let bytes: [UInt8]
    let bigEndian: Bool
    var position = 0

    init(_ bytes: [UInt8], bigEndian: Bool = true) {
        self.bytes = bytes
        self.bigEndian = bigEndian
    }

    var remaining: Int { bytes.count - position }

    mutating func u32() throws -> Int {
        guard position + 4 <= bytes.count else { throw RawNegative.Failure.damaged("a list of corrections ends early") }
        defer { position += 4 }
        let b0 = Int(bytes[position]), b1 = Int(bytes[position + 1]), b2 = Int(bytes[position + 2]), b3 = Int(bytes[position + 3])
        return bigEndian ? b0 << 24 | b1 << 16 | b2 << 8 | b3 : b3 << 24 | b2 << 16 | b1 << 8 | b0
    }

    mutating func u16() throws -> Int {
        guard position + 2 <= bytes.count else { throw RawNegative.Failure.damaged("a list of corrections ends early") }
        defer { position += 2 }
        let b0 = Int(bytes[position]), b1 = Int(bytes[position + 1])
        return bigEndian ? b0 << 8 | b1 : b1 << 8 | b0
    }

    mutating func u8() throws -> Int {
        guard position < bytes.count else { throw RawNegative.Failure.damaged("a list of corrections ends early") }
        defer { position += 1 }
        return Int(bytes[position])
    }

    mutating func i32() throws -> Int { Int(Int32(truncatingIfNeeded: try u32())) }

    mutating func f32() throws -> Float { Float(bitPattern: UInt32(try u32())) }

    mutating func f64() throws -> Double {
        let first = UInt64(try u32()), second = UInt64(try u32())
        return Double(bitPattern: bigEndian ? first << 32 | second : second << 32 | first)
    }

    mutating func f16() throws -> Float { Float(Float16(bitPattern: UInt16(try u16()))) }
}

extension GainTableMap {
    /// The gain for a colour (linear ProPhoto, baseline exposure applied) at place (u, v) of the
    /// picture the map lies on, 0…1 across and down, as the DNG SDK takes it
    /// (RefBaselineProfileGainTableMap): the table input is the weighted R, G, B, min and max,
    /// clamped to 0…1 and raised to gamma, times the entries a table has; the four tables around the
    /// place are interpolated bilinearly, the edge ones held beyond the grid.
    public func gain(_ r: Float, _ g: Float, _ b: Float, u: Float, v: Float) -> Float {
        let w = inputWeights
        var weight = w[0] * r + w[1] * g + w[2] * b + w[3] * min(r, g, b) + w[4] * max(r, g, b)
        weight = min(max(weight, 0), 1)
        if gamma != 1 { weight = pow(weight, gamma) }
        let scaled = weight * Float(pointsN)
        let w0 = min(Int(scaled), pointsN - 1), w1 = min(w0 + 1, pointsN - 1)
        let wf = scaled - Float(w0)
        let xm = min(max((u - Float(originH)) / Float(spacingH), 0), Float(pointsH - 1))
        let ym = min(max((v - Float(originV)) / Float(spacingV), 0), Float(pointsV - 1))
        let x0 = Int(xm), x1 = min(x0 + 1, pointsH - 1), y0 = Int(ym), y1 = min(y0 + 1, pointsV - 1)
        let xf = xm - Float(x0), yf = ym - Float(y0)
        func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float { a + t * (b - a) }
        func table(_ y: Int, _ x: Int) -> Float {
            let first = (y * pointsH + x) * pointsN
            return lerp(gains[first + w0], gains[first + w1], wf)
        }
        return lerp(lerp(table(y0, x0), table(y0, x1), xf), lerp(table(y1, x0), table(y1, x1), xf), yf)
    }

    /// ProfileGainTableMap (DNG 1.6): 32-bit float gains. Nil when the tag is damaged.
    init?(version1 bytes: [UInt8], bigEndian: Bool) {
        self.init(bytes, bigEndian: bigEndian, version2: false)
    }

    /// ProfileGainTableMap2 (DNG 1.7): gains of 8 or 16 bits between a minimum and a maximum,
    /// or half or single floats; and a gamma on the table input. Nil when the tag is damaged.
    init?(version2 bytes: [UInt8], bigEndian: Bool) {
        self.init(bytes, bigEndian: bigEndian, version2: true)
    }

    /// The DNG SDK's limits (dng_sdk_limits.h): gains within 1/4096…4096, gamma within 1/8…8.
    private init?(_ bytes: [UInt8], bigEndian: Bool, version2: Bool) {
        var reader = ByteReader(bytes, bigEndian: bigEndian)
        guard let v = try? reader.u32(), let h = try? reader.u32(),
            var spacingV = try? reader.f64(), var spacingH = try? reader.f64(),
            var originV = try? reader.f64(), var originH = try? reader.f64(),
            let n = try? reader.u32(),
            let weights = try? (0..<5).map({ _ in try reader.f32() })
        else { return nil }
        var type = 3, gamma: Float = 1, low: Float = 1, high: Float = 1
        if version2 {
            guard let t = try? reader.u32(), let g = try? reader.f32(), let l = try? reader.f32(), let u = try? reader.f32(),
                (0...3).contains(t), g >= 0.125, g <= 8, l >= 1 / 4096, u <= 4096
            else { return nil }
            (type, gamma, low, high) = (t, g, l, u)
            if type <= 1 { guard high >= low else { return nil } }
        }
        if v == 1 { (spacingV, originV) = (1, 0) }
        if h == 1 { (spacingH, originH) = (1, 0) }
        let size = [1, 2, 2, 4][type]
        // Each count is bounded before multiplying, so a damaged header can't overflow.
        guard (1...65_536).contains(v), (1...65_536).contains(h), (1...65_536).contains(n),
            spacingV > 0, spacingH > 0, spacingV.isFinite, spacingH.isFinite, originV.isFinite, originH.isFinite,
            weights.allSatisfy(\.isFinite)
        else { return nil }
        let (count, overflow) = v.multipliedReportingOverflow(by: h * n)
        guard !overflow, count <= 1 << 26, reader.remaining >= count * size else { return nil }
        var gains = [Float](repeating: 1, count: count)
        let scale = high - low
        for index in 0..<count {
            switch type {
            case 0: gains[index] = low + Float((try? reader.u8()) ?? 0) / 255 * scale
            case 1: gains[index] = low + Float((try? reader.u16()) ?? 0) / 65535 * scale
            case 2: gains[index] = (try? reader.f16()) ?? 1
            default: gains[index] = (try? reader.f32()) ?? 1
            }
        }
        self.init(
            pointsV: v, pointsH: h, spacingV: spacingV, spacingH: spacingH, originV: originV, originH: originH,
            pointsN: n, inputWeights: weights, gamma: gamma, gains: gains)
    }
}

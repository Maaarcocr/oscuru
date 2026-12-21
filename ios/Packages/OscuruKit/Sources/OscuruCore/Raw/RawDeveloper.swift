import Dispatch
import Foundation

/// What stage 1 tells the stages after it about a raw file.
public struct RawFacts: Equatable, Sendable {
    /// The developed image's size, upright, at scale 1.
    public var width: Int
    public var height: Int
    /// The file's orientation (TIFF's 1…8), already applied to the developed image.
    public var orientation: Int
    /// The shot's white as the file gives it, and as Camera Raw's temperature and tint.
    public var asShotWhite: Chromaticity
    public var asShotTemperature: WhiteTemperature
    /// The file's BaselineExposure (EV), already applied: a neutral at the sensor's clip point is
    /// 2^baselineExposure in the developed image.
    public var baselineExposure: Double
    /// The file's own lens distortion in the upright developed image, for the geometry stage to
    /// compose into its one resampling when lens corrections are on; nil when it has none.
    public var lens: RenderPlan.WarpRectilinear?
    /// The sensor's noise, as the file gives it (variance against signal, 0…1 at the sensor's clip).
    public var noise: [NoiseModel]
    /// The file's own profile: its tables, tone curve and DefaultBlackRender reported, not applied;
    /// its gain table map applied.
    public var profile: EmbeddedProfile
    /// The file's ShadowScale (1 normally), for the stage that renders black; not applied here.
    public var shadowScale: Double
    public var capture: CaptureDetails
    public var make: String
    public var model: String
    public var isMosaic: Bool
    var unlistedDNG = false
    var cameraColor: RawColor? = nil
    var measuredCapture: CameraResponse.Capture?
    var framing: Crop?

    /// A file named "Embedded" can still belong to a measured camera or carry its own look.
    var usesMatrixTone: Bool {
        guard unlistedDNG, isMosaic, make.lowercased() != "apple" else { return false }
        var metadata = profile
        if metadata.name == "Embedded" { metadata.name = nil }
        return metadata == EmbeddedProfile()
    }

    /// Where a RAW edit starts. These are ordinary develop values, so setting a control to
    /// zero really disables it. The capture, stored samples and frame merge are untouched.
    public var photoDefaults: PhotoDefaults {
        var defaults = PhotoDefaults(temperature: asShotTemperature.kelvin, tint: asShotTemperature.tint, framing: framing)
        // Measured on fresh Lightroom imports. Small phone sensors need colour smoothing
        // even at base ISO. Luminance smoothing and edge protection rise with sensitivity.
        let phone = make.lowercased() == "apple" || make.lowercased() == "google"
        defaults.sharpening = phone ? 50 : 40
        defaults.colorNoiseReduction = 25
        if phone {
            defaults.sharpenRadius = 1.4
            if isMosaic {
                let iso = capture.iso ?? 0
                defaults.sharpenEdgeMasking = iso >= 200 ? 50 : iso >= 100 ? 40 : 0
                defaults.noiseReduction = iso >= 800 ? 25 : iso >= 400 ? 20 : 10
            }
        }
        return defaults
    }
}

/// Stage 1 of docs/pipeline.md, as the CPU reference: a raw file developed to scene-linear ProPhoto
/// (ROMM, D50), unclipped, upright and cropped to the file's own crop, with Y = 1 a neutral at the
/// sensor's clip point before the file's baseline exposure. Slow and exact; the GPU developer is
/// checked against it.
///
/// The steps, in order: the stored samples (opcode list 1 applied), linearized (linearization
/// table, black, white) with every photosite that reached the sensor's clip marked; opcode list 2;
/// white balance; highlight reconstruction (`Highlights`); demosaic; noise reduction
/// (`NoiseReduction`); opcode list 3 (the lens's vignetting and colour shading, and its warp as
/// `LensCorrection` splits it); camera colours to ProPhoto with calibration; baseline exposure; the
/// profile's gain table map; the crop; the orientation.
public final class RawDeveloper: Sendable {
    public let negative: RawNegative
    public let facts: RawFacts
    package let color: RawColor
    /// The stored picture (opcode list 1 applied): decoded with the developer, and decoded again
    /// when something needs it after `letGoOfPicture()`.
    private let picture: Picture
    /// For each Bayer position, (y % 2) · 2 + x % 2, or each plane: the linear value from which a
    /// photosite counts as clipped (`Highlights.clipLevels`).
    package let clipLevels: [Float]
    /// The sensor's noise per colour, in linear raw units (`NoiseReduction.estimate`).
    package let noise: NoiseReduction.Model
    private let medianGreen: Float?
    /// The file's crop, in pixels of the active area.
    package let crop: RawRect
    /// The file's own lens warp, split between this stage and the geometry stage; nil when it has
    /// none.
    package let lens: LensCorrection?
    /// List 3 with camera calibration applied once. The negative retains the file's coefficients.
    package let lensOpcodes: [RawOpcode]

    public convenience init(data: Data, codecs: RawCodecs = RawCodecs()) throws {
        try self.init(file: RawFile(data: data), codecs: codecs)
    }

    public convenience init(file: RawFile, codecs: RawCodecs = RawCodecs()) throws {
        try self.init(file: file, layout: RawDeveloper.layout(file.negative), codecs: codecs)
    }

    /// Decodes the file whose `layout` this is. `keepingSensor`: for a developer whose sensor a
    /// graphics processor takes next (`halfSensor`), the survey's pass over the picture makes that
    /// too and keeps it until it is taken, so the picture is read once.
    package init(file: RawFile, layout: Layout, codecs: RawCodecs = RawCodecs(), keepingSensor: Bool = false) throws {
        let n = file.negative
        negative = n
        color = layout.color
        crop = layout.crop
        lens = layout.lens
        facts = layout.facts
        lensOpcodes = n.lensOpcodes
        let started = DispatchTime.now().uptimeNanoseconds
        let stored = try file.stored(codecs: codecs)
        picture = Picture(file: file, codecs: codecs, stored: stored)
        let decoded = DispatchTime.now().uptimeNanoseconds
        let survey = RawDeveloper.survey(n, stored, keepingSensor: keepingSensor)
        (clipLevels, noise, medianGreen) = (survey.clipLevels, survey.noise, survey.medianGreen)
        surveyed = Surveyed(survey.sensor)
        reading = (decode: (decoded - started) / 1_000_000, survey: (DispatchTime.now().uptimeNanoseconds - decoded) / 1_000_000)
    }

    /// How long decoding the picture and surveying it took, in milliseconds (for traces).
    package let reading: (decode: UInt64, survey: UInt64)

    /// Lets go of the stored picture, for when a graphics processor holds what it needs of it: the
    /// next use on the processor decodes it again.
    package func letGoOfPicture() {
        picture.letGo()
        _ = surveyed.take()
    }

    /// The sensor as `halfSensor` hands it out, made by the survey's pass (`init`'s
    /// `keepingSensor`): half floats a sample over the active area, and the samples that reached
    /// their clip level, a bit each.
    package struct HalfSensor: Sendable {
        var halves: [UInt16]
        var clipped: [UInt32]
        var any: Bool
    }

    /// The survey's sensor, until it is taken.
    private let surveyed: Surveyed

    private final class Surveyed: @unchecked Sendable {
        private let lock = NSLock()
        private var sensor: HalfSensor?

        init(_ sensor: HalfSensor?) { self.sensor = sensor }

        func take() -> HalfSensor? {
            lock.withLock {
                defer { sensor = nil }
                return sensor
            }
        }
    }

    /// A developer's stored picture: kept, or decoded again from the file.
    private final class Picture: @unchecked Sendable {
        let file: RawFile
        let codecs: RawCodecs
        private let lock = NSLock()
        private var kept: StoredPicture?

        init(file: RawFile, codecs: RawCodecs, stored: StoredPicture) {
            self.file = file
            self.codecs = codecs
            kept = stored
        }

        func stored() throws -> StoredPicture {
            try lock.withLock {
                if let kept { return kept }
                let made = try file.stored(codecs: codecs)
                kept = made
                return made
            }
        }

        func letGo() { lock.withLock { kept = nil } }
    }

    /// Rows of the sensor worked on together: whole 32-sample words of a bit a sample, whole rows
    /// of the noise survey's blocks, and few enough to stay in a processor's cache through every
    /// step on them.
    static let piece = 32

    /// The sensor's clip levels (`Highlights.clipLevels`) and noise (`NoiseReduction.estimate`),
    /// found in one pass over its linearized samples, `piece` rows at a time, each piece
    /// linearized once (with the rows above and below that its blocks' neighbours take) and read
    /// by every step while it is in the processor's cache.
    ///
    /// `keepingSensor`: the same pass makes what `halfSensor` hands out, for a mosaic whose list 2
    /// changes each sample on its own. A three-plane picture's halves are as large as its stored
    /// picture (288 MB for a 48 MP one), so its sensor is made when it is asked for. Which samples
    /// reached their clip level can't be said before the levels are known, so each sample that
    /// reaches the lowest level there can be is kept as its place among the levels there can be
    /// (`ClipHistograms.possible`), and marked once they are.
    static func survey(_ n: RawNegative, _ picture: StoredPicture, keepingSensor: Bool = false)
        -> (clipLevels: [Float], noise: NoiseReduction.Model, medianGreen: Float?, sensor: HalfSensor?)
    {
        let w = n.activeArea.width, h = n.activeArea.height, planes = n.planes, bayer = n.cfa != nil
        let row = w * planes, positions = bayer ? 4 : planes
        var histograms = picture.isFloat ? nil : Highlights.ClipHistograms(positions: positions)
        var blocks = NoiseReduction.NoiseBlocks(width: w, height: h, planes: planes, cfa: n.cfa)
        let step = blocks.rowsPerBlockRow, margin = blocks.margin, last = blocks.blockRows
        let piece = RawDeveloper.piece, pieces = (h + piece - 1) / piece
        let list = n.opcodes2
        let keeps = keepingSensor && planes == 1 && list.allSatisfy(\.isPointwise)
        // The levels there can be, rising (a floating point picture's samples never clip, but an
        // infinite one counts as clipped).
        let ladder: [Float] = picture.isFloat ? [.infinity] : Highlights.ClipHistograms.possible
        let size = positions * Highlights.ClipHistograms.bins
        var counts = [Int](repeating: 0, count: histograms == nil ? 0 : pieces * size)
        var found = [[NoiseReduction.NoiseBlocks.Found]](repeating: [], count: pieces)
        var places = [[UInt8]](repeating: [], count: pieces)
        var halves = [UInt16](repeating: 0, count: keeps ? h * row : 0)
        func blockRows(in index: Int) -> Range<Int> { min(index * piece / step, last)..<min((index + 1) * piece / step, last) }
        let shape = blocks, counting = histograms != nil
        counts.withUnsafeMutableBufferPointer { counts in
            found.withUnsafeMutableBufferPointer { found in
                places.withUnsafeMutableBufferPointer { places in
                    halves.withUnsafeMutableBufferPointer { halves in
                        let (cp, fp, pp, hp) = (counts.baseAddress, found.baseAddress!, places.baseAddress!, halves.baseAddress)
                        Demosaic.each(pieces) { index in
                            let own = (index * piece)..<min((index + 1) * piece, h)
                            let rows = max(own.lowerBound - margin, 0)..<min(own.upperBound + margin, h)
                            let linear = UnsafeMutablePointer<Float>.allocate(capacity: rows.count * row)
                            defer { linear.deallocate() }
                            linearize(n, picture, rows: rows, into: linear, alone: true)
                            let first = linear + (own.lowerBound - rows.lowerBound) * row
                            if counting {
                                Highlights.ClipHistograms.count(first, rows: own, width: w, planes: planes, bayer: bayer, into: cp! + index * size)
                            }
                            let rowsOfBlocks = blockRows(in: index)
                            if !rowsOfBlocks.isEmpty { fp[index] = shape.found(rowsOfBlocks, samples: linear, rows: rows, alone: true) }
                            guard keeps else { return }
                            let lowest = ladder[0], count = own.count * row
                            var place: [UInt8] = []
                            var start = 0
                            while start < count {
                                let end = min(start + 16, count)
                                defer { start = end }
                                // Past sixteen samples at once while none reaches the lowest level.
                                if end - start == 16, !Highlights.ClipHistograms.reaches(lowest, first + start) { continue }
                                for i in start..<end {
                                    let v = first[i]
                                    guard v >= lowest else { continue }
                                    if place.isEmpty { place = [UInt8](repeating: 0, count: count) }
                                    // How many of the levels there can be it reaches.
                                    var k = v.isFinite ? min(Int((v - lowest) / Highlights.ClipHistograms.binWidth), ladder.count - 1) : ladder.count - 1
                                    while k + 1 < ladder.count, v >= ladder[k + 1] { k += 1 }
                                    while k > 0, v < ladder[k] { k -= 1 }
                                    place[i] = UInt8(k + 1)
                                }
                            }
                            pp[index] = place
                            if list.isEmpty {
                                halve(first, rows: own.count, width: w, planes: planes, channels: planes, into: hp! + own.lowerBound * row, alone: true)
                            } else {
                                var part = RawImage(
                                    width: w, height: own.count, planes: planes, samples: Array(UnsafeBufferPointer(start: first, count: count)),
                                    origin: (0, own.lowerBound))
                                apply(list, to: &part, bounds: (w, h), stage: 2, negative: n)
                                part.samples.withUnsafeBufferPointer { l in
                                    halve(l.baseAddress!, rows: own.count, width: w, planes: planes, channels: planes, into: hp! + own.lowerBound * row, alone: true)
                                }
                            }
                        }
                    }
                }
            }
        }
        for index in 0..<pieces {
            if counting { counts.withUnsafeBufferPointer { histograms!.add(counts: $0.baseAddress! + index * size) } }
            if !found[index].isEmpty { blocks.add(found[index], blockRows: blockRows(in: index)) }
        }
        let levels = histograms?.levels ?? [Float](repeating: .infinity, count: positions)
        var sensor: HalfSensor?
        if keeps {
            // A sample reached its position's level when it reaches as many levels as that one is among them.
            let needed = levels.map { level in UInt8(ladder.firstIndex(of: level)! + 1) }
            var bits = [UInt32](repeating: 0, count: (h * row + 31) / 32)
            var any = false
            for index in 0..<pieces where !places[index].isEmpty {
                let top = index * piece
                for (i, place) in places[index].enumerated() where place > 0 {
                    let y = top + i / row, x = i % row / planes
                    guard place >= needed[bayer ? (y & 1) * 2 + (x & 1) : i % planes] else { continue }
                    let sample = top * row + i
                    bits[sample >> 5] |= 1 << UInt32(sample & 31)
                    any = true
                }
            }
            sensor = HalfSensor(halves: halves, clipped: bits, any: any)
        }
        return (levels, NoiseReduction.model(blocks.points, profile: n.noiseProfile), blocks.medianGreen, sensor)
    }

    /// A calibration or black and white can reuse the ordinary colour development
    /// at this balance when only the last camera-to-ProPhoto matrix changes.
    /// Always start with the same primaries. Inverting another edit's matrix can
    /// amplify rounding in its stored half floats, especially at low saturation.
    package func recolouring(for settings: RenderPlan.RawDevelopment) throws -> (base: RenderPlan.RawDevelopment, matrix: [Float])? {
        var base = settings
        base.response = facts.measuredCapture?.resolve(settings.whiteBalance)
        base.redHue = 0
        base.redSaturation = 0
        base.greenHue = 0
        base.greenSaturation = 0
        base.blueHue = 0
        base.blueSaturation = 0
        guard base != settings else { return nil }
        let from = try values(base), to = try values(settings)
        guard from.balance == to.balance, from.knee == to.knee, from.greenBlend == to.greenBlend, from.warpIndex == to.warpIndex else { return nil }
        let source = RawMatrix(rows: 3, columns: 3, values: from.output.map(Double.init))
        guard let inverse = source.inverted() else { return nil }
        let m = RawMatrix(rows: 3, columns: 3, values: to.output.map(Double.init)) * inverse
        return (base, m.values.map(Float.init))
    }

    /// On a dark, noisy photo, averaging before reduction loses the fine levels that account
    /// for much of the correction. Keep them for large previews below a signal-to-noise ratio
    /// of eight in green. The decision belongs to the whole negative, including for tiles.
    /// A development at scale 1 shown at about half size (`RenderPlan.RawDevelopment.shownAtHalfSize`)
    /// works on 2 × 2 blocks, its pixels keeping their own detail, unless the photo is low light.
    package func noiseScale(_ k: Int, shownAtHalfSize: Bool = false) -> Int {
        if (k == 2 || k == 4) && isLowLight { return 1 }
        if k == 1 && shownAtHalfSize && !isLowLight { return 2 }
        return NoiseReduction.workingScale(k)
    }

    /// Whether green's signal-to-noise ratio is below eight (the signal is the mean in the median
    /// green bin of the sensor survey).
    package var isLowLight: Bool {
        guard let signal = medianGreen else { return false }
        return signal * signal < 64 * (noise.scale.y * signal + noise.offset.y)
    }

    /// `rgb` (interleaved) with each pixel replaced by the mean of its w × w block, the first block
    /// starting at `origin` (blocks at the edges over the pixels they have).
    static func blockMeans(_ rgb: [Float], width: Int, height: Int, scale w: Int, origin: (x: Int, y: Int)) -> [Float] {
        let blocks = NoiseReductionPicture(blocksOf: rgb, width: width, height: height, scale: w, origin: origin)
        var out = rgb
        let bw = blocks.width
        for y in 0..<height {
            for x in 0..<width {
                let b = ((y - origin.y) / w) * bw + (x - origin.x) / w
                let g = blocks.y[b] - (blocks.c1[b] + blocks.c2[b]) / 4
                let i = (y * width + x) * 3
                out[i] = blocks.c1[b] + g
                out[i + 1] = g
                out[i + 2] = blocks.c2[b] + g
            }
        }
        return out
    }

    /// Whether a development at 1/k (a style's tile: at most an eighth of the photo's size, made at
    /// working scale 4) that carries from the as-shot balance (`smallSettings`) carries the as-shot
    /// development's whole noise reduction, block by block, rather than reducing its own picture
    /// (docs/pipeline.md, stage 1): trying a style on a tile then only develops the picture.
    package func carriesReduction(_ k: Int) -> Bool { k >= 8 && k % 4 == 0 }

    /// The settings a development's noise reduction makes its coarse levels at, when not its own:
    /// a preview (k > 1, or shown at about half size) of a photo that isn't low light makes them
    /// once as the photo opens (the
    /// as-shot balance and the measured response chosen for it, with the development's other
    /// settings) and carries their correction to its own balance colour by colour
    /// (`NoiseReduction.Correction.carried`), so that trying other balances or black and white
    /// doesn't develop the whole picture twice (docs/pipeline.md, stage 1). nil: its own, as
    /// always when the reduction is made on the picture's own pixels (working scale 1), where it
    /// is part of the demosaic.
    package func smallSettings(_ settings: RenderPlan.RawDevelopment, k: Int) -> RenderPlan.RawDevelopment? {
        let response = facts.measuredCapture?.resolve(.asShot)
        guard noiseScale(k, shownAtHalfSize: settings.shownAtHalfSize) > 1 else { return nil }
        guard k > 1 || settings.shownAtHalfSize, !isLowLight, settings.whiteBalance != .asShot || settings.response != response else { return nil }
        var asShot = settings
        asShot.whiteBalance = .asShot
        // As the photo opens: with the measured response chosen for the as-shot balance
        // (RenderPlan), black and white too, which carries the colour photo's.
        asShot.response = facts.measuredCapture?.resolve(.asShot)
        return asShot
    }

    /// What a file's development is, known before its picture is decoded: whether it can be
    /// developed at all, its colours, crop, lens warp and facts.
    package struct Layout: Sendable {
        package let color: RawColor
        package let crop: RawRect
        package let lens: LensCorrection?
        package let facts: RawFacts
    }

    package static func layout(_ n: RawNegative) throws -> Layout {
        guard n.activeArea.width >= 16, n.activeArea.height >= 16 else { throw RawNegative.Failure.damaged("its picture is too small") }
        if let cfa = n.cfa, !cfa.isBayer { throw RawNegative.Failure.unsupported("its colour filters are not a Bayer pattern") }
        guard n.planes == 1 || n.planes == 3 else { throw RawNegative.Failure.unsupported("it has \(n.planes) samples a pixel") }
        guard n.cfa != nil || n.planes == 3 else { throw RawNegative.Failure.unsupported("it is monochrome") }
        let color = try RawColor(n)
        guard color.planes == 3 else { throw RawNegative.Failure.unsupported("its camera has \(color.planes) colours") }
        let crop = RawDeveloper.crop(n)
        let lens = n.opcodes3.lazy.compactMap(\.warp).first.flatMap {
            LensCorrection($0, bounds: (n.activeArea.width, n.activeArea.height), crop: crop, pixelAspect: n.defaultScale.h / n.defaultScale.v)
        }
        let quarter = [5, 6, 7, 8].contains(n.orientation)
        let identity = lens?.shared.isIdentity ?? true
        let facts = RawFacts(
            width: quarter ? crop.height : crop.width, height: quarter ? crop.width : crop.height, orientation: n.orientation,
            asShotWhite: color.asShotWhite, asShotTemperature: color.asShotTemperature, baselineExposure: n.baselineExposure,
            lens: identity ? nil : lens?.shared.upright(crop: crop, orientation: n.orientation),
            noise: n.noiseProfile, profile: n.profile, shadowScale: n.shadowScale, capture: n.capture, make: n.make, model: n.model,
            isMosaic: n.isMosaic, unlistedDNG: CameraResponse.unlistedDNG(n),
            cameraColor: color, measuredCapture: CameraResponse.Capture(n), framing: framing(n))
        return Layout(color: color, crop: crop, lens: lens, facts: facts)
    }

    /// Camera framing is relative to the recommended image, before orientation.
    /// Transform opposite corners into the upright unit square. Keep the
    /// whole image available for a later change of crop.
    static func framing(_ negative: RawNegative) -> Crop? {
        let c = negative.defaultUserCrop
        guard c.top >= 0, c.left >= 0, c.bottom <= 1, c.right <= 1,
              c.right - c.left >= Specs.minCropSize, c.bottom - c.top >= Specs.minCropSize,
              c != (0, 0, 1, 1) else { return nil }
        let o = LensCorrection.orientation(negative.orientation, width: 1, height: 1)
        func upright(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
            let dx = x - o.offset.x, dy = y - o.offset.y
            return (o.m[0] * dx + o.m[2] * dy, o.m[1] * dx + o.m[3] * dy)
        }
        let a = upright(c.left, c.top), b = upright(c.right, c.bottom)
        var frame = Crop()
        frame.x = min(a.x, b.x)
        frame.y = min(a.y, b.y)
        frame.width = abs(b.x - a.x)
        frame.height = abs(b.y - a.y)
        return frame
    }

    /// What one development's settings come to: the numbers the CPU reference and the GPU developer
    /// both work with, worked out here only.
    package struct Values: Sendable {
        package var transform: RawColor.Transform
        /// What each colour is multiplied by for the white balance: a neutral of the setting's white
        /// becomes equal in every channel.
        package var balance: [Float]
        /// The sensor's noise after the balance.
        package var noise: NoiseReduction.Model
        /// The demosaic's knee for that noise (`Demosaic.knee(for:)`).
        package var knee: Float
        /// How far to trust the neighbouring greens at red and blue sites.
        package var greenBlend: SIMD2<Float>
        /// Each colour's clip level before the balance: the lowest over its Bayer positions, or each
        /// plane's.
        package var levels: [Float]
        /// Balanced camera colours to ProPhoto with the baseline exposure, row-major 3 × 3.
        package var output: [Float]
        /// Where list 3's lens warp is, when the lens correction splits it (lens corrections on);
        /// nil otherwise.
        package var warpIndex: Int?
        package var reduction: NoiseReduction.Parameters
        /// `RenderPlan.RawDevelopment.shownAtHalfSize`.
        package var shownAtHalfSize = false
    }

    package func values(_ settings: RenderPlan.RawDevelopment) throws -> Values {
        let transform = try color.transform(settings)
        let n = negative
        let balance = transform.cameraWhite.map { Float(1 / $0) }
        let balanced = noise.balanced(SIMD3(balance[0], balance[1], balance[2]))
        let levels: [Float]
        if let cfa = n.cfa {
            levels = (0..<3).map { c in (0..<4).filter { cfa.color($0 & 1, $0 >> 1) == c }.map { clipLevels[$0] }.min() ?? .infinity }
        } else {
            levels = clipLevels
        }
        let exposure = pow(2, n.baselineExposure)
        var m = [Float](repeating: 0, count: 9)
        for r in 0..<3 { for c in 0..<3 { m[r * 3 + c] = Float(transform.cameraToProPhoto[r * 3 + c] * transform.cameraWhite[c] * exposure) } }
        let warpIndex = lens != nil && settings.lensProfileEnable ? lensOpcodes.firstIndex(where: { $0.warp != nil }) : nil
        // A colour multiplied more than green by white balance brings proportionally
        // more read noise into the green estimate. With colour noise reduction on,
        // its calibrated colour differences need the original interpolation.
        let unfiltered = 1 - ColorPipeline.smoothstep(0, 1, settings.colorNoiseReduction)
        // Standard deviation at 18% grey after baseline gain. Use the measured
        // green model here, since the file's noise tags can be unreliable.
        let deviation = sqrt(exposure * (0.18 * Double(balanced.scale.y) + exposure * Double(balanced.offset.y)))
        let noisy = deviation.isFinite ? ColorPipeline.smoothstep(0.004, 0.016, deviation) : 0
        let strength = Float(unfiltered * noisy)
        let greenBlend = strength * SIMD2(max(0, 1 - balance[1] / balance[0]), max(0, 1 - balance[1] / balance[2]))
        return Values(
            transform: transform, balance: balance, noise: balanced, knee: Demosaic.knee(for: balanced), greenBlend: greenBlend, levels: levels, output: m,
            warpIndex: warpIndex,
            reduction: NoiseReduction.Parameters(settings, bayerNoise: n.cfa != nil ? balanced : nil, baselineGain: Float(exposure)),
            shownAtHalfSize: settings.shownAtHalfSize)
    }

    /// The sensor's samples ready for the white balance: linearized, with every sample that reached
    /// its clip level marked (found before anything changes the sensor's own levels), then opcode
    /// list 2, then kept as half floats (as the graphics processor holds them: 11 bits of precision,
    /// finer than any sensor's noise).
    package func sensor() throws -> (samples: RawImage, clipped: [Bool]) {
        let area = negative.activeArea
        var sensor = try linearized()
        let clipped = clippedSamples(sensor)
        apply(negative.opcodes2, to: &sensor, bounds: (area.width, area.height), stage: 2)
        let row = sensor.width * sensor.planes
        sensor.samples.withUnsafeMutableBufferPointer { s in
            let base = s.baseAddress!
            Demosaic.rows(sensor.height) { y in
                for i in (y * row)..<((y + 1) * row) { base[i] = Float(Float16(base[i])) }
            }
        }
        return (sensor, clipped)
    }

    /// `sensor()` as half floats, `channels` a pixel (the ones past the planes zero), handed to
    /// `body` a strip of rows (about `stripSamples` samples) at a time; and which samples reached
    /// their clip level, a bit each in order, and whether any did. Only a strip is held at a time on
    /// top of the stored picture, list 2 applied to each strip (a phone's lens shading maps change
    /// each sample on its own), unless list 2 fixes bad pixels, which reads their neighbours: then
    /// it works on the whole picture.
    package func halfSensor(
        channels: Int, stripSamples: Int = 1 << 22, _ body: (Range<Int>, UnsafeBufferPointer<UInt16>) throws -> Void
    ) throws -> (clipped: [UInt32], any: Bool) {
        let n = negative
        let w = n.activeArea.width, h = n.activeArea.height, planes = n.planes
        // Whole pieces of `piece` rows, so that no two pieces' samples share a word of `bits`.
        let piece = RawDeveloper.piece
        let rowsPerStrip = max(piece, stripSamples / (w * planes) / piece * piece)
        let list = n.opcodes2
        // The survey's pass made it already (a developer made `keepingSensor`, the first time).
        if channels == planes, let made = surveyed.take() {
            try made.halves.withUnsafeBufferPointer { halves in
                for top in stride(from: 0, to: h, by: rowsPerStrip) {
                    let rows = top..<min(top + rowsPerStrip, h)
                    try body(rows, UnsafeBufferPointer(rebasing: halves[(top * w * planes)..<(rows.upperBound * w * planes)]))
                }
            }
            return (made.clipped, made.any)
        }
        let whole: (samples: RawImage, clipped: [Bool])? = list.allSatisfy(\.isPointwise) ? nil : try sensor()
        let stored = try picture.stored()
        var bits = [UInt32](repeating: 0, count: (w * h * planes + 31) / 32)
        var halves = [UInt16](repeating: 0, count: rowsPerStrip * w * channels)
        var any = false
        let levels = clipLevels, bayer = n.cfa != nil
        let lowest = levels.min() ?? .infinity
        for top in stride(from: 0, to: h, by: rowsPerStrip) {
            let rows = top..<min(top + rowsPerStrip, h)
            let first = top * w * planes, count = rows.count * w * planes
            bits.withUnsafeMutableBufferPointer { b in
                halves.withUnsafeMutableBufferPointer { out in
                    if let whole {
                        whole.samples.samples.withUnsafeBufferPointer { s in
                            whole.clipped.withUnsafeBufferPointer { c in
                                if RawDeveloper.mark(first: first, count: count, into: b.baseAddress!, { c[$0] }) { any = true }
                                RawDeveloper.halve(s.baseAddress! + first, rows: rows.count, width: w, planes: planes, channels: channels, into: out.baseAddress!)
                            }
                        }
                    } else {
                        // Piece by piece, each linearized, marked, list 2 applied and halved while it
                        // is in the processor's cache (one pass over memory rather than four).
                        let pieces = (rows.count + piece - 1) / piece
                        var found = [Bool](repeating: false, count: pieces)
                        let (bp, op) = (b.baseAddress!, out.baseAddress!)
                        found.withUnsafeMutableBufferPointer { f in
                            let fp = f.baseAddress!
                            Demosaic.each(pieces) { index in
                                let from = rows.lowerBound + index * piece, to = min(from + piece, rows.upperBound)
                                var part = RawImage(width: w, height: to - from, planes: planes, origin: (0, from))
                                let first = from * w * planes
                                var marked = false
                                part.samples.withUnsafeMutableBufferPointer { l in
                                    let lp = l.baseAddress!
                                    RawDeveloper.linearize(n, stored, rows: from..<to, into: lp, alone: true)
                                    for i in 0..<((to - from) * w * planes) {
                                        // Where the sample is only matters for the few that reach the lowest level.
                                        let v = lp[i]
                                        guard v >= lowest else { continue }
                                        let pixel = (first + i) / planes
                                        if v >= levels[bayer ? (pixel / w & 1) * 2 + (pixel % w & 1) : i % planes] {
                                            bp[(first + i) >> 5] |= 1 << UInt32((first + i) & 31)
                                            marked = true
                                        }
                                    }
                                }
                                if !list.isEmpty { RawDeveloper.apply(list, to: &part, bounds: (w, h), stage: 2, negative: n) }
                                part.samples.withUnsafeBufferPointer { l in
                                    RawDeveloper.halve(
                                        l.baseAddress!, rows: to - from, width: w, planes: planes, channels: channels,
                                        into: op + (from - rows.lowerBound) * w * channels, alone: true)
                                }
                                fp[index] = marked
                            }
                        }
                        if found.contains(true) { any = true }
                    }
                }
            }
            try halves.withUnsafeBufferPointer { try body(rows, UnsafeBufferPointer(rebasing: $0[0..<(rows.count * w * channels)])) }
        }
        return (bits, any)
    }

    /// Sets the bits (a bit a sample, over the whole picture) of samples `first` to `first +
    /// count` that `clipped` says reached their clip level; says whether any did.
    private static func mark(first: Int, count: Int, into bits: UnsafeMutablePointer<UInt32>, _ clipped: (Int) -> Bool) -> Bool {
        // Bands of whole 32-sample words (but the first), so that no two share a word; as many as
        // `Demosaic.rows` spreads over the processor's cores.
        let words = 32
        let firstWord = first >> 5, lastWord = (first + count - 1) >> 5
        let bands = (lastWord - firstWord) / words + 1
        var found = [Bool](repeating: false, count: bands)
        found.withUnsafeMutableBufferPointer { f in
            let fp = f.baseAddress!
            Demosaic.rows(bands) { band in
                let start = max(first, (firstWord + band * words) << 5), end = min(first + count, (firstWord + (band + 1) * words) << 5)
                var any = false
                for i in start..<end where clipped(i) {
                    bits[i >> 5] |= 1 << UInt32(i & 31)
                    any = true
                }
                fp[band] = any
            }
        }
        return found.contains(true)
    }

    /// `rows` rows of `width` pixels of `planes` floats as half floats, `channels` a pixel.
    /// `alone`: on this thread (a piece of work already run in parallel with others).
    private static func halve(
        _ source: UnsafePointer<Float>, rows: Int, width: Int, planes: Int, channels: Int, into out: UnsafeMutablePointer<UInt16>, alone: Bool = false
    ) {
        Demosaic.rows(rows, alone: alone) { row in
            guard channels != planes else {
                for i in (row * width * planes)..<((row + 1) * width * planes) { out[i] = Float16(source[i]).bitPattern }
                return
            }
            for pixel in (row * width)..<((row + 1) * width) {
                for c in 0..<channels { out[pixel * channels + c] = c < planes ? Float16(source[pixel * planes + c]).bitPattern : 0 }
            }
        }
    }

    /// The developed picture for `settings` at 1/k: the full-size development averaged over k × k
    /// blocks (`ReferenceRenderer.blockAverage`), except for its noise reduction, which a development
    /// at 1/k makes at `noiseScale(k)` on blocks nested in k's (docs/pipeline.md,
    /// stage 1). At k = 1 every step is made on the picture's own pixels, except a noise
    /// reduction shown at about half size, which works on 2 × 2 blocks.
    public func develop(_ settings: RenderPlan.RawDevelopment, k: Int = 1) throws -> ReferenceImage {
        let v = try values(settings)
        let n = negative
        let area = n.activeArea
        let bounds = (width: area.width, height: area.height)
        // Noise reduction, on the white-balanced camera colours. On the picture's own pixels
        // (working scale 1) it is made as the picture is demosaiced (`reduced`).
        let w = noiseScale(k, shownAtHalfSize: v.shownAtHalfSize)
        var rgb = w == 1 ? try reduced(v) : try demosaiced(v)
        let origin = w == 1 ? (x: 0, y: 0) : blockOrigin(k, scale: w)
        var correction: NoiseReduction.Correction?
        var carried = false
        if v.reduction.reducesLuma || v.reduction.reducesChroma, let other = smallSettings(settings, k: k) {
            let o = try values(other)
            let picture = try demosaiced(o)
            if carriesReduction(k) {
                // The as-shot development's reduction, each block's change in camera colours,
                // carried to this balance.
                var reduced = picture.samples
                NoiseReduction.apply(
                    &reduced, width: picture.width, height: picture.height, bayer: n.cfa != nil, model: o.noise, parameters: o.reduction, scale: w,
                    origin: origin)
                let ratio = (0..<3).map { v.balance[$0] / o.balance[$0] }
                for i in rgb.samples.indices { rgb.samples[i] += (reduced[i] - picture.samples[i]) * ratio[i % 3] }
                carried = true
            } else {
                // The as-shot development's coarse correction, carried to this balance.
                let start = NoiseReductionPicture(blocksOf: picture.samples, width: picture.width, height: picture.height, scale: w, origin: origin)
                let tables = NoiseReduction.Tables.for(bayer: n.cfa != nil, scale: w)
                correction = start.small(scale: w).coarse(o.reduction, model: o.noise, tables: tables).carried(from: o.balance, to: v.balance)
            }
        }
        if carried || w == 1 {
            // Reduced already.
        } else {
            NoiseReduction.apply(
                &rgb.samples, width: rgb.width, height: rgb.height, bayer: n.cfa != nil, model: v.noise, parameters: v.reduction, scale: w,
                origin: origin, correction: correction)
        }
        // At a working scale, each pixel takes its block's mean as the reduction leaves it: what
        // follows reads the blocks, not the pixels (docs/pipeline.md, stage 1). A carried
        // reduction, and one on blocks larger than the development's own, keeps the pixels,
        // each with its block's change.
        if w > 1, w <= k, !carried, v.reduction.reducesLuma || v.reduction.reducesChroma {
            rgb.samples = Self.blockMeans(rgb.samples, width: rgb.width, height: rgb.height, scale: w, origin: origin)
        }
        // Opcode list 3, on the demosaiced picture (per-plane gains commute with the balance). With
        // lens corrections on, the colours' own warps and what comes after the warp are the lens
        // correction's; the shared warp is the geometry stage's.
        if let lens, let w = v.warpIndex {
            apply(Array(lensOpcodes[..<w]), to: &rgb, bounds: bounds, stage: 3)
            let after = (w + 1)..<lensOpcodes.count
            let kept = after.filter { i in
                switch lensOpcodes[i].operation {
                case .warpRectilinear, .warpFisheye, .trimBounds: return false
                default: return true
                }
            }
            lens.apply(to: &rgb, crop: crop, after: kept.map { lensOpcodes[$0] }, cfa: n.cfa)
        } else {
            apply(lensOpcodes, to: &rgb, bounds: bounds, stage: 3)
        }
        // Camera colours (balanced) to ProPhoto, with the baseline exposure; then the profile's
        // gain table map, which lies on the picture as the file's warp corrects it.
        let m = v.output
        let map = n.profile.gainTableMap
        let shared = lens?.shared
        // The crop, then upright.
        let cropped = RawImage(width: crop.width, height: crop.height, planes: 3)
        var out = cropped.samples
        rgb.samples.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                let op = o.baseAddress!
                let w = rgb.width
                Demosaic.rows(crop.height) { y in
                    for x in 0..<crop.width {
                        let i = ((y + crop.y) * w + x + crop.x) * 3
                        let r = s[i], g = s[i + 1], b = s[i + 2]
                        var p = SIMD3(m[0] * r + m[1] * g + m[2] * b, m[3] * r + m[4] * g + m[5] * b, m[6] * r + m[7] * g + m[8] * b)
                        if let map {
                            let at = RawDeveloper.mapPlace(x + crop.x, y + crop.y, shared: shared)
                            p *= map.gain(p.x, p.y, p.z, u: Float((at.x + 0.5) / Double(area.width)), v: Float((at.y + 0.5) / Double(area.height)))
                        }
                        let j = (y * crop.width + x) * 3
                        op[j] = p.x
                        op[j + 1] = p.y
                        op[j + 2] = p.z
                    }
                }
            }
        }
        let upright = RawDeveloper.oriented(ReferenceImage(width: crop.width, height: crop.height, pixels: out), n.orientation)
        return k == 1 ? upright : ReferenceRenderer.blockAverage(upright, k)
    }

    /// Where the w × w blocks nested in the blocks of a development at 1/k start on the active
    /// area: the first block covering its pixel (0, 0) starts at the returned place, each coordinate
    /// in 1 − w … 0. (The development's blocks start at the upright picture's corner, and so, on the
    /// stored picture, at whichever corner the orientation puts there.)
    package func blockOrigin(_ k: Int, scale w: Int) -> (x: Int, y: Int) {
        let o = facts.orientation
        let a = RawDeveloper.stored(0, 0, orientation: o, width: crop.width, height: crop.height)
        let b = RawDeveloper.stored(k - 1, k - 1, orientation: o, width: crop.width, height: crop.height)
        func first(_ v: Int) -> Int {
            let phase = (v % w + w) % w
            return phase == 0 ? 0 : phase - w
        }
        return (first(min(a.x, b.x) + crop.x), first(min(a.y, b.y) + crop.y))
    }

    /// The picture as it reaches the noise reduction: white balanced, its clipped photosites
    /// reconstructed, demosaiced. White-balanced camera colours, three planes over the active area.
    package func demosaiced(_ v: Values) throws -> RawImage { try demosaiced(v, reducing: false) }

    /// The picture with its noise reduced on its own pixels (working scale 1): a Bayer picture's as
    /// it is demosaiced, the colour's inside the demosaic and the luminance's after it
    /// (`NoiseReduction.demosaiced`); a picture stored as three planes after it is balanced.
    package func reduced(_ v: Values) throws -> RawImage { try demosaiced(v, reducing: true) }

    private func demosaiced(_ v: Values, reducing: Bool) throws -> RawImage {
        let n = negative
        let (sensor, clipped) = try self.sensor()
        let balance = v.balance
        guard let cfa = n.cfa else {
            var rgb = sensor
            for i in 0..<(rgb.width * rgb.height) { for c in 0..<3 { rgb.samples[i * 3 + c] *= balance[c] } }
            Highlights.reconstruct(&rgb, clipped: clipped, cfa: nil, balance: balance, levels: v.levels)
            if reducing { NoiseReduction.apply(&rgb.samples, width: rgb.width, height: rgb.height, model: v.noise, parameters: v.reduction) }
            return rgb
        }
        var mosaic = sensor
        mosaic.samples.withUnsafeMutableBufferPointer { m in
            let mp = m.baseAddress!
            let width = sensor.width
            Demosaic.rows(sensor.height) { y in
                for x in 0..<width { mp[y * width + x] *= balance[cfa.color(x, y)] }
            }
        }
        Highlights.reconstruct(&mosaic, clipped: clipped, cfa: cfa, balance: balance, levels: v.levels)
        let planes = reducing
            ? NoiseReduction.demosaiced(
                mosaic.samples, width: sensor.width, height: sensor.height, cfa: cfa, knee: v.knee, greenBlend: v.greenBlend, model: v.noise,
                parameters: v.reduction)
            : Demosaic.bayer(mosaic.samples, width: sensor.width, height: sensor.height, cfa: cfa, knee: v.knee, greenBlend: v.greenBlend, noise: v.noise)
        return RawImage(width: sensor.width, height: sensor.height, planes: 3, samples: planes)
    }

    // MARK: Linearization

    /// The stored picture's active area as linear light: the linearization table, then black
    /// subtracted and divided by white minus the largest black (as the DNG SDK does), unclipped.
    package func linearized() throws -> RawImage { RawDeveloper.linearized(negative, try picture.stored()) }

    static func linearized(_ n: RawNegative, _ picture: StoredPicture) -> RawImage {
        let area = n.activeArea
        var image = RawImage(width: area.width, height: area.height, planes: n.planes)
        image.samples.withUnsafeMutableBufferPointer { linearize(n, picture, rows: 0..<area.height, into: $0.baseAddress!) }
        return image
    }

    /// `alone`: on this thread (a piece of work already run in parallel with others).
    static func linearize(_ n: RawNegative, _ picture: StoredPicture, rows: Range<Int>, into op: UnsafeMutablePointer<Float>, alone: Bool = false) {
        let area = n.activeArea
        let planes = n.planes, width = area.width
        let table = picture.isFloat ? [] : n.linearizationTable.map(Float.init)
        let scales = (0..<planes).map { p -> Float in
            let white = p < n.whiteLevels.count ? n.whiteLevels[p] : (n.whiteLevels.last ?? 65535)
            return Float(1 / max(white - n.black.maximum(plane: p, planes: planes), 1e-9))
        }
        let black = n.black
        let pattern = black.repeatColumns
        // Whole numbers with neither a table nor column deltas, as phones store them: a row at a
        // time with its blacks worked out once. Anything else sample by sample.
        let plain = !picture.isFloat && table.isEmpty && black.deltaH.isEmpty && picture.planes == planes
        Demosaic.rows(rows.count, alone: alone) { row in
            let y = rows.lowerBound + row
            let out = op + row * width * planes
            let first = ((y + area.y) * picture.width + area.x) * planes
            guard plain else {
                for x in 0..<width {
                    for p in 0..<planes {
                        var v = picture.value(x + area.x, y + area.y, p)
                        if !table.isEmpty { v = table[min(Int(v), table.count - 1)] }
                        out[x * planes + p] = (v - Float(black.level(x, y, plane: p, planes: planes))) * scales[p]
                    }
                }
                return
            }
            // The row's black for each column of the pattern and each plane, summed as
            // `BlackLevels.level` sums it.
            withUnsafeTemporaryAllocation(of: Float.self, capacity: pattern * planes) { blacks in
                for c in 0..<pattern {
                    for p in 0..<planes { blacks[c * planes + p] = Float(black.level(c, y, plane: p, planes: planes)) }
                }
                scales.withUnsafeBufferPointer { scale in
                    picture.integers.withUnsafeBufferPointer { stored in
                        let source = stored.baseAddress! + first
                        // b: where column x's blacks start (its place in the pattern).
                        var b = 0
                        var x = 0
                        // A mosaic whose pattern of blacks repeats within sixteen columns: sixteen at once.
                        if planes == 1, 16 % pattern == 0 {
                            withUnsafeTemporaryAllocation(of: Float.self, capacity: 16) { repeated in
                                for j in 0..<16 { repeated[j] = blacks[j % pattern] }
                                let s = scale[0]
                                while x + 16 <= width {
                                    for j in 0..<16 { out[x + j] = (Float(source[x + j]) - repeated[j]) * s }
                                    x += 16
                                }
                            }
                        }
                        for x in x..<width {
                            for p in 0..<planes {
                                let i = x * planes + p
                                out[i] = (Float(source[i]) - blacks[b + p]) * scale[p]
                            }
                            b += planes
                            if b == pattern * planes { b = 0 }
                        }
                    }
                }
            }
        }
    }

    /// Which samples of the linearized picture reached their clip level.
    func clippedSamples(_ sensor: RawImage) -> [Bool] {
        var flags = [Bool](repeating: false, count: sensor.samples.count)
        let levels = clipLevels
        let bayer = negative.cfa != nil
        flags.withUnsafeMutableBufferPointer { f in
            let fp = f.baseAddress!
            sensor.samples.withUnsafeBufferPointer { s in
                Demosaic.rows(sensor.height) { y in
                    for x in 0..<sensor.width {
                        for p in 0..<sensor.planes {
                            let i = (y * sensor.width + x) * sensor.planes + p
                            fp[i] = s[i] >= levels[bayer ? (y & 1) * 2 + (x & 1) : p]
                        }
                    }
                }
            }
        }
        return flags
    }

    /// Where pixel (x, y) of the active area lies on the picture the profile's gain table map is laid
    /// on (pixel indices): the picture after all of list 3, so after the file's warp when it has
    /// one (DNG 1.6), whether or not the warp is applied. The map follows what the pixel shows.
    package static func mapPlace(_ x: Int, _ y: Int, shared: LensCorrection.Rectilinear?) -> (x: Double, y: Double) {
        guard let shared else { return (Double(x), Double(y)) }
        return shared.place(Double(x), Double(y))
    }

    // MARK: Opcodes

    /// The file's own shading applies independently of the lens profile switch.
    /// The lens corrections stage handles warps and trims.
    package func apply(_ list: [RawOpcode], to image: inout RawImage, bounds: (width: Int, height: Int), stage: Int) {
        RawDeveloper.apply(list, to: &image, bounds: bounds, stage: stage, negative: negative)
    }

    static func apply(_ list: [RawOpcode], to image: inout RawImage, bounds: (width: Int, height: Int), stage: Int, negative: RawNegative) {
        for opcode in list {
            switch opcode.operation {
            case .warpRectilinear, .warpFisheye, .trimBounds:
                continue
            default:
                break
            }
            opcode.apply(to: &image, bounds: bounds, cfa: negative.cfa, stage: stage, pixelAspect: negative.defaultScale.h / negative.defaultScale.v)
        }
    }

    // MARK: Geometry

    /// DefaultCropOrigin and DefaultCropSize rounded as the DNG SDK rounds them, kept inside the
    /// active area.
    package static func crop(_ n: RawNegative) -> RawRect {
        let area = n.activeArea
        var x = Int(n.defaultCrop.x.rounded()), y = Int(n.defaultCrop.y.rounded())
        var width = Int(n.defaultCrop.width.rounded()), height = Int(n.defaultCrop.height.rounded())
        if width <= 0 || height <= 0 { (x, y, width, height) = (0, 0, area.width, area.height) }
        x = min(max(x, 0), area.width - 1)
        y = min(max(y, 0), area.height - 1)
        width = min(width, area.width - x)
        height = min(height, area.height - y)
        return RawRect(x: x, y: y, width: width, height: height)
    }

    /// Where upright pixel (x, y) is in a stored picture of `width` × `height` turned upright by
    /// TIFF orientation `orientation`: 1 as it is, 2 mirrored, 3 half a turn, 4 flipped,
    /// 5 transposed, 6 a quarter turn clockwise, 7 transversed, 8 a quarter turn anticlockwise.
    package static func stored(_ x: Int, _ y: Int, orientation: Int, width w: Int, height h: Int) -> (x: Int, y: Int) {
        switch orientation {
        case 2: return (w - 1 - x, y)
        case 3: return (w - 1 - x, h - 1 - y)
        case 4: return (x, h - 1 - y)
        case 5: return (y, x)
        case 6: return (y, h - 1 - x)
        case 7: return (w - 1 - y, h - 1 - x)
        case 8: return (w - 1 - y, x)
        default: return (x, y)
        }
    }

    /// `image` turned upright by TIFF orientation `orientation` (`stored`).
    static func oriented(_ image: ReferenceImage, _ orientation: Int) -> ReferenceImage {
        guard orientation != 1, (2...8).contains(orientation) else { return image }
        let w = image.width, h = image.height
        let quarter = orientation >= 5
        let ow = quarter ? h : w, oh = quarter ? w : h
        var out = [Float](repeating: 0, count: ow * oh * 3)
        image.pixels.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                let op = o.baseAddress!
                Demosaic.rows(oh) { y in
                    for x in 0..<ow {
                        let (sx, sy) = stored(x, y, orientation: orientation, width: w, height: h)
                        let i = (sy * w + sx) * 3, j = (y * ow + x) * 3
                        op[j] = s[i]
                        op[j + 1] = s[i + 1]
                        op[j + 2] = s[i + 2]
                    }
                }
            }
        }
        return ReferenceImage(width: ow, height: oh, pixels: out)
    }
}

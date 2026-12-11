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
    /// compose into its one resampling; nil when it has none (or lens corrections are off).
    public var lens: RenderPlan.WarpRectilinear?
    /// The sensor's noise, as the file gives it (variance against signal, 0…1 at the sensor's clip).
    public var noise: [NoiseModel]
    /// The file's own profile (tables, tone curve, gain table map), reported, not applied.
    public var profile: EmbeddedProfile
    public var capture: CaptureDetails
    public var make: String
    public var model: String
}

/// Stage 1 of docs/pipeline.md, as the CPU reference: a raw file developed to scene-linear ProPhoto
/// (ROMM, D50), unclipped, upright and cropped to the file's own crop, with Y = 1 a neutral at the
/// sensor's clip point before the file's baseline exposure. Slow and exact; the GPU developer is
/// checked against it.
///
/// The steps, in order: the stored samples (opcode list 1 applied), linearized (linearization
/// table, black, white) with every photosite that reached the sensor's clip marked; opcode list 2;
/// white balance; demosaic; opcode list 3 (the lens's vignetting and colour shading, scaled by
/// `lensProfileVignettingScale`); camera colours to ProPhoto with calibration; baseline exposure;
/// the crop; the orientation.
public final class RawDeveloper: Sendable {
    public let negative: RawNegative
    public let facts: RawFacts
    let color: RawColor
    let stored: StoredPicture
    /// For each colour of the sensor, the stored value (after the linearization table) from which a
    /// photosite counts as clipped; infinity for floating point files.
    let clipLevels: [Float]
    /// The file's crop, in pixels of the active area.
    let crop: RawRect

    public convenience init(data: Data, codecs: RawCodecs = RawCodecs()) throws {
        try self.init(file: RawFile(data: data), codecs: codecs)
    }

    public init(file: RawFile, codecs: RawCodecs = RawCodecs()) throws {
        let n = file.negative
        negative = n
        guard n.activeArea.width >= 16, n.activeArea.height >= 16 else { throw RawNegative.Failure.damaged("its picture is too small") }
        if let cfa = n.cfa, !cfa.isBayer { throw RawNegative.Failure.unsupported("its colour filters are not a Bayer pattern") }
        guard n.planes == 1 || n.planes == 3 else { throw RawNegative.Failure.unsupported("it has \(n.planes) samples a pixel") }
        guard n.cfa != nil || n.planes == 3 else { throw RawNegative.Failure.unsupported("it is monochrome") }
        color = try RawColor(n)
        guard color.planes == 3 else { throw RawNegative.Failure.unsupported("its camera has \(color.planes) colours") }
        stored = try file.stored(codecs: codecs)
        clipLevels = RawDeveloper.clipLevels(stored, n)
        crop = RawDeveloper.crop(n)
        let quarter = [5, 6, 7, 8].contains(n.orientation)
        facts = RawFacts(
            width: quarter ? crop.height : crop.width, height: quarter ? crop.width : crop.height, orientation: n.orientation,
            asShotWhite: color.asShotWhite, asShotTemperature: color.asShotTemperature, baselineExposure: n.baselineExposure, lens: nil,
            noise: n.noiseProfile, profile: n.profile, capture: n.capture, make: n.make, model: n.model)
    }

    /// The developed picture for `settings`, at scale 1.
    public func develop(_ settings: RenderPlan.RawDevelopment) throws -> ReferenceImage {
        let transform = try color.transform(settings)
        let n = negative
        let area = n.activeArea
        let bounds = (width: area.width, height: area.height)
        var sensor = linearized()
        // Opcode list 2, on linear light, as the file says (lens corrections only when they're on).
        apply(n.opcodes2, to: &sensor, bounds: bounds, stage: 2, settings)
        // White balance: a neutral of the setting's white becomes equal in every channel.
        let balance = transform.cameraWhite.map { Float(1 / $0) }
        var rgb: RawImage
        if let cfa = n.cfa {
            var mosaic = sensor.samples
            for y in 0..<sensor.height {
                for x in 0..<sensor.width { mosaic[y * sensor.width + x] *= balance[cfa.color(x, y)] }
            }
            let planes = Demosaic.bayer(mosaic, width: sensor.width, height: sensor.height, cfa: cfa)
            rgb = RawImage(width: sensor.width, height: sensor.height, planes: 3, samples: planes)
        } else {
            rgb = sensor
            for i in 0..<(rgb.width * rgb.height) { for c in 0..<3 { rgb.samples[i * 3 + c] *= balance[c] } }
        }
        // Opcode list 3, on the demosaiced picture (per-plane gains commute with the balance).
        apply(n.opcodes3, to: &rgb, bounds: bounds, stage: 3, settings)
        // Camera colours (balanced) to ProPhoto, with the baseline exposure.
        let exposure = pow(2, n.baselineExposure)
        var m = [Float](repeating: 0, count: 9)
        for r in 0..<3 { for c in 0..<3 { m[r * 3 + c] = Float(transform.cameraToProPhoto[r * 3 + c] * transform.cameraWhite[c] * exposure) } }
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
                        let j = (y * crop.width + x) * 3
                        op[j] = m[0] * r + m[1] * g + m[2] * b
                        op[j + 1] = m[3] * r + m[4] * g + m[5] * b
                        op[j + 2] = m[6] * r + m[7] * g + m[8] * b
                    }
                }
            }
        }
        return RawDeveloper.oriented(ReferenceImage(width: crop.width, height: crop.height, pixels: out), n.orientation)
    }

    // MARK: Linearization

    /// The stored picture's active area as linear light: the linearization table, then black
    /// subtracted and divided by white minus the largest black (as the DNG SDK does), unclipped.
    func linearized() -> RawImage {
        let n = negative
        let area = n.activeArea
        let planes = n.planes
        var image = RawImage(width: area.width, height: area.height, planes: planes)
        let table = n.linearizationTable.map(Float.init)
        let scales = (0..<planes).map { p -> Float in
            let white = p < n.whiteLevels.count ? n.whiteLevels[p] : (n.whiteLevels.last ?? 65535)
            return Float(1 / max(white - n.black.maximum(plane: p, planes: planes), 1e-9))
        }
        let black = n.black
        let picture = stored
        image.samples.withUnsafeMutableBufferPointer { out in
            let op = out.baseAddress!
            Demosaic.rows(area.height) { y in
                for x in 0..<area.width {
                    for p in 0..<planes {
                        var v = picture.value(x + area.x, y + area.y, p)
                        if !table.isEmpty, !picture.isFloat { v = table[min(Int(v), table.count - 1)] }
                        op[(y * area.width + x) * planes + p] = (v - Float(black.level(x, y, plane: p, planes: planes))) * scales[p]
                    }
                }
            }
        }
        return image
    }

    /// For each colour, the stored value from which a photosite counts as clipped: the white level,
    /// or below it where the sensor's samples pile up (some sensors stop short of the level the file
    /// gives), less 0.2 % of the range.
    static func clipLevels(_ picture: StoredPicture, _ n: RawNegative) -> [Float] {
        let colours = n.cfa != nil ? 3 : n.planes
        guard !picture.isFloat else { return [Float](repeating: .infinity, count: colours) }
        let table = n.linearizationTable
        func mapped(_ v: Int) -> Int { table.isEmpty ? v : Int(table[min(v, table.count - 1)]) }
        var histograms = [[Int]](repeating: [Int](repeating: 0, count: 65536), count: colours)
        let area = n.activeArea
        for y in 0..<area.height {
            for x in 0..<area.width {
                for p in 0..<n.planes {
                    let colour = n.cfa?.color(x, y) ?? p
                    histograms[colour][mapped(Int(picture.integers[((y + area.y) * picture.width + x + area.x) * picture.planes + p]))] += 1
                }
            }
        }
        return (0..<colours).map { c in
            let plane = n.cfa != nil ? 0 : c
            let white = plane < n.whiteLevels.count ? n.whiteLevels[plane] : (n.whiteLevels.last ?? 65535)
            let black = n.black.maximum(plane: plane, planes: n.planes)
            let range = white - black
            var level = white
            if let top = histograms[c].lastIndex(where: { $0 > 0 }), Double(top) < white, Double(top) >= black + 0.8 * range, histograms[c][top] >= 16 {
                level = Double(top)
            }
            return Float(level - 0.002 * range)
        }
    }

    // MARK: Opcodes

    /// Applies an opcode list. The file's own vignetting (gain maps, FixVignetteRadial) always
    /// applies, as Lightroom does with the lens profile on or off (measured on iPhone DNGs); with
    /// lens corrections on, the optional ones are scaled by `lensProfileVignettingScale` (in stops).
    /// Warps and trims are skipped: the lens corrections stage handles them.
    func apply(_ list: [RawOpcode], to image: inout RawImage, bounds: (width: Int, height: Int), stage: Int, _ settings: RenderPlan.RawDevelopment) {
        for opcode in list {
            var vignetting = 1.0
            switch opcode.operation {
            case .gainMap, .fixVignetteRadial:
                if opcode.optional, settings.lensProfileEnable { vignetting = settings.lensProfileVignettingScale / 100 }
            case .warpRectilinear, .warpFisheye, .trimBounds:
                continue
            default:
                break
            }
            opcode.apply(to: &image, bounds: bounds, cfa: negative.cfa, stage: stage, pixelAspect: negative.defaultScale.h / negative.defaultScale.v, vignetting: vignetting)
        }
    }

    // MARK: Geometry

    /// DefaultCropOrigin and DefaultCropSize rounded as the DNG SDK rounds them, kept inside the
    /// active area.
    static func crop(_ n: RawNegative) -> RawRect {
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

    /// `image` turned upright: TIFF orientation 1 as it is, 2 mirrored, 3 half a turn, 4 flipped,
    /// 5 transposed, 6 a quarter turn clockwise, 7 transversed, 8 a quarter turn anticlockwise.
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
                        // Where the upright pixel (x, y) is in the stored picture.
                        let sx: Int, sy: Int
                        switch orientation {
                        case 2: (sx, sy) = (w - 1 - x, y)
                        case 3: (sx, sy) = (w - 1 - x, h - 1 - y)
                        case 4: (sx, sy) = (x, h - 1 - y)
                        case 5: (sx, sy) = (y, x)
                        case 6: (sx, sy) = (y, h - 1 - x)
                        case 7: (sx, sy) = (w - 1 - y, h - 1 - x)
                        default: (sx, sy) = (w - 1 - y, x)
                        }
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

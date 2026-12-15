import CUnpack
import Foundation
import OscuruCore

/// Only non-DNG Bayer and X-Trans cameras enter this adapter. In particular, never turn an
/// unsupported DNG or a camera's embedded JPEG into a new kind of negative.
enum CameraFile {
    static func open(_ data: Data) throws -> RawFile {
        let (sensor, sites) = try unpack(data)
        let negative = try describe(sensor)
        return try RawFile(negative: negative, sites: sites, expand: expansion(sensor)) {
            let (next, samples) = try unpack(data)
            let sameTile = withUnsafeBytes(of: next.xtrans) { a in
                withUnsafeBytes(of: sensor.xtrans) { a.elementsEqual($0) }
            }
            guard next.width == sensor.width, next.height == sensor.height,
                  next.isXTrans == sensor.isXTrans, sameTile else {
                throw RawNegative.Failure.damaged("the camera image changed size or pattern")
            }
            return samples
        }
    }

    // Keep a single plane until rendering. Camera RGB then uses the existing
    // linear developer with the original sensor black, white and colour profile.
    static func expansion(_ sensor: OscuruSensor) -> (@Sendable ([UInt16]) throws -> [UInt16])? {
        guard sensor.isXTrans else { return nil }
        return { sites in
            var description = sensor
            return try [UInt16](unsafeUninitializedCapacity: sites.count * 3) { output, count in
                guard oscuru_demosaic_xtrans(&description, sites, sites.count, output.baseAddress, output.count) else {
                    throw RawNegative.Failure.damaged("invalid X-Trans mosaic")
                }
                count = output.count
            }
        }
    }

    private static func unpack(_ data: Data) throws -> (OscuruSensor, [UInt16]) {
        var sensor = OscuruSensor()
        guard let sites = data.withUnsafeBytes({ oscuru_unpack($0.baseAddress, $0.count, &sensor) }) else {
            throw RawNegative.Failure.unsupported("the camera file has no supported mosaic")
        }
        defer { oscuru_release(sites) }
        return (sensor, Array(UnsafeBufferPointer(start: sites, count: Int(sensor.width) * Int(sensor.height))))
    }

    // Measured on independent native captures against raw-preserving DNGs.
    // The unpacker's maximum and the black pedestal identify the readout mode.
    // White is an absolute sensor code. Exposure excludes capture headroom.
    private static let calibrations: [(model: String, maximum: UInt32, black: ClosedRange<UInt32>, white: Double, exposure: Double)] = [
        ("Canon EOS 5D Mark III", 15488, 2046...2048, 15000, 0.25),
        ("Canon EOS 6D", 15490, 2046...2048, 15000, 0.25),
        ("Canon EOS 700D", 15360, 2046...2048, 12277, -0.09),
        ("Canon EOS 90D", 16383, 511...513, 13036, 0.16),
        ("Canon EOS R6 Mark II", 16383, 511...513, 14008, 0.27),
        ("Canon EOS R6", 16383, 511...513, 16384, 0.37),
        ("Canon EOS R7", 16383, 511...513, 16384, 0.41),
        ("Canon EOS R8", 16383, 511...513, 16384, 0.27),
        ("Canon EOS RP", 16383, 511...513, 14558, 0.32),
        ("Canon PowerShot SX50 HS", 4095, 128...128, 4000, -0.5),
        ("Nikon D200", 4095, 0...0, 3880, -0.5),
        ("Nikon D3500", 4095, 149...151, 3972, 0.2),
        ("Nikon D5600", 4095, 149...151, 3972, 0.2),
        ("Nikon D5600", 16383, 599...601, 15892, 0.2),
        ("Nikon D7000", 4095, 0...1, 3972, 0),
        ("Nikon D7000", 16383, 0...1, 15892, 0),
        ("Nikon D750", 16383, 599...601, 15520, 0.1),
        ("Nikon D7500", 16383, 400...400, 15520, 0.35),
        ("Nikon D7500", 4095, 100...100, 3880, 0.35),
        ("Nikon D800", 16383, 0...0, 15520, 0.35),
        ("Nikon D800", 4095, 0...0, 3880, 0.35),
        ("Nikon Z 50", 16383, 1008...1008, 15520, 0.35),
        ("Nikon Z 50", 4095, 252...252, 3880, 0.35),
        ("Olympus E-M10", 4095, 253...255, 4000, 0.5),
        ("Olympus E-M1MarkII", 4095, 255...257, 4000, 0.81),
        ("Olympus E-M1MarkIII", 4095, 254...256, 4000, 0.32),
        ("Olympus E-M5", 4065, 0...0, 4000, 0.5),
        ("Olympus E-M5", 4065, 254...255, 4000, 0.5),
        ("Olympus E-M5MarkII", 4095, 240...242, 4000, 0.5),
        ("Olympus E-M5MarkII", 4095, 254...254, 4000, 0.5),
        ("Olympus E-M5MarkIII", 4095, 253...256, 4000, 0.32),
        ("Panasonic DMC-LX7", 4095, 142...142, 3971, -0.25),
        ("Panasonic DMC-LX7", 4095, 143...145, 3956, -0.25),
        // The ARW2 code ceiling, the reported maximum and the reference
        // white are distinct. The ZV-E10 uses its reported maximum.
        ("Sony ILCE-6000", 16383, 511...513, 16300, 0.35),
        ("Sony ILCE-7", 16383, 511...513, 16300, 0.35),
        ("Sony ILCE-7M2", 16383, 511...513, 16300, 0.35),
        ("Sony ILCE-7M3", 16380, 511...513, 16300, 0.35),
        ("Sony ILCE-7M3", 16383, 511...513, 16300, 0.35),
        ("Sony ZV-E10", 16380, 511...513, 16380, 0.35),
        ("Sony ZV-E10", 16383, 511...513, 16383, 0.35),
    ]

    static func describe(_ sensor: OscuruSensor) throws -> RawNegative {
        func name<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        }
        let make = name(sensor.make), model = name(sensor.model)
        let camera = [make, model].joined(separator: " ")
        if sensor.isXTrans {
            let valid = withUnsafeBytes(of: sensor.xtrans) { oscuru_is_xtrans($0.bindMemory(to: UInt8.self).baseAddress) }
            guard make == "Fujifilm", valid else { throw RawNegative.Failure.unsupported("unknown X-Trans pattern") }
        }
        let (c0, c1, c2, c3) = sensor.cfa
        let (b0, b1, b2, b3) = sensor.black
        let black = sensor.isXTrans ? [b0, b1, b2] : [b0, b1, b2, b3]
        // The two greens can differ by one code. Keep every site's measured
        // black level and leave unknown modes entirely on the unpacker's data.
        let calibration = calibrations.first { mode in
            mode.model == camera && mode.maximum == sensor.white &&
                black.allSatisfy(mode.black.contains)
        }
        let (r, g, b) = sensor.whiteBalance
        let (xx, xy, xz, yx, yy, yz, zx, zy, zz) = sensor.xyzToCamera
        var negative = try RawNegative(
            sensorWidth: Int(sensor.width), height: Int(sensor.height), orientation: Int(sensor.orientation),
            bayer: sensor.isXTrans ? nil : [c0, c1, c2, c3].map(Int.init), black: black.map(Double.init),
            white: calibration?.white ?? Double(sensor.white), gains: [r, g, b], xyzToCamera: [xx, xy, xz, yx, yy, yz, zx, zy, zz])
        // Leave the border in place for demosaic. The developer crops after interpolation,
        // exactly as it does for a DNG, so an odd origin cannot change the Bayer phase.
        let (x, y, w, h) = recommendedImage(sensor)
        if x >= 0, y >= 0, w >= 16, h >= 16, x + w <= negative.width, y + h <= negative.height {
            negative.defaultCrop = (Double(x), Double(y), Double(w), Double(h))
        }
        // The second inset is the photographer's framing inside the first.
        // Keep it editable just like a DNG's DefaultUserCrop.
        if sensor.frameWidth > 0, sensor.frameHeight > 0 {
            let crop = negative.defaultCrop
            let left = Double(sensor.frameX) - crop.x, top = Double(sensor.frameY) - crop.y
            negative.defaultUserCrop = (
                top / crop.height, left / crop.width,
                (top + Double(sensor.frameHeight)) / crop.height, (left + Double(sensor.frameWidth)) / crop.width)
        }
        func positive(_ value: Double) -> Double? { value.isFinite && value > 0 ? value : nil }
        negative.make = make
        negative.model = model
        negative.uniqueCameraModel = camera
        negative.baselineExposure = calibration?.exposure ?? 0
        // A D800 capture at its extended ISO 50 is exposed a stop above
        // base ISO. Both bit depths carry that extra stop in the sites.
        if calibration != nil, camera == "Nikon D800", sensor.iso == 50 { negative.baselineExposure -= 1 }
        // Standard Canon Highlight Tone Priority reserves one stop at capture.
        // Restore it once, independently of the photographer's exposure edit.
        if sensor.canonHighlightTonePriority == 1 { negative.baselineExposure += 1 }
        // DR200 and DR400 reserve one and two stops of highlight headroom.
        if sensor.isXTrans {
            func table<T>(_ field: T, _ length: UInt8) -> [Double] {
                withUnsafeBytes(of: field) { Array($0.bindMemory(to: Double.self).prefix(Int(length))) }
            }
            let distortion = table(sensor.rafDistortion, sensor.distortionLength)
            let illumination = table(sensor.rafIllumination, sensor.illuminationLength)
            negative.applyRAFOptics(distortion: distortion, illumination: illumination)
            // The camera baseline is independent of the capture headroom.
            if sensor.white == 16383, black.allSatisfy({ (1018...1024).contains($0) }) {
                switch camera {
                case "Fujifilm X-S10": negative.baselineExposure += 0.07
                case "Fujifilm X-T30": negative.baselineExposure += 0.12
                case "Fujifilm X100F", "Fujifilm X-T2": negative.baselineExposure += 0.15
                default: break
                }
            }
            if sensor.fujiDynamicRange == 200 { negative.baselineExposure += 1 }
            if sensor.fujiDynamicRange == 400 { negative.baselineExposure += 2 }
        }
        negative.capture.iso = positive(sensor.iso)
        negative.capture.exposureTime = positive(sensor.seconds)
        negative.capture.fNumber = positive(sensor.aperture)
        negative.capture.focalLength = positive(sensor.focalLength)
        negative.capture.focalLength35mm = positive(sensor.focalLength35mm)
        return negative
    }

    private static func recommendedImage(_ sensor: OscuruSensor) -> (Int, Int, Int, Int) {
        let inset = (Int(sensor.cropX), Int(sensor.cropY), Int(sensor.cropWidth), Int(sensor.cropHeight))
        // Some NEFs give only the sensor extent. Trust a full-size preview's dimensions
        // only for a narrow border when both inset tags are absent. All pixels still
        // come from the mosaic, with the border available during demosaic.
        let w = Int(sensor.nikonPreviewWidth), h = Int(sensor.nikonPreviewHeight)
        let dx = Int(sensor.width) - w, dy = Int(sensor.height) - h
        guard sensor.cropWidth == 0, sensor.cropHeight == 0, sensor.frameWidth == 0, sensor.frameHeight == 0,
              w >= 1024, h >= 1024, w.isMultiple(of: 8), h.isMultiple(of: 8),
              (0...32).contains(dx), (0...32).contains(dy) else { return inset }

        // The measured horizontal origins line up on eight-site boundaries in the
        // stored sensor. Round there before translating back to active sites.
        let margin = Int(sensor.leftMargin)
        let left = ((2 * margin + dx + 8) / 16) * 8 - margin
        guard (0...dx).contains(left) else { return inset }
        return (left, dy / 2, w, h)
    }
}

import CUnpack
import Foundation
import OscuruCore

/// Only non-DNG Bayer cameras enter this adapter. In particular, never turn an
/// unsupported DNG or a camera's embedded JPEG into a new kind of negative.
enum CameraFile {
    static func open(_ data: Data) throws -> RawFile {
        let (sensor, sites) = try unpack(data)
        let negative = try describe(sensor)
        return try RawFile(negative: negative, sites: sites) {
            let (next, samples) = try unpack(data)
            guard next.width == sensor.width, next.height == sensor.height else {
                throw RawNegative.Failure.damaged("the camera image changed size")
            }
            return samples
        }
    }

    private static func unpack(_ data: Data) throws -> (OscuruSensor, [UInt16]) {
        var sensor = OscuruSensor()
        guard let sites = data.withUnsafeBytes({ oscuru_unpack($0.baseAddress, $0.count, &sensor) }) else {
            throw RawNegative.Failure.unsupported("the camera file has no supported Bayer mosaic")
        }
        defer { oscuru_release(sites) }
        return (sensor, Array(UnsafeBufferPointer(start: sites, count: Int(sensor.width) * Int(sensor.height))))
    }

    static func describe(_ sensor: OscuruSensor) throws -> RawNegative {
        let (c0, c1, c2, c3) = sensor.cfa
        let (b0, b1, b2, b3) = sensor.black
        let (r, g, b) = sensor.whiteBalance
        let (xx, xy, xz, yx, yy, yz, zx, zy, zz) = sensor.xyzToCamera
        var negative = try RawNegative(
            bayerWidth: Int(sensor.width), height: Int(sensor.height), orientation: Int(sensor.orientation),
            pattern: [c0, c1, c2, c3].map(Int.init), black: [b0, b1, b2, b3].map(Double.init),
            white: Double(sensor.white), gains: [r, g, b], xyzToCamera: [xx, xy, xz, yx, yy, yz, zx, zy, zz])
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
        func name<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        }
        func positive(_ value: Double) -> Double? { value.isFinite && value > 0 ? value : nil }
        negative.make = name(sensor.make)
        negative.model = name(sensor.model)
        negative.uniqueCameraModel = [negative.make, negative.model].joined(separator: " ")
        // Standard Canon Highlight Tone Priority reserves one stop at capture.
        // Restore it once, independently of the photographer's exposure edit.
        if sensor.canonHighlightTonePriority == 1 { negative.baselineExposure = 1 }
        negative.capture.iso = positive(sensor.iso)
        negative.capture.exposureTime = positive(sensor.seconds)
        negative.capture.fNumber = positive(sensor.aperture)
        negative.capture.focalLength = positive(sensor.focalLength)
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

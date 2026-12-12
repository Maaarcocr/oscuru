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
        func name<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        }
        func positive(_ value: Double) -> Double? { value.isFinite && value > 0 ? value : nil }
        negative.make = name(sensor.make)
        negative.model = name(sensor.model)
        negative.uniqueCameraModel = [negative.make, negative.model].joined(separator: " ")
        negative.capture.iso = positive(sensor.iso)
        negative.capture.exposureTime = positive(sensor.seconds)
        negative.capture.fNumber = positive(sensor.aperture)
        negative.capture.focalLength = positive(sensor.focalLength)
        return negative
    }
}

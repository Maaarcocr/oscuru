import Foundation
import Synchronization

/// A measured response belongs to a particular camera and lens. A plan stores
/// only the camera name and white. The fitted data is shared across plans.
package struct CameraResponse: Codable, Equatable, Sendable {
    let name: String
    let x, y: Double

    static func unlistedDNG(_ n: RawNegative) -> Bool {
        // Make and Model can be absent while UniqueCameraModel is intact.
        guard !n.dngVersion.isEmpty, n.isMosaic,
              !n.uniqueCameraModel.lowercased().hasPrefix("iphone"),
              let color = n.color, color.planes == 3, color.analogBalance == [1, 1, 1],
              let neutral = n.asShotNeutral, neutral.count == 3,
              neutral.allSatisfy({ $0.isFinite && $0 > 0 }), let library else { return false }
        return library.hasNoProfile(for: n.uniqueCameraModel)
    }

    struct Capture: Equatable, Sendable {
        let name: String
        let asShot: Chromaticity

        init?(_ negative: RawNegative) {
            guard negative.isMosaic,
                  (-16...16).contains(negative.baselineExposure),
                  let spec = negative.color, spec.planes == 3, spec.analogBalance == [1, 1, 1],
                  spec.calibrations.allSatisfy({ $0.cameraCalibration == .identity(3) }),
                  negative.profile.toneCurve.isEmpty, negative.profile.gainTableMap == nil,
                  negative.profile.rgbTables == nil, negative.profile.baselineExposureOffset == 0,
                  negative.profile.hueSatMaps.isEmpty, negative.profile.lookTable.isEmpty,
                  let white = negative.asShotNeutral, white.count == 3,
                  white.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
            name = negative.uniqueCameraModel
            let camera = negative.make.lowercased() == "apple"
                ? CameraResponse.iPhones[name] : CameraResponse.library?.camera(named: name)
            guard let camera else { return nil }
            asShot = camera.spec.neutralToXY(white)
        }

        func resolve(_ balance: RenderPlan.RawDevelopment.WhiteBalance) -> CameraResponse? {
            let xy: Chromaticity
            switch balance {
            case .asShot: xy = asShot
            case .temperature(let kelvin, let tint): xy = WhiteTemperature(kelvin: kelvin, tint: tint).chromaticity
            }
            guard xy.x > 0, xy.y > 0, xy.x + xy.y < 1 else { return nil }
            return CameraResponse(name: name, x: xy.x, y: xy.y)
        }
    }

    var white: Chromaticity { Chromaticity(x: x, y: y) }
    var camera: Camera? { Self.iPhones[name] ?? Self.library?.camera(named: name) }

    /// Use the same reciprocal-temperature weight for the matrices and the two
    /// maps. Interpolate the map entries before applying them to a pixel.
    func transform() -> RawColor.Transform? {
        guard let camera else { return nil }
        let g = camera.spec.weights(white)[0]
        let response = camera.spec.xyzToCamera(white).colorMatrix * white.xyz
        guard let high = response.max(), high > 0 else { return nil }
        let neutral = response.map { min(1, max(0.001, $0 / high)) }
        let forward = g * camera.first + (1 - g) * camera.second
        let matrix = Self.fromXYZ * forward * RawMatrix.diagonal(neutral.map { 1 / $0 })
        return RawColor.Transform(white: white, cameraWhite: neutral, cameraToProPhoto: matrix.values)
    }

    // The primaries rounded to the precision at which the maps were fitted.
    private static let fromXYZ = RawMatrix(rows: 3, columns: 3, values: [
        0.7976749, 0.1351917, 0.0313534, 0.2880402, 0.7118741, 0.0000857, 0, 0, 0.8252100,
    ]).inverted()!

    package struct Scene: Sendable {
        package let balance, look, color: Map

        func apply(_ pixel: SIMD3<Double>, gain: Double) -> SIMD3<Double> {
            let rgb = SIMD3(max(0, pixel.x), max(0, pixel.y), max(0, pixel.z))
            let m = max(1e-12, gain, rgb.max())
            let balanced = balance.apply(rgb / m) * m
            let scale = max(1, balanced.max())
            return color.apply(look.apply(balanced / scale)) * scale
        }
    }

    package var scene: Scene? {
        guard let camera else { return nil }
        let g = camera.spec.weights(white)[0]
        let balance = camera.daylight.blended(with: camera.tungsten, weight: Float(g))
        return Scene(balance: balance, look: camera.look, color: camera.color)
    }

    package struct Finish: Sendable {
        package let look: Map
        package let curve: RenderPlan.Table

        func apply(_ pixel: [Double]) -> [Double] {
            let p = look.apply(SIMD3(pixel[0], pixel[1], pixel[2]))
            let e = [p.x, p.y, p.z].map(FittedModel.srgbEncode)
            return ReferenceRenderer.rgbTone(e, curve.evaluate).map(FittedModel.srgbDecode)
        }
    }

    package var finish: Finish? {
        guard let camera else { return nil }
        return Finish(look: camera.finish, curve: camera.colorCurve)
    }

    /// Camera map coefficients are hue shifts in degrees and linear scale
    /// factors for saturation and value. Saturation is the fastest axis.
    package struct Map: Decodable, Sendable {
        package let hues, saturations, values: Int
        package let encoded: Bool
        package private(set) var entries: [Float]

        enum CodingKeys: CodingKey { case hues, saturations, values, encoded, entries, packed }

        package init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hues = try c.decode(Int.self, forKey: .hues)
            saturations = try c.decode(Int.self, forKey: .saturations)
            values = try c.decode(Int.self, forKey: .values)
            encoded = try c.decode(Bool.self, forKey: .encoded)
            guard (2...360).contains(hues), (2...256).contains(saturations), (1...256).contains(values) else { throw Failure.data }
            guard c.contains(.entries) != c.contains(.packed) else { throw Failure.data }
            if c.contains(.packed) {
                let packed = try c.decode(Data.self, forKey: .packed)
                entries = try Self.unpack(packed, hues: hues, saturations: saturations, values: values)
            } else {
                entries = try floats(c.decode(Data.self, forKey: .entries), count: 3 * hues * saturations * values)
            }
            // Hue is undefined on the grey axis. Never let the choice of hue change its light.
            for index in stride(from: 2, to: entries.count, by: 3 * saturations) where entries[index] != 1 {
                throw Failure.data
            }
        }

        // Residuals are stored in channel, saturation, value, hue order.
        // Sixteen signed differences share a bit width. One prefix sum on
        // each map axis recovers the calibrated knots at their stored precision.
        private static func unpack(_ data: Data, hues h: Int, saturations s: Int, values v: Int) throws -> [Float] {
            guard (h, s, v) == (90, 30, 1) || (h, s, v) == (36, 8, 16) || (h, s, v) == (36, 8, 32) else {
                throw Failure.data
            }
            let count = h * s * v * 3
            let groups = (count + 15) / 16
            var offset = (groups + 1) / 2
            guard data.count >= offset, data.count <= offset + 30 * groups else { throw Failure.data }
            let bytes = [UInt8](data)
            var grid = [Int](repeating: 0, count: count)
            for group in 0..<groups {
                let width = Int(bytes[group / 2] >> ((group & 1) * 4)) & 15
                guard 2 * width <= bytes.count - offset else { throw Failure.data }
                let mask = (1 << width) - 1
                var word = 0, available = 0
                for i in 0..<16 {
                    while available < width {
                        word |= Int(bytes[offset]) << available
                        available += 8
                        offset += 1
                    }
                    let zigzag = word & mask
                    word >>= width
                    available -= width
                    let index = group * 16 + i
                    if index < count { grid[index] = (zigzag >> 1) ^ -(zigzag & 1) }
                }
            }
            guard offset == bytes.count else { throw Failure.data }
            for (step, length) in [(h, v), (1, h), (v * h, s)] where length > 1 {
                for start in stride(from: 0, to: count, by: step * length) {
                    for i in (start + step)..<(start + step * length) { grid[i] += grid[i - step] }
                }
            }
            var output = [Float](repeating: 0, count: count)
            var index = 0
            for channel in 0..<3 {
                let scale: Float = (channel == 0 ? 45 : 0.75) / 8192
                let base: Float = channel == 0 ? 0 : 1
                for j in 0..<s {
                    for k in 0..<(h * v) {
                        guard (-16384...16384).contains(grid[index]) else { throw Failure.data }
                        output[(k * s + j) * 3 + channel] = base + Float(grid[index]) * scale
                        index += 1
                    }
                }
            }
            return output
        }

        func blended(with other: Map, weight: Float) -> Map {
            if weight == 0 { return self }
            if weight == 1 { return other }
            var m = self
            for i in entries.indices { m.entries[i] += (other.entries[i] - entries[i]) * weight }
            return m
        }

        func apply(_ pixel: SIMD3<Double>) -> SIMD3<Double> {
            let (h, s, v) = FittedModel.hsv(pixel)
            guard h.isFinite, s.isFinite, v.isFinite else { return .zero }
            let value = encoded ? FittedModel.srgbEncode(v) : v
            let x = h * Double(hues) / 360
            let y = min(1, max(0, s)) * Double(saturations - 1)
            let z = min(1, max(0, value)) * Double(values - 1)
            let i = min(Int(x), hues - 1), j = min(Int(y), saturations - 2)
            let k = values > 1 ? min(Int(z), values - 2) : 0
            let u = x - Double(i), t = y - Double(j)
            func row(_ h: Int, _ v: Int) -> SIMD3<Double> {
                let b = ((v * hues + h) * saturations + j) * 3
                let low = SIMD3<Double>(SIMD3(entries[b], entries[b + 1], entries[b + 2]))
                let high = SIMD3<Double>(SIMD3(entries[b + 3], entries[b + 4], entries[b + 5]))
                return low + (high - low) * t
            }
            func layer(_ v: Int) -> SIMD3<Double> {
                let low = row(i, v), high = row((i + 1) % hues, v)
                return low + (high - low) * u
            }
            var m = layer(k)
            if values > 1 { m += (layer(k + 1) - m) * (z - Double(k)) }
            let light = min(1, max(0, value * m.z))
            return FittedModel.rgb(h + m.x, min(1, max(0, s * m.y)), encoded ? FittedModel.srgbDecode(light) : light)
        }
    }

    // MARK: Bundled measurements

    private enum Failure: Error { case data }

    /// Little-endian binary32 values in the property list. The tables stay in
    /// this precision on the GPU. Use doubles for white and matrix arithmetic.
    private static func floats(_ data: Data, count: Int) throws -> [Float] {
        guard data.count == count * 4 else { throw Failure.data }
        let result = data.withUnsafeBytes { bytes in
            (0..<count).map { Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
        guard result.allSatisfy(\.isFinite) else { throw Failure.data }
        return result
    }

    struct Camera: Sendable {
        let spec: CameraColorSpec
        let first, second: RawMatrix
        let daylight, tungsten, look, finish, color: Map
        let curve, colorCurve: RenderPlan.Table
    }

    private struct Archive: Sendable {
        struct File: Decodable {
            struct Record: Decodable {
                let names: [String]
                let color1, color2, forward1, forward2: [Double]
                let daylight, tungsten, look, finish: Map
                let curve: Data
            }
            let version: Int
            let cameras: [Record]
            let color: Map
            let curve: Data
        }

        var cameras: [String: Camera] = [:]

        init(_ url: URL) throws {
            let file = try PropertyListDecoder().decode(File.self, from: Data(contentsOf: url))
            guard file.version == 1 else { throw Failure.data }
            let curve = RenderPlan.Table(encoding: .linear(min: 0, max: 1), values: try floats(file.curve, count: 257))
            for entry in file.cameras {
                let camera = try Self.decode(entry, color: file.color, curve: curve)
                for name in entry.names {
                    guard cameras.updateValue(camera, forKey: name) == nil else { throw Failure.data }
                }
            }
        }

        static func decode(_ entry: File.Record, color: Map, curve: RenderPlan.Table) throws -> Camera {
            func matrix(_ values: [Double]) throws -> RawMatrix {
                guard values.count == 9, values.allSatisfy(\.isFinite) else { throw Failure.data }
                return RawMatrix(rows: 3, columns: 3, values: values)
            }
            guard entry.daylight.hues == entry.tungsten.hues, entry.daylight.saturations == entry.tungsten.saturations,
                  entry.daylight.values == 1, entry.tungsten.values == 1, !entry.daylight.encoded, !entry.tungsten.encoded else { throw Failure.data }
            let spec = try CameraColorSpec(CameraColorProfile(planes: 3, calibrations: [
                .init(illuminant: .init(code: 17), colorMatrix: matrix(entry.color1)),
                .init(illuminant: .init(code: 21), colorMatrix: matrix(entry.color2)),
            ]))
            // One linear toe, then eighth-stop knots. The fitted shoulder
            // continues above the brightest measured grey to +10 EV.
            let base = RenderPlan.Table(encoding: .log2(minEV: -11, maxEV: 10), values: try floats(entry.curve, count: 170))
            return try Camera(spec: spec, first: matrix(entry.forward1), second: matrix(entry.forward2),
                              daylight: entry.daylight, tungsten: entry.tungsten, look: entry.look,
                              finish: entry.finish, color: color, curve: base, colorCurve: curve)
        }
    }

    /// The external models have a common colour look and individually addressable
    /// records. Only decode the record for the open photo. A shared table set
    /// can cover several models with the same measured response.
    final class Library: Sendable {
        private struct Header: Decodable {
            let version: Int
            let index: [String: [Int]]
            let color: Map
            let curve: Data
        }

        private let index: [String: [Int]]
        private let color: Map
        private let curve: RenderPlan.Table
        private let data: Data
        private let first: Int

        private struct Cached: Sendable {
            let length: Int
            let names: Set<String>
            let camera: Camera
        }
        private let loaded = Mutex<[Int: Cached]>([:])

        var names: [String] { Array(index.keys) }

        init(_ bytes: Data) throws {
            guard bytes.startIndex == 0, bytes.count >= 4 else { throw Failure.data }
            let size = Int(bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
            guard size <= 256 * 1024, size <= bytes.count - 4 else { throw Failure.data }
            let info = try PropertyListDecoder().decode(Header.self, from: bytes[4..<(4 + size)])
            guard info.version == 2 else { throw Failure.data }
            data = bytes
            first = size + 4
            index = info.index
            color = info.color
            curve = RenderPlan.Table(encoding: .linear(min: 0, max: 1), values: try floats(info.curve, count: 257))
        }

        private func key(_ name: String) -> String {
            // Native files and DNGs differ in spaces and underscores. Keep
            // punctuation such as + which distinguishes otherwise identical names.
            name.lowercased().filter { !$0.isWhitespace && $0 != "_" }
        }

        /// Some phones give only the body name, though the library identifies
        /// each lens. Never guess a lens from a body name.
        func hasNoProfile(for name: String) -> Bool {
            let body = key(name)
            guard !body.isEmpty, index[body] == nil else { return false }
            return index[body + "frontcamera"] == nil && index[body + "rearcamera"] == nil
        }

        func camera(named name: String) -> Camera? {
            let id = key(name)
            guard let span = index[id], span.count == 2,
                  span[0] >= 0, span[0] <= data.count - first,
                  (1...65536).contains(span[1]), span[1] <= data.count - first - span[0] else { return nil }
            let offset = first + span[0]
            return loaded.withLock { cameras in
                if let hit = cameras[offset] {
                    guard hit.length == span[1], hit.names.contains(id) else { return nil }
                    return hit.camera
                }
                let bytes = data[offset..<(offset + span[1])]
                guard let entry = try? PropertyListDecoder().decode(Archive.File.Record.self, from: bytes),
                      entry.names.contains(where: { key($0) == id }),
                      let camera = try? Archive.decode(entry, color: color, curve: curve) else { return nil }
                if cameras.count >= 8 { cameras.removeAll(keepingCapacity: true) }
                cameras[offset] = Cached(length: span[1], names: Set(entry.names.map(key)), camera: camera)
                return camera
            }
        }
    }

    /// This module's own files, as SwiftPM packs them.
    static let bundle = Bundle.module

    /// Where the file `name.ext` is read from: the host's loader when it has one, else the bundle.
    static func url(_ name: String, _ ext: String) -> URL? {
        Resources.url(module: "OscuruCore", name: "\(name).\(ext)") { bundle.url(forResource: name, withExtension: ext) }
    }

    static let library = url("CameraLibrary", "bin")
        .flatMap { try? Library(Data(contentsOf: $0, options: .alwaysMapped)) }

    // A missing or unreadable bundle leaves the camera on the ordinary fitted path.
    private static let archive = url("CameraResponses", "plist")
        .flatMap { try? Archive($0) }
    static var iPhones: [String: Camera] { archive?.cameras ?? [:] }
}

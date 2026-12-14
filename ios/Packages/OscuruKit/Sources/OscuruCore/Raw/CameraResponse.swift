import Foundation

/// A measured response belongs to a particular camera and lens. A plan stores
/// only the camera name and white. The fitted data is shared across plans.
package struct CameraResponse: Codable, Equatable, Sendable {
    let name: String
    let x, y: Double

    struct Capture: Equatable, Sendable {
        let name: String
        let asShot: Chromaticity

        init?(_ negative: RawNegative) {
            guard negative.isMosaic, negative.make.lowercased() == "apple",
                  (-16...16).contains(negative.baselineExposure),
                  let spec = negative.color, spec.planes == 3, spec.analogBalance == [1, 1, 1],
                  spec.calibrations.allSatisfy({ $0.cameraCalibration == .identity(3) }),
                  negative.profile.toneCurve.isEmpty, negative.profile.gainTableMap == nil,
                  negative.profile.rgbTables == nil, negative.profile.baselineExposureOffset == 0,
                  negative.profile.hueSatMaps.isEmpty, negative.profile.lookTable.isEmpty,
                  let white = negative.asShotNeutral, white.count == 3,
                  white.allSatisfy({ $0.isFinite && $0 > 0 }),
                  let camera = CameraResponse.cameras[negative.uniqueCameraModel] else { return nil }
            name = negative.uniqueCameraModel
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
    var camera: Camera? { Self.cameras[name] }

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
        guard let camera, let archive = Self.archive else { return nil }
        let g = camera.spec.weights(white)[0]
        let balance = camera.daylight.blended(with: camera.tungsten, weight: Float(g))
        return Scene(balance: balance, look: camera.look, color: archive.color)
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
        guard let camera, let archive = Self.archive else { return nil }
        return Finish(look: camera.finish, curve: archive.curve)
    }

    /// Camera map coefficients are hue shifts in degrees and linear scale
    /// factors for saturation and value. Saturation is the fastest axis.
    package struct Map: Decodable, Sendable {
        package let hues, saturations, values: Int
        package let encoded: Bool
        package private(set) var entries: [Float]

        enum CodingKeys: CodingKey { case hues, saturations, values, encoded, entries }

        package init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hues = try c.decode(Int.self, forKey: .hues)
            saturations = try c.decode(Int.self, forKey: .saturations)
            values = try c.decode(Int.self, forKey: .values)
            encoded = try c.decode(Bool.self, forKey: .encoded)
            guard (2...360).contains(hues), (2...256).contains(saturations), (1...256).contains(values) else { throw Failure.data }
            entries = try floats(c.decode(Data.self, forKey: .entries), count: 3 * hues * saturations * values)
            // Hue is undefined on the grey axis. Never let the choice of hue change its light.
            for index in stride(from: 2, to: entries.count, by: 3 * saturations) where entries[index] != 1 {
                throw Failure.data
            }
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
        let daylight, tungsten, look, finish: Map
        let curve: RenderPlan.Table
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
        let color: Map
        let curve: RenderPlan.Table

        init(_ url: URL) throws {
            let file = try PropertyListDecoder().decode(File.self, from: Data(contentsOf: url))
            guard file.version == 1 else { throw Failure.data }
            color = file.color
            curve = RenderPlan.Table(encoding: .linear(min: 0, max: 1), values: try floats(file.curve, count: 257))
            func matrix(_ values: [Double]) throws -> RawMatrix {
                guard values.count == 9, values.allSatisfy(\.isFinite) else { throw Failure.data }
                return RawMatrix(rows: 3, columns: 3, values: values)
            }
            for entry in file.cameras {
                guard entry.daylight.hues == entry.tungsten.hues, entry.daylight.saturations == entry.tungsten.saturations,
                      entry.daylight.values == 1, entry.tungsten.values == 1, !entry.daylight.encoded, !entry.tungsten.encoded else { throw Failure.data }
                let spec = try CameraColorSpec(CameraColorProfile(planes: 3, calibrations: [
                    .init(illuminant: .init(code: 17), colorMatrix: matrix(entry.color1)),
                    .init(illuminant: .init(code: 21), colorMatrix: matrix(entry.color2)),
                ]))
                // One linear toe, then eighth-stop knots. The fitted shoulder
                // continues above the brightest measured grey to +10 EV.
                let base = RenderPlan.Table(encoding: .log2(minEV: -11, maxEV: 10), values: try floats(entry.curve, count: 170))
                let camera = try Camera(spec: spec, first: matrix(entry.forward1), second: matrix(entry.forward2),
                                        daylight: entry.daylight, tungsten: entry.tungsten, look: entry.look, finish: entry.finish, curve: base)
                for name in entry.names {
                    guard cameras.updateValue(camera, forKey: name) == nil else { throw Failure.data }
                }
            }
        }
    }

    // A missing or unreadable bundle leaves the camera on the ordinary fitted path.
    private static let archive = Bundle.module.url(forResource: "CameraResponses", withExtension: "plist")
        .flatMap { try? Archive($0) }
    static var cameras: [String: Camera] { archive?.cameras ?? [:] }
}

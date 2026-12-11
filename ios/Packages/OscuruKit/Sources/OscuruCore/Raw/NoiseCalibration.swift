import Foundation

extension NoiseReduction {
    /// What the demosaic and the transforms do to noise, measured on flat synthetic pictures
    /// (`NoiseCalibration`) and kept in `NoiseReductionTables.swift`.
    package struct Tables: Sendable {
        /// Per level and component (Y, R − G, B − G): per unit variance of each colour's samples (R,
        /// G, B), the variance of the plain à trous level's detail, and of the difference between two
        /// of its taps (values 2^level apart). Level 0's taps are the pixels themselves.
        package var detail: [[SIMD3<Float>]]
        package var difference: [[SIMD3<Float>]]
        /// Per Bayer site (`NoiseReductionPicture.sites`): Y's own variance per unit variance of each
        /// colour. Empty for pictures stored as three planes.
        package var site: [SIMD3<Float>]
        /// The edge-avoiding levels' factors against the plain model, at Detail (and Color Detail) 0,
        /// 0.25, 0.5, 0.75 and 1.
        package var steps: [NoiseReduction.Factors]

        /// The tables for a picture demosaiced from a Bayer mosaic, or stored as three planes.
        package static func `for`(bayer: Bool) -> NoiseReduction.Tables { bayer ? .bayer : .planes }

        /// The factors for a setting, each half interpolated along its own Detail.
        package func factors(lumaDetail: Float, chromaDetail: Float) -> NoiseReduction.Factors {
            func at(_ t: Float) -> (Int, Float) {
                let x = min(max(t, 0), 1) * Float(steps.count - 1)
                let i = min(Int(x), steps.count - 2)
                return (i, x - Float(i))
            }
            func mix(_ a: [Float], _ b: [Float], _ f: Float) -> [Float] { zip(a, b).map { $0 + ($1 - $0) * f } }
            let (li, lf) = at(lumaDetail), (ci, cf) = at(chromaDetail)
            return Factors(
                lumaRange: mix(steps[li].lumaRange, steps[li + 1].lumaRange, lf), lumaDetail: mix(steps[li].lumaDetail, steps[li + 1].lumaDetail, lf),
                lumaSite: mix(steps[li].lumaSite, steps[li + 1].lumaSite, lf), chromaRange: mix(steps[ci].chromaRange, steps[ci + 1].chromaRange, cf),
                chromaDetail: mix(steps[ci].chromaDetail, steps[ci + 1].chromaDetail, cf))
        }
    }
}

/// Measures `NoiseReduction.Tables` by running the demosaic and the noise reduction's own transforms
/// on flat pictures of synthetic noise, and writes them as Swift (`NoiseReductionTables.swift`).
/// Regenerate after changing the demosaic or the noise reduction:
/// `UPDATE_NOISE_TABLES=1 swift test --filter NoiseReductionTests/testTables`.
enum NoiseCalibration {
    /// The flat pictures' side, and the margin left out of every measurement.
    static let side = 1024
    static let margin = 160

    /// The noise mixes the edge-avoiding factors are averaged over, white balanced: an iPhone at a
    /// high ISO under tungsten (blue's variance three times green's) and under daylight.
    static let mixes: [NoiseReduction.Model] = [
        NoiseReduction.Model(scale: SIMD3(1.5, 1, 3.1) * 5e-4, offset: SIMD3(1.5 * 1.5, 1, 3.1 * 3.1) * 1e-6),
        NoiseReduction.Model(scale: SIMD3(2.1, 1, 1.6) * 5e-4, offset: SIMD3(2.1 * 2.1, 1, 1.6 * 1.6) * 1e-6),
    ]
    /// The flat level they are measured at.
    static let level: Float = 0.02

    static func tables(bayer: Bool, side: Int = side, margin: Int = margin) -> NoiseReduction.Tables {
        let (detail, difference, site) = plain(bayer: bayer, side: side, margin: margin)
        var tables = NoiseReduction.Tables(detail: detail, difference: difference, site: site, steps: [])
        tables.steps = (0...4).map { step in
            let t = Float(step) / 4
            var sum: NoiseReduction.Factors?
            for (k, mix) in mixes.enumerated() {
                let f = edgeAvoiding(bayer: bayer, detail: t, model: mix, tables: tables, side: side, margin: margin, seed: UInt64(100 + 10 * step + k))
                if let s = sum {
                    sum = NoiseReduction.Factors(
                        lumaRange: zip(s.lumaRange, f.lumaRange).map(+), lumaDetail: zip(s.lumaDetail, f.lumaDetail).map(+),
                        lumaSite: zip(s.lumaSite, f.lumaSite).map(+), chromaRange: zip(s.chromaRange, f.chromaRange).map(+),
                        chromaDetail: zip(s.chromaDetail, f.chromaDetail).map(+))
                } else {
                    sum = f
                }
            }
            let n = Float(mixes.count)
            let s = sum!
            return NoiseReduction.Factors(
                lumaRange: s.lumaRange.map { $0 / n }, lumaDetail: s.lumaDetail.map { $0 / n }, lumaSite: s.lumaSite.map { $0 / n },
                chromaRange: s.chromaRange.map { $0 / n }, chromaDetail: s.chromaDetail.map { $0 / n })
        }
        return tables
    }

    /// The plain transforms: noise on one colour's samples at a time, through the demosaic.
    static func plain(bayer: Bool, side: Int, margin: Int) -> (detail: [[SIMD3<Float>]], difference: [[SIMD3<Float>]], site: [SIMD3<Float>]) {
        let levels = max(NoiseReduction.lumaLevels, NoiseReduction.chromaLevels)
        var detail = [[SIMD3<Float>]](repeating: [SIMD3<Float>](repeating: .zero, count: 3), count: levels)
        var difference = detail
        var site = [SIMD3<Float>](repeating: .zero, count: bayer ? 4 : 0)
        let mean: Float = 0.25, sigma: Float = 0.004
        let sites = NoiseReductionPicture.sites(rggb, width: side, height: side)
        for colour in 0..<3 {
            var deviation = SIMD3<Float>.zero
            deviation[colour] = sigma
            let picture = flat(bayer: bayer, side: side, mean: SIMD3(repeating: mean), deviation: deviation, seed: UInt64(1 + colour))
            var planes = [picture.y, picture.c1, picture.c2]
            if bayer {
                for s in 0..<4 {
                    var square = 0.0, count = 0.0, total = 0.0
                    for y in margin..<(side - margin) {
                        for x in margin..<(side - margin) where Int(sites[y * side + x]) == s {
                            let v = Double(planes[0][y * side + x])
                            total += v
                            square += v * v
                            count += 1
                        }
                    }
                    let m = total / count
                    site[s][colour] = Float((square / count - m * m) / Double(sigma * sigma))
                }
            }
            for j in 0..<levels {
                let next = NoiseReductionPicture.smooth(planes, width: side, height: side, spacing: 1 << j)
                for k in 0..<3 {
                    difference[j][k][colour] = NoiseReductionPicture.differenceVariance(planes[k], width: side, height: side, spacing: 1 << j, margin: margin) / (sigma * sigma)
                    let d = zip(planes[k], next[k]).map { $0 - $1 }
                    detail[j][k][colour] = NoiseReductionPicture.meanSquare(d, width: side, height: side, margin: margin) / (sigma * sigma)
                }
                planes = next
            }
        }
        return (detail, difference, site)
    }

    /// The edge-avoiding levels on flat noise of `model` at `level`, each level's range set from the
    /// variance measured just before it (so that the factors are self-consistent).
    static func edgeAvoiding(bayer: Bool, detail t: Float, model: NoiseReduction.Model, tables: NoiseReduction.Tables, side: Int, margin: Int, seed: UInt64) -> NoiseReduction.Factors {
        let variance = model.variance(SIMD3(repeating: level))
        let picture = flat(bayer: bayer, side: side, mean: SIMD3(repeating: level), deviation: variance.squareRoot(), seed: seed)
        var settings = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        settings.luminanceSmoothing = 50
        settings.colorNoiseReduction = 50
        settings.luminanceNoiseReductionDetail = Double(t * 100)
        settings.colorNoiseReductionDetail = Double(t * 100)
        let parameters = NoiseReduction.Parameters(settings)
        var record = NoiseReduction.Record(margin: margin, variance: variance)
        let plainFactors = NoiseReduction.Factors.plain(bayer: bayer)
        let sites = bayer ? NoiseReductionPicture.sites(rggb, width: side, height: side) : nil
        var luma = picture
        withUnsafeMutablePointer(to: &record) { luma.reduceLuma(parameters, model: model, tables: tables, factors: plainFactors, sites: sites, record: $0) }
        var chroma = picture
        withUnsafeMutablePointer(to: &record) { chroma.reduceChroma(parameters, model: model, tables: tables, factors: plainFactors, record: $0) }
        return NoiseReduction.Factors(
            lumaRange: record.lumaRange, lumaDetail: record.lumaDetail, lumaSite: bayer ? record.lumaSite : [], chromaRange: record.chromaRange,
            chromaDetail: record.chromaDetail)
    }

    static let rggb = ColorFilterArray(rows: 2, columns: 2, colors: [0, 1, 1, 2])

    /// A flat picture of `mean` with Gaussian noise of `deviation` per colour: on the samples of an
    /// RGGB mosaic, then demosaiced on the curve of `knee`, or on three planes.
    static func flat(bayer: Bool, side: Int, mean: SIMD3<Float>, deviation: SIMD3<Float>, seed: UInt64, knee: Float = Demosaic.knee) -> NoiseReductionPicture {
        var random = Gaussian(seed: seed)
        let n = side * side
        var rgb: [Float]
        if bayer {
            var mosaic = [Float](repeating: 0, count: n)
            for y in 0..<side {
                for x in 0..<side {
                    let c = rggb.color(x, y)
                    mosaic[y * side + x] = mean[c] + deviation[c] * random.next()
                }
            }
            rgb = Demosaic.bayer(mosaic, width: side, height: side, cfa: rggb, knee: knee)
        } else {
            rgb = [Float](repeating: 0, count: n * 3)
            for i in 0..<n { for c in 0..<3 { rgb[i * 3 + c] = mean[c] + deviation[c] * random.next() } }
        }
        return NoiseReductionPicture(rgb, width: side, height: side)
    }

    /// Normal deviates from a fixed seed (SplitMix64, Box–Muller), the same on every platform.
    struct Gaussian {
        var state: UInt64
        var spare: Float?

        init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }

        mutating func uniform() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return (Double(z >> 11) + 0.5) / Double(1 << 53)
        }

        mutating func next() -> Float {
            if let s = spare {
                spare = nil
                return s
            }
            let r = (-2 * log(uniform())).squareRoot(), a = 2 * Double.pi * uniform()
            spare = Float(r * sin(a))
            return Float(r * cos(a))
        }
    }

    // MARK: Writing

    static func source(bayer: NoiseReduction.Tables, planes: NoiseReduction.Tables) -> String {
        func f(_ x: Float) -> String { String(format: "%.5g", Double(x)) }
        func v(_ x: SIMD3<Float>) -> String { "SIMD3(\(f(x[0])), \(f(x[1])), \(f(x[2])))" }
        func list(_ a: [Float]) -> String { "[" + a.map(f).joined(separator: ", ") + "]" }
        func table(_ t: NoiseReduction.Tables, _ name: String) -> String {
            var s = "    static let \(name) = Tables(\n"
            s += "        detail: [\n" + t.detail.map { "            [" + $0.map(v).joined(separator: ", ") + "]," }.joined(separator: "\n") + "\n        ],\n"
            s += "        difference: [\n" + t.difference.map { "            [" + $0.map(v).joined(separator: ", ") + "]," }.joined(separator: "\n") + "\n        ],\n"
            s += "        site: [" + t.site.map(v).joined(separator: ", ") + "],\n"
            s += "        steps: [\n"
            for step in t.steps {
                s += "            Factors(\n"
                s += "                lumaRange: \(list(step.lumaRange)), lumaDetail: \(list(step.lumaDetail)),\n"
                s += "                lumaSite: \(list(step.lumaSite)), chromaRange: \(list(step.chromaRange)),\n"
                s += "                chromaDetail: \(list(step.chromaDetail))),\n"
            }
            s += "        ])\n"
            return s
        }
        return """
            // Generated by NoiseCalibration (UPDATE_NOISE_TABLES=1 swift test --filter NoiseReductionTests/testTables).
            // Don't edit: regenerate after changing the demosaic or the noise reduction.

            extension NoiseReduction.Tables {
                typealias Tables = NoiseReduction.Tables
                typealias Factors = NoiseReduction.Factors

            \(table(bayer, "bayer"))
            \(table(planes, "planes"))}

            """
    }
}

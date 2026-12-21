import Foundation

extension NoiseReduction {
    /// What the demosaic and the transforms do to noise, measured on flat synthetic pictures
    /// (`NoiseCalibration`) and kept in `NoiseReductionTables.swift`.
    package struct Tables: Sendable {
        /// Per fine level and component (Y, R − G, B − G): per unit variance of each colour's samples
        /// (R, G, B), the variance of the plain à trous level's detail, and of the difference between
        /// two of its taps (values 2^level apart). Level 0's taps are the pixels themselves.
        package var detail: [[SIMD3<Float>]]
        package var difference: [[SIMD3<Float>]]
        /// Per Bayer site (`NoiseReductionPicture.sites`): Y's own variance per unit variance of each
        /// colour. Empty for pictures stored as three planes.
        package var site: [SIMD3<Float>]
        /// Per Bayer site: the finest luminance level's detail variance against the pixel's own, through
        /// the finest step at the luminance's fine range. Empty for three planes.
        package var finest: [Float]
        /// The same as `detail` and `difference` for the coarse levels, on the small picture (the fine
        /// levels' plain approximation averaged over 4 × 4 blocks).
        package var coarseDetail: [[SIMD3<Float>]]
        package var coarseDifference: [[SIMD3<Float>]]

        /// The tables for a picture demosaiced from a Bayer mosaic, or stored as three planes, whose
        /// noise reduction is made at working scale `scale` (`NoiseReduction.workingScale`): 1, its
        /// own pixels, or blocks of 2 × 2 or 4 × 4. At 2 and 4 the fine levels are those from
        /// `NoiseReduction.firstLevel(scale)` on, at spacings 1, 2… on the working picture, with no
        /// finest step (`site` and `finest` are empty).
        ///
        /// A Bayer picture at scale 1 has its colour reduced on the picture of its cells' colour
        /// differences (`NoiseReduction.DemosaicColour`), whose tables are `sites`: fine levels at
        /// spacings 1 and 2 there, and the coarse levels of its own small picture.
        package static func `for`(bayer: Bool, scale: Int = 1) -> NoiseReduction.Tables {
            switch scale {
            case 1: bayer ? .bayer : .planes
            case 2: bayer ? .bayer2 : .planes2
            case 4: bayer ? .bayer4 : .planes4
            default: preconditionFailure("no noise tables at working scale \(scale)")
            }
        }
    }
}

/// Measures `NoiseReduction.Tables` by running the demosaic and the noise reduction's own transforms
/// on flat pictures of synthetic noise, and writes them as Swift (`NoiseReductionTables.swift`).
/// Regenerate after changing the demosaic or the noise reduction:
/// `UPDATE_NOISE_TABLES=1 swift test --filter NoiseReductionTests/testTables`.
enum NoiseCalibration {
    /// The flat pictures' side and the margin left out of every measurement: for the fine levels
    /// (both in the working picture's pixels), and for the coarse ones (the whole picture's side,
    /// and a margin in the small picture's pixels).
    static let side = 1024
    static let margin = 64
    static let coarseSide = 2048
    static let coarseMargin = 72

    /// The finest luminance step's range the site factors are measured at.
    static let finestRange: Float = 3

    /// The tables at working scale `scale` (`NoiseReduction.Tables.for(bayer:scale:)`).
    static func tables(bayer: Bool, scale w: Int = 1) -> NoiseReduction.Tables {
        let (detail, difference, site) = plain(bayer: bayer, side: side, margin: margin, scale: w)
        let (coarseDetail, coarseDifference) = coarse(bayer: bayer, side: coarseSide, margin: coarseMargin, scale: w)
        let finest = bayer && w == 1 ? finestFactors(site: site, side: side, margin: margin) : []
        return NoiseReduction.Tables(
            detail: detail, difference: difference, site: site, finest: finest, coarseDetail: coarseDetail, coarseDifference: coarseDifference)
    }

    /// The fine levels' plain transforms: noise on one colour's samples at a time, through the
    /// demosaic, and at working scale w the average over w × w blocks (`side` and `margin` are the
    /// working picture's). The Bayer sites' factors only at w = 1.
    static func plain(
        bayer: Bool, side: Int, margin: Int, scale w: Int = 1
    ) -> (detail: [[SIMD3<Float>]], difference: [[SIMD3<Float>]], site: [SIMD3<Float>]) {
        let levels = NoiseReduction.fineLevels - NoiseReduction.firstLevel(w)
        var detail = [[SIMD3<Float>]](repeating: [SIMD3<Float>](repeating: .zero, count: 3), count: levels)
        var difference = detail
        var site = [SIMD3<Float>](repeating: .zero, count: bayer && w == 1 ? 4 : 0)
        let mean: Float = 0.25, sigma: Float = 0.004
        let sites = NoiseReductionPicture.sites(rggb, width: side, height: side)
        for colour in 0..<3 {
            var deviation = SIMD3<Float>.zero
            deviation[colour] = sigma
            let picture = flat(bayer: bayer, side: side * w, mean: SIMD3(repeating: mean), deviation: deviation, seed: UInt64(1 + colour), scale: w)
            var planes = [picture.y, picture.c1, picture.c2]
            if !site.isEmpty {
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

    /// The coarse levels' plain transforms on the small picture, noise on one colour at a time; at
    /// working scale w the small picture is made from the picture averaged over w × w blocks
    /// (`NoiseReductionPicture.small(scale:)`), a quarter of the whole picture's `side` either way.
    static func coarse(bayer: Bool, side: Int, margin: Int, scale w: Int = 1) -> (detail: [[SIMD3<Float>]], difference: [[SIMD3<Float>]]) {
        let levels = NoiseReduction.coarseLevels
        var detail = [[SIMD3<Float>]](repeating: [SIMD3<Float>](repeating: .zero, count: 3), count: levels)
        var difference = detail
        let sigma: Float = 0.004
        for colour in 0..<3 {
            var deviation = SIMD3<Float>.zero
            deviation[colour] = sigma
            let small = flat(bayer: bayer, side: side, mean: SIMD3(repeating: 0.25), deviation: deviation, seed: UInt64(7 + colour), scale: w).small(scale: w)
            var planes = [small.y, small.c1, small.c2]
            for j in 0..<levels {
                let next = NoiseReductionPicture.smooth(planes, width: small.width, height: small.height, spacing: 1 << j)
                for k in 0..<3 {
                    difference[j][k][colour] =
                        NoiseReductionPicture.differenceVariance(planes[k], width: small.width, height: small.height, spacing: 1 << j, margin: margin) / (sigma * sigma)
                    let d = zip(planes[k], next[k]).map { $0 - $1 }
                    detail[j][k][colour] = NoiseReductionPicture.meanSquare(d, width: small.width, height: small.height, margin: margin) / (sigma * sigma)
                }
                planes = next
            }
        }
        return (detail, difference)
    }

    /// The finest step's detail variance against each pixel's own, per Bayer site, on flat noise of
    /// two white-balanced mixes (an iPhone at a high ISO under tungsten and under daylight), averaged.
    static func finestFactors(site: [SIMD3<Float>], side: Int, margin: Int) -> [Float] {
        let mixes: [NoiseReduction.Model] = [
            NoiseReduction.Model(scale: SIMD3(1.5, 1, 3.1) * 5e-4, offset: SIMD3(1.5 * 1.5, 1, 3.1 * 3.1) * 1e-6),
            NoiseReduction.Model(scale: SIMD3(2.1, 1, 1.6) * 5e-4, offset: SIMD3(2.1 * 2.1, 1, 1.6 * 1.6) * 1e-6),
        ]
        let level: Float = 0.02
        let sites = NoiseReductionPicture.sites(rggb, width: side, height: side)
        var sums = [Double](repeating: 0, count: 4), counts = [Double](repeating: 0, count: 4)
        for (k, model) in mixes.enumerated() {
            let variance = model.variance(SIMD3(repeating: level))
            let picture = flat(bayer: true, side: side, mean: SIMD3(repeating: level), deviation: variance.squareRoot(), seed: UInt64(100 + k))
            let v = (0..<(side * side)).map { max((site[Int(sites[$0])] * variance).sum(), 1e-20) }
            var next = [Float](repeating: 0, count: side * side)
            NoiseReductionPicture.finestLuma(picture.y, variance: v, range: finestRange, width: side, height: side, into: &next)
            for y in margin..<(side - margin) {
                for x in margin..<(side - margin) {
                    let i = y * side + x, d = picture.y[i] - next[i]
                    sums[Int(sites[i])] += Double(d * d / v[i])
                    counts[Int(sites[i])] += 1
                }
            }
        }
        return (0..<4).map { Float(sums[$0] / counts[$0]) }
    }

    /// The tables of the picture a Bayer demosaic hands the colour's reduction (`Demosaic.Colour`):
    /// its two fine levels and the coarse levels of its small picture, noise on one colour's samples
    /// at a time. `side` and `margin` are that picture's, half the mosaic's; `coarseSide` is the
    /// mosaic's and `coarseMargin` the small picture's.
    static func sites(
        side: Int = NoiseCalibration.side, margin: Int = NoiseCalibration.margin, coarseSide: Int = NoiseCalibration.coarseSide,
        coarseMargin: Int = NoiseCalibration.coarseMargin
    ) -> NoiseReduction.Tables {
        let levels = NoiseReduction.fineLevels - 1, coarseLevels = NoiseReduction.coarseLevels
        var detail = [[SIMD3<Float>]](repeating: [SIMD3<Float>](repeating: .zero, count: 3), count: levels), difference = detail
        var coarseDetail = [[SIMD3<Float>]](repeating: [SIMD3<Float>](repeating: .zero, count: 3), count: coarseLevels), coarseDifference = coarseDetail
        let mean: Float = 0.25, sigma: Float = 0.004
        for colour in 0..<3 {
            var deviation = SIMD3<Float>.zero
            deviation[colour] = sigma
            let picture = cells(side: side * 2, mean: SIMD3(repeating: mean), deviation: deviation, seed: UInt64(21 + colour))
            var planes = [picture.y, picture.c1, picture.c2]
            for j in 0..<levels {
                let next = NoiseReductionPicture.smooth(planes, width: side, height: side, spacing: 1 << j)
                for k in 0..<3 {
                    difference[j][k][colour] = NoiseReductionPicture.differenceVariance(planes[k], width: side, height: side, spacing: 1 << j, margin: margin) / (sigma * sigma)
                    let d = zip(planes[k], next[k]).map { $0 - $1 }
                    detail[j][k][colour] = NoiseReductionPicture.meanSquare(d, width: side, height: side, margin: margin) / (sigma * sigma)
                }
                planes = next
            }
            let small = cells(side: coarseSide, mean: SIMD3(repeating: mean), deviation: deviation, seed: UInt64(27 + colour)).small(scale: 2)
            planes = [small.y, small.c1, small.c2]
            for j in 0..<coarseLevels {
                let next = NoiseReductionPicture.smooth(planes, width: small.width, height: small.height, spacing: 1 << j)
                for k in 0..<3 {
                    coarseDifference[j][k][colour] =
                        NoiseReductionPicture.differenceVariance(planes[k], width: small.width, height: small.height, spacing: 1 << j, margin: coarseMargin)
                        / (sigma * sigma)
                    let d = zip(planes[k], next[k]).map { $0 - $1 }
                    coarseDetail[j][k][colour] = NoiseReductionPicture.meanSquare(d, width: small.width, height: small.height, margin: coarseMargin) / (sigma * sigma)
                }
                planes = next
            }
        }
        return NoiseReduction.Tables(detail: detail, difference: difference, site: [], finest: [], coarseDetail: coarseDetail, coarseDifference: coarseDifference)
    }

    /// The picture of the cells' colour differences (`Demosaic.Colour`) of a flat RGGB mosaic of
    /// `mean` with Gaussian noise of `deviation` per colour, `side` photosites a side.
    static func cells(side: Int, mean: SIMD3<Float>, deviation: SIMD3<Float>, seed: UInt64) -> NoiseReductionPicture {
        var picture: NoiseReductionPicture?
        let step = Demosaic.Colour { start in
            picture = start
            return start
        }
        _ = Demosaic.bayer(mosaic(side: side, mean: mean, deviation: deviation, seed: seed), width: side, height: side, cfa: rggb, colour: step)
        return picture!
    }

    /// A flat RGGB mosaic of `mean` with Gaussian noise of `deviation` per colour.
    static func mosaic(side: Int, mean: SIMD3<Float>, deviation: SIMD3<Float>, seed: UInt64) -> [Float] {
        var random = Gaussian(seed: seed)
        var mosaic = [Float](repeating: 0, count: side * side)
        for y in 0..<side {
            for x in 0..<side {
                let c = rggb.color(x, y)
                mosaic[y * side + x] = mean[c] + deviation[c] * random.next()
            }
        }
        return mosaic
    }

    static let rggb = ColorFilterArray(rows: 2, columns: 2, colors: [0, 1, 1, 2])

    /// A flat picture of `mean` with Gaussian noise of `deviation` per colour: on the samples of an
    /// RGGB mosaic, then demosaiced on the curve of `knee`, or on three planes; at `scale` w > 1,
    /// averaged over w × w blocks (`side` is the whole picture's).
    static func flat(
        bayer: Bool, side: Int, mean: SIMD3<Float>, deviation: SIMD3<Float>, seed: UInt64, knee: Float = Demosaic.knee, scale w: Int = 1
    ) -> NoiseReductionPicture {
        let n = side * side
        var rgb: [Float]
        if bayer {
            rgb = Demosaic.bayer(mosaic(side: side, mean: mean, deviation: deviation, seed: seed), width: side, height: side, cfa: rggb, knee: knee)
        } else {
            var random = Gaussian(seed: seed)
            rgb = [Float](repeating: 0, count: n * 3)
            for i in 0..<n { for c in 0..<3 { rgb[i * 3 + c] = mean[c] + deviation[c] * random.next() } }
        }
        if w > 1 { return NoiseReductionPicture(blocksOf: rgb, width: side, height: side, scale: w, origin: (0, 0)) }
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

    /// Every table, by the name `NoiseReduction.Tables.for(bayer:scale:)` reads it by.
    static func all() -> [(name: String, tables: NoiseReduction.Tables)] {
        var out: [(name: String, tables: NoiseReduction.Tables)] = []
        for w in [1, 2, 4] {
            let suffix = w == 1 ? "" : "\(w)"
            out.append(("bayer" + suffix, tables(bayer: true, scale: w)))
            out.append(("planes" + suffix, tables(bayer: false, scale: w)))
        }
        out.append(("sites", sites()))
        return out
    }

    static func source(_ tables: [(name: String, tables: NoiseReduction.Tables)]) -> String {
        func f(_ x: Float) -> String { String(format: "%.5g", Double(x)) }
        func v(_ x: SIMD3<Float>) -> String { "SIMD3(\(f(x[0])), \(f(x[1])), \(f(x[2])))" }
        func levels(_ a: [[SIMD3<Float>]]) -> String { a.map { "            [" + $0.map(v).joined(separator: ", ") + "]," }.joined(separator: "\n") }
        func table(_ t: NoiseReduction.Tables, _ name: String) -> String {
            var s = "    static let \(name) = Tables(\n"
            s += "        detail: [\n" + levels(t.detail) + "\n        ],\n"
            s += "        difference: [\n" + levels(t.difference) + "\n        ],\n"
            s += "        site: [" + t.site.map(v).joined(separator: ", ") + "],\n"
            s += "        finest: [" + t.finest.map(f).joined(separator: ", ") + "],\n"
            s += "        coarseDetail: [\n" + levels(t.coarseDetail) + "\n        ],\n"
            s += "        coarseDifference: [\n" + levels(t.coarseDifference) + "\n        ])\n"
            return s
        }
        return """
            // Generated by NoiseCalibration (UPDATE_NOISE_TABLES=1 swift test --filter NoiseReductionTests/testTables).
            // Don't edit: regenerate after changing the demosaic or the noise reduction.

            extension NoiseReduction.Tables {
                typealias Tables = NoiseReduction.Tables

            \(tables.map { table($0.tables, $0.name) }.joined(separator: "\n"))}

            """
    }
}

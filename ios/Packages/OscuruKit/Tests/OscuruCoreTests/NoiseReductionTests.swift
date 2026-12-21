import Foundation
import XCTest

@testable import OscuruCore

final class NoiseReductionTests: XCTestCase {
    /// The small picture's pyramid is the à trous levels at full size followed by the blocks'
    /// means, away from the edges (where each size extends its own nearest pixel).
    func testTheSmallPicturesPyramidIsTheLevelsAveragedOverBlocks() {
        var random = SystemRandomNumberGenerator()
        for (w, width, height) in [(1, 75, 62), (2, 41, 38), (4, 23, 19)] {
            func plane() -> [Float] { (0..<(width * height)).map { _ in Float.random(in: 0...1, using: &random) } }
            let picture = NoiseReductionPicture(width: width, height: height, y: plane(), c1: plane(), c2: plane())
            let small = picture.small(scale: w)
            var planes = [picture.y, picture.c1, picture.c2]
            for j in 0..<(NoiseReduction.fineLevels - NoiseReduction.firstLevel(w)) {
                planes = NoiseReductionPicture.smooth(planes, width: width, height: height, spacing: 1 << j)
            }
            let f = NoiseReduction.coarseFactor / w, reach = NoiseReduction.smallReach(w)
            XCTAssertEqual(small.width, (width + f - 1) / f)
            XCTAssertEqual(small.height, (height + f - 1) / f)
            var compared = 0
            for by in 0..<small.height {
                for bx in 0..<small.width where bx * f >= reach && by * f >= reach && (bx + 1) * f + reach <= width && (by + 1) * f + reach <= height {
                    for (k, plane) in planes.enumerated() {
                        var sum: Float = 0
                        for y in (by * f)..<((by + 1) * f) { for x in (bx * f)..<((bx + 1) * f) { sum += plane[y * width + x] } }
                        let got = [small.y, small.c1, small.c2][k][by * small.width + bx]
                        XCTAssertEqual(got, sum / Float(f * f), accuracy: 1e-5)
                    }
                    compared += 1
                }
            }
            XCTAssertGreaterThan(compared, 4)
        }
    }

    func testDenoisingExtendsTheNearestSampleAtEveryScale() {
        typealias Plane = NoiseReductionPicture
        XCTAssertEqual(Plane.tapIndices(1, spacing: 8), [0, 0, 0, 0, 0])
        XCTAssertEqual(Plane.neighbourIndices(2, spacing: 4), [0, 0, 1, 0, 1, 1])
        let taps = Plane.tapIndices(5, spacing: 2)
        XCTAssertEqual(Array(taps.prefix(5)), [0, 0, 0, 2, 4])
        XCTAssertEqual(Array(taps.suffix(5)), [0, 2, 4, 4, 4])
        XCTAssertEqual(Array(taps[10..<15]), [0, 0, 2, 4, 4])
    }

    /// A lattice has every pixel a step apart from the picture's first, and its last.
    func testALatticeHasEveryPixelAStepApartAndTheLast() {
        let width = 10, height = 7
        let plane = (0..<(width * height)).map { Float($0 % width) + 100 * Float($0 / width) }
        let one = NoiseReductionPicture.Lattice(planes: [plane], width: width, height: height, step: 1)
        let two = one.on(2), four = one.on(4)
        XCTAssertEqual([two.width, two.height, two.step], [6, 4, 2])
        XCTAssertEqual(Array(two.planes[0].prefix(6)), [0, 2, 4, 6, 8, 9])
        XCTAssertEqual([four.width, four.height, four.step], [4, 3, 4])
        XCTAssertEqual(Array(four.planes[0].suffix(4)), [600, 604, 608, 609])
        // Between its places a lattice goes linearly; the place past the edge counts as a whole step away.
        let back = four.everywhere(width: width, height: height)[0]
        for y in 0...4 { for x in 0...8 { XCTAssertEqual(back[y * width + x], plane[y * width + x], accuracy: 1e-4) } }
        XCTAssertEqual(back[9], 8.25, accuracy: 1e-5)
        XCTAssertEqual(one.everywhere(width: width, height: height)[0], plane)
    }

    /// On its lattice a level is the level made at every pixel: away from the picture's edges the
    /// pixels four apart come out as they do with every level made everywhere.
    func testLevelsOnTheirLatticesAreTheLevelsMadeEverywhereThere() {
        var random = SystemRandomNumberGenerator()
        let width = 164, height = 150, margin = 64
        func plane(_ level: Float) -> [Float] { (0..<(width * height)).map { _ in level + Float.random(in: -0.02...0.02, using: &random) } }
        let picture = NoiseReductionPicture(width: width, height: height, y: plane(0.3), c1: plane(0), c2: plane(0))
        let model = Self.iso3200, tables = NoiseReduction.Tables.for(bayer: false)
        let p = NoiseReduction.Parameters(Self.settings(luminance: 60, color: 40))
        let levels = NoiseReduction.fineLevels
        func luma(lattices: Bool) -> [Float] {
            NoiseReductionPicture.reduceLuma(
                picture.y, levels: levels, means: picture.means(levels, lattices: lattices), detail: tables.detail, difference: tables.difference,
                range: p.lumaRange, bars: Array(p.lumaBars.prefix(levels)), amount: p.lumaAmount, power: p.lumaPower, model: model, width: width,
                height: height
            ).reduced
        }
        func colour(lattices: Bool) -> ([Float], [Float]) {
            NoiseReductionPicture.reduceChroma(
                picture.c1, picture.c2, guide: picture.y, levels: levels, means: picture.means(levels, lattices: lattices), detail: tables.detail,
                difference: tables.difference, rangeLuma: p.chromaRangeLuma, rangeColour: p.chromaRangeColour, bars: Array(p.chromaBars.prefix(levels)),
                amount: p.chromaAmount, power: p.chromaPower, model: model, width: width, height: height)
        }
        let everywhere = [luma(lattices: false), colour(lattices: false).0, colour(lattices: false).1]
        let onLattices = [luma(lattices: true), colour(lattices: true).0, colour(lattices: true).1]
        for k in 0..<3 {
            var between: Float = 0
            for y in margin..<(height - margin) {
                for x in margin..<(width - margin) {
                    let i = y * width + x
                    if x % 4 == 0, y % 4 == 0 {
                        XCTAssertEqual(onLattices[k][i], everywhere[k][i], accuracy: 2e-6, "plane \(k), (\(x), \(y))")
                    } else {
                        between = Swift.max(between, Swift.abs(onLattices[k][i] - everywhere[k][i]))
                    }
                }
            }
            // Between them a pixel takes the levels from the lattice pixels around it.
            XCTAssertGreaterThan(between, 1e-5, "plane \(k)")
            XCTAssertLessThan(between, 0.02, "plane \(k)")
        }
    }

    /// What a level made on a lattice takes from a pixel: on a lattice pixel the level's own
    /// detail; where the lattice pixels around are like it, the pixel less the level between them;
    /// and nothing where none is like it.
    func testAPixelTakesALatticeLevelOnlyFromPixelsLikeIt() {
        typealias Picture = NoiseReductionPicture
        let width = 33, height = 29
        var random = SystemRandomNumberGenerator()
        let shown: [Float] = (0..<(width * height)).map { _ in Float.random(in: 0.2...0.4, using: &random) }
        let from = Picture.Lattice(planes: [shown], width: width, height: height, step: 1).on(4)
        // The level after: a ramp, which Catmull–Rom brings back as it is.
        func ramp(_ x: Int, _ y: Int) -> Float { 0.1 + 0.003 * Float(x) + 0.002 * Float(y) }
        let to: [Float] = (0..<(from.width * from.height)).map { ramp(4 * ($0 % from.width), 4 * ($0 / from.width)) }
        func taken(_ shown: [Float], variance: Float) -> [Float] {
            Picture.returned(
                shown, from: from.planes[0], to: to, lattice: from, rangeVariance: [Float](repeating: variance, count: width * height), range: 3, width: width,
                height: height)
        }
        let alike = taken(shown, variance: 1e6), noisy = taken(shown, variance: 1e-4)
        for y in 4...24 {
            for x in 4...28 {
                let i = y * width + x
                XCTAssertEqual(alike[i], shown[i] - ramp(x, y), accuracy: 1e-5)
                if x % 4 == 0, y % 4 == 0 { XCTAssertEqual(noisy[i], shown[i] - ramp(x, y), accuracy: 1e-6) }
            }
        }
        var apart = shown
        let lone = 13 * width + 14
        apart[lone] = 5
        XCTAssertEqual(taken(apart, variance: 1e-4)[lone], 0, accuracy: 1e-12)
    }

    /// The fine levels reach no farther than `fineReach` says: a pixel changed moves the results
    /// that far around it at most, wherever it lies among the lattices.
    func testTheFineLevelsReachNoFartherThanTheirReach() {
        XCTAssertEqual([1, 2, 4].map { NoiseReduction.fineReach($0) }, [58, 22, 8])
        let p = NoiseReduction.Parameters(Self.settings(luminance: 60, color: 40))
        for w in [1, 2, 4] {
            let reach = NoiseReduction.fineReach(w), side = (2 * reach + 48) / 4 * 4
            let (rgb, model) = Self.flat(level: 0.05, side: side, seed: 3)
            let picture = NoiseReductionPicture(rgb, width: side, height: side)
            let tables = NoiseReduction.Tables.for(bayer: true, scale: w)
            let sites = w == 1 ? NoiseReductionPicture.sites(NoiseCalibration.rggb, width: side, height: side) : nil
            func reduced(_ picture: NoiseReductionPicture) -> NoiseReductionPicture {
                var out = picture
                out.reduceFine(p, model: model, tables: tables, sites: sites, first: NoiseReduction.firstLevel(w))
                return out
            }
            let before = reduced(picture)
            var farthest = 0
            for (dx, dy) in [(0, 0), (1, 2), (3, 1), (2, 3), (-1, -3)] {
                let cx = side / 2 / 4 * 4 + dx, cy = side / 2 / 4 * 4 + dy
                var changed = picture
                changed.y[cy * side + cx] += 0.02
                changed.c1[cy * side + cx] += 0.01
                changed.c2[cy * side + cx] -= 0.01
                let after = reduced(changed)
                var beyond = 0
                for y in 0..<side {
                    for x in 0..<side {
                        let i = y * side + x, distance = Swift.max(Swift.abs(x - cx), Swift.abs(y - cy))
                        guard after.y[i] != before.y[i] || after.c1[i] != before.c1[i] || after.c2[i] != before.c2[i] else { continue }
                        farthest = Swift.max(farthest, distance)
                        if distance > reach { beyond += 1 }
                    }
                }
                XCTAssertEqual(beyond, 0, "scale \(w), a change at (\(dx), \(dy)) from a lattice pixel")
            }
            // Most of the way the change does arrive (the last steps go through gains and weights
            // it moves by less than a float holds).
            XCTAssertGreaterThan(farthest, reach / 2, "scale \(w)")
        }
    }

    /// The tables are what the demosaic and the transforms do to noise: regenerated with
    /// UPDATE_NOISE_TABLES=1, otherwise measured again on smaller pictures (at every working scale)
    /// and must agree.
    func testTables() throws {
        if ProcessInfo.processInfo.environment["UPDATE_NOISE_TABLES"] == "1" {
            let source = NoiseCalibration.source(NoiseCalibration.all())
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/OscuruCore/Raw/NoiseReductionTables.swift")
            try source.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        // The picture of a Bayer mosaic's cells' colour differences, on smaller pictures.
        let sites = NoiseCalibration.sites(side: 256, margin: 32, coarseSide: 1024, coarseMargin: 40), storedSites = NoiseReduction.Tables.sites
        XCTAssertEqual(storedSites.detail.count, NoiseReduction.fineLevels - 1)
        XCTAssertEqual(storedSites.coarseDetail.count, NoiseReduction.coarseLevels)
        for j in 0..<storedSites.detail.count {
            for k in 0..<3 {
                for c in 0..<3 where storedSites.detail[j][k][c] > 0.01 {
                    XCTAssertEqual(sites.detail[j][k][c], storedSites.detail[j][k][c], accuracy: 0.12 * storedSites.detail[j][k][c], "sites detail \(j) \(k) \(c)")
                    XCTAssertEqual(
                        sites.difference[j][k][c], storedSites.difference[j][k][c], accuracy: 0.12 * storedSites.difference[j][k][c],
                        "sites difference \(j) \(k) \(c)")
                }
            }
        }
        for j in 0..<3 {
            for k in 0..<3 {
                for c in 0..<3 where storedSites.coarseDetail[j][k][c] > 1e-4 {
                    XCTAssertEqual(
                        sites.coarseDetail[j][k][c], storedSites.coarseDetail[j][k][c], accuracy: 0.2 * storedSites.coarseDetail[j][k][c],
                        "sites coarse detail \(j) \(k) \(c)")
                    XCTAssertEqual(
                        sites.coarseDifference[j][k][c], storedSites.coarseDifference[j][k][c], accuracy: 0.2 * storedSites.coarseDifference[j][k][c],
                        "sites coarse difference \(j) \(k) \(c)")
                }
            }
        }
        for w in [1, 2, 4] {
            for bayer in [true, false] {
                let stored = NoiseReduction.Tables.for(bayer: bayer, scale: w)
                let (detail, difference, site) = NoiseCalibration.plain(bayer: bayer, side: w == 1 ? 384 : 256, margin: w == 1 ? 64 : 32, scale: w)
                XCTAssertEqual(detail.count, NoiseReduction.fineLevels - NoiseReduction.firstLevel(w))
                XCTAssertEqual(stored.detail.count, detail.count)
                for j in 0..<detail.count {
                    for k in 0..<3 {
                        for c in 0..<3 where stored.detail[j][k][c] > 0.01 {
                            XCTAssertEqual(detail[j][k][c], stored.detail[j][k][c], accuracy: 0.12 * stored.detail[j][k][c], "\(w) detail \(j) \(k) \(c)")
                            XCTAssertEqual(
                                difference[j][k][c], stored.difference[j][k][c], accuracy: 0.12 * stored.difference[j][k][c], "\(w) difference \(j) \(k) \(c)")
                        }
                    }
                }
                XCTAssertEqual(site.count, stored.site.count)
                for s in 0..<site.count { for c in 0..<3 where stored.site[s][c] > 0.01 { XCTAssertEqual(site[s][c], stored.site[s][c], accuracy: 0.1 * stored.site[s][c]) } }
                // The coarse levels' first three, on a smaller picture.
                let (coarseDetail, coarseDifference) = NoiseCalibration.coarse(bayer: bayer, side: 1024, margin: 40, scale: w)
                for j in 0..<3 {
                    for k in 0..<3 {
                        for c in 0..<3 where stored.coarseDetail[j][k][c] > 1e-4 {
                            XCTAssertEqual(
                                coarseDetail[j][k][c], stored.coarseDetail[j][k][c], accuracy: 0.2 * stored.coarseDetail[j][k][c], "\(w) coarse detail \(j) \(k) \(c)")
                            XCTAssertEqual(
                                coarseDifference[j][k][c], stored.coarseDifference[j][k][c], accuracy: 0.2 * stored.coarseDifference[j][k][c],
                                "\(w) coarse difference \(j) \(k) \(c)")
                        }
                    }
                }
            }
        }
    }

    /// At a working scale, the reduction changes each block's pixels alike (so blocks of a
    /// development at 1/k made of whole blocks see the reduction of the averaged picture), and takes
    /// noise away.
    func testAReductionAtAWorkingScaleChangesWholeBlocks() {
        let width = 61, height = 46
        let p = NoiseReduction.Parameters(Self.settings(luminance: 60, color: 40))
        for (w, origin, bayer) in [(2, (-1, 0), true), (4, (-3, -2), true), (4, (0, -1), false)] {
            let (start, model) = Self.flat(level: 0.01, side: 64, seed: 5)
            var rgb = [Float](repeating: 0, count: width * height * 3)
            for y in 0..<height { for x in 0..<width { for c in 0..<3 { rgb[(y * width + x) * 3 + c] = start[(y * 64 + x) * 3 + c] } } }
            var out = rgb
            NoiseReduction.apply(&out, width: width, height: height, bayer: bayer, model: model, parameters: p, scale: w, origin: origin)
            func block(_ x: Int, _ y: Int) -> Int { ((y - origin.1) / w) * 1000 + (x - origin.0) / w }
            var change: [Int: SIMD3<Float>] = [:]
            var moved: Float = 0
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 3
                    let d = SIMD3(out[i] - rgb[i], out[i + 1] - rgb[i + 1], out[i + 2] - rgb[i + 2])
                    moved = Swift.max(moved, Swift.max(Swift.abs(d.x), Swift.abs(d.y), Swift.abs(d.z)))
                    if let first = change[block(x, y)] {
                        for c in 0..<3 { XCTAssertEqual(d[c], first[c], accuracy: 1e-6, "scale \(w), (\(x), \(y))") }
                    } else {
                        change[block(x, y)] = d
                    }
                }
            }
            XCTAssertGreaterThan(moved, 1e-3, "scale \(w)")
        }
    }

    func testAmplifiedBlueGrainOnlyAffectsFinestBlueSites() {
        let n = 64
        let sites = NoiseReductionPicture.sites(NoiseCalibration.rggb, width: 8, height: 8)
        func run(_ blue: Float, amplitude: Float = 0.003, amount: Float = 0.5) -> [Float] {
            // Fixed site variances isolate the gain from the guide and the energy estimate.
            let model = NoiseReduction.Model(scale: SIMD3(1, 1, blue), offset: .zero)
            let start: [Float] = (0..<n).map { $0.isMultiple(of: 2) ? 0.5 + amplitude : 0.5 - amplitude }
            return NoiseReductionPicture.reduceLuma(
                start, levels: 1, means: [], detail: [], difference: [], range: 1000, bars: [1],
                amount: amount, power: 1, model: model, width: 8, height: 8,
                finest: (Array(repeating: 1e-6, count: n), sites, [1, 1, 1, 1])).detail
        }
        let equal = run(1), warm = run(2)
        XCTAssertEqual(run(0.5), equal)
        XCTAssertEqual(run(2, amount: 0), run(1, amount: 0))
        for i in sites.indices {
            if sites[i] == 3 {
                XCTAssertLessThan(abs(warm[i]), 0.7 * abs(equal[i]))
            } else {
                XCTAssertEqual(warm[i], equal[i])
            }
        }
        let edge = run(1, amplitude: 0.1), protected = run(2, amplitude: 0.1)
        XCTAssertGreaterThan(abs(protected[9]), 0.99 * abs(edge[9]))
    }

    func testFinestGrainSuppressionUsesTheSiteAndMeasuredNoise() {
        let cool = NoiseReduction.Model(scale: SIMD3(3, 1, 1.8) * 0.001, offset: .zero)
        let both = NoiseReduction.Model(scale: SIMD3(2, 1, 2) * 0.001, offset: .zero)
        let quiet = NoiseReduction.Model(scale: cool.scale / 10, offset: .zero)
        XCTAssertEqual(quiet.siteSuppression(amount: 1), .zero)
        XCTAssertEqual(cool.siteSuppression(amount: 0), .zero)
        for model in [cool, both] {
            let s = model.siteSuppression(amount: 1)
            XCTAssertGreaterThan(s.x, 0)
            XCTAssertGreaterThan(s.w, 0)
            XCTAssertEqual(s.y, 0)
            XCTAssertEqual(s.z, 0)
            XCTAssertLessThanOrEqual(s.max(), 0.55)
        }
        let s = cool.siteSuppression(amount: 0.5)
        XCTAssertGreaterThan(s.x, s.w)
        XCTAssertEqual(s.x, 0.425, accuracy: 1e-6)
    }

    func testRejectedBlueAffectsBrightnessOnlyWithAmplifiedBlueAndColourReduction() {
        func weight(_ blue: Float?, color: Double = 25, luma: Double = 0) -> Float {
            let noise = blue.map { NoiseReduction.Model(scale: SIMD3(1, 1, $0) * 0.001, offset: .zero) }
            return NoiseReduction.Parameters(Self.settings(luminance: luma, color: color), bayerNoise: noise).blueDetailWeight
        }
        XCTAssertEqual(weight(nil), 0)
        XCTAssertEqual(weight(1), 0)
        XCTAssertEqual(weight(0.5), 0)
        XCTAssertEqual(weight(3, color: 0), 0)
        XCTAssertEqual(weight(1.2), 0.0625, accuracy: 1e-6)
        XCTAssertEqual(weight(3), 0.125)
        XCTAssertLessThan(weight(3, luma: 25), weight(3))
        XCTAssertGreaterThanOrEqual(weight(3, luma: 100), 0)
    }

    func testBlueCorrectionLeavesRetainedEdgesAndColourDifferencesAlone() {
        var picture = NoiseReductionPicture([0.25, 0.5, 0.75, 0.25, 0.5, 0.25, 0.25, 0.5, 1], width: 3, height: 1)
        let before = picture
        picture.c2 = [0, 0, before.c2[2]]
        picture.removeBlueDetail(from: before.c2, weight: 0.125)
        XCTAssertEqual(picture.y, [before.y[0] - 0.03125, before.y[1] + 0.03125, before.y[2]])
        XCTAssertEqual(picture.c1, before.c1)
        XCTAssertEqual(picture.c2, [0, 0, before.c2[2]])
    }

    func testReadNoiseResponseNeedsAmplifiedBlueAndMeasuredReadNoise() {
        let warm = Self.iso3200
        let daylight = NoiseReduction.Model(scale: SIMD3(0.002, 0.001, 0.001), offset: warm.offset)
        func weight(_ noise: NoiseReduction.Model?, _ gain: Float, color: Double = 25) -> Float {
            NoiseReduction.Parameters(Self.settings(luminance: 0, color: color), bayerNoise: noise, baselineGain: gain).shadowWeights.x
        }
        XCTAssertEqual(weight(nil, 32), 0)
        XCTAssertEqual(weight(daylight, 32), 0)
        XCTAssertEqual(weight(warm, 1), 0)
        XCTAssertEqual(weight(warm, .infinity), 0)
        XCTAssertEqual(weight(warm, 32, color: 0), 0)
        XCTAssertGreaterThan(weight(warm, 32, color: 1), 0)
        XCTAssertLessThan(weight(warm, 32, color: 1), weight(warm, 32))
        XCTAssertGreaterThan(weight(warm, 10), 0)
        XCTAssertLessThan(weight(warm, 10), 1)
        XCTAssertEqual(weight(warm, 32), 1)
    }

    func testShotAndReadResponsesShareABoundedWeight() {
        let daylight = NoiseReduction.Model(scale: SIMD3(3, 1, 1) * 0.001, offset: .zero)
        let warm = NoiseReduction.Model(scale: SIMD3(1, 1, 3) * 0.001, offset: Self.iso3200.offset)
        func weights(_ model: NoiseReduction.Model?, gain: Float = 1, color: Double = 25) -> SIMD2<Float> {
            NoiseReduction.Parameters(Self.settings(luminance: 0, color: color), bayerNoise: model, baselineGain: gain).shadowWeights
        }
        XCTAssertEqual(weights(nil), .zero)
        XCTAssertEqual(weights(daylight, color: 0), .zero)
        XCTAssertEqual(weights(daylight), SIMD2(0, 1))
        XCTAssertEqual(weights(warm, gain: 32), SIMD2(1, 0))
        for g in 1...32 {
            let w = weights(warm, gain: Float(g))
            XCTAssertGreaterThanOrEqual(w.min(), 0)
            XCTAssertEqual(w.x + w.y, 1, accuracy: 1e-6)
        }
        let input: [Float] = [0.001, 0.001, 0.001]
        var picture = NoiseReductionPicture(input, width: 1, height: 1)
        picture.applyShadowResponse(daylight, weights: weights(daylight))
        var result = input
        picture.write(&result)
        XCTAssertEqual(result[1], result[2], accuracy: 1e-7)
        XCTAssertLessThan(result[0], result[1])
        XCTAssertGreaterThan(result[0], 0.7 * input[0])
    }

    func testShadowResponsePreservesBlackAndPositiveDetail() {
        let levels: [Float] = [0, 1e-6, 0.0001, 0.001, 0.01, 0.1, 1]
        for blue: Float in [0, 0.1, 1, 10] {
            let input = levels.flatMap { [$0 * 0.5, $0, $0 * blue] }
            var picture = NoiseReductionPicture(input, width: levels.count, height: 1)
            picture.applyShadowResponse(Self.iso3200, weights: SIMD2(1, 0))
            var result = input
            picture.write(&result)
            for i in levels.indices {
                let red = result[3 * i], green = result[3 * i + 1], b = result[3 * i + 2]
                XCTAssertEqual(red, 0.5 * green, accuracy: 1e-6)
                XCTAssertGreaterThanOrEqual(green, 0.7999 * levels[i])
                XCTAssertGreaterThanOrEqual(b, 0.70 * blue * levels[i] - 1e-7)
                XCTAssertLessThanOrEqual(b, blue * green + 1e-6)
                if i == 0 {
                    XCTAssertEqual([red, green, b], [0, 0, 0])
                } else {
                    XCTAssertGreaterThan(green, result[3 * i - 2])
                    if blue > 0 { XCTAssertGreaterThan(b, result[3 * i - 1]) }
                }
            }
        }
    }

    func testDemosaicProtectsGreenFromAmplifiedBlueWithoutChangingMeasuredSamples() {
        let w = 17, n = w * w
        let blue = 7 * w + 7
        let noise = NoiseReduction.Model(scale: .zero, offset: SIMD3(1e-6, 1e-6, 9e-6))
        for value: Float in [0.02, 0.023, 0.8] {
            var mosaic = [Float](repeating: 0.02, count: n)
            mosaic[blue] = value
            let reference = Demosaic.bayer(mosaic, width: w, height: w, cfa: NoiseCalibration.rggb)
            let result = Demosaic.bayer(
                mosaic, width: w, height: w, cfa: NoiseCalibration.rggb, greenBlend: SIMD2(0, 2.0 / 3), noise: noise)
            for i in 0..<n {
                let c = NoiseCalibration.rggb.color(i % w, i / w)
                XCTAssertEqual(result[3 * i + c], mosaic[i], accuracy: 1e-6)
            }
            let g = result[3 * blue + 1], before = reference[3 * blue + 1]
            if value == 0.02 { XCTAssertEqual(g, value, accuracy: 1e-6) }
            else if value < 0.03 { XCTAssertLessThan(abs(g - 0.02), 0.5 * abs(before - 0.02)) }
            else { XCTAssertLessThan(abs(g - before), 0.01 * abs(before - 0.02)) }
        }
    }

    func testOffChangesNothing() {
        let side = 64
        let (mosaic, rgb, model) = Self.flatMosaic(level: 0.01, side: side)
        XCTAssertEqual(Self.reduced(mosaic, side: side, model: model, luminance: 0, color: 0), rgb)
    }

    /// A colour step that hands back what it was given leaves the demosaic's picture (but for the
    /// colour of its two outermost pixels), on sensors of even and odd sizes and every layout; and the picture it is given is each cell's red less
    /// the green made at its red photosite, and the same for blue.
    func testAColourStepThatChangesNothingLeavesTheDemosaic() {
        for (width, height, colors) in [(64, 48, [0, 1, 1, 2]), (63, 47, [1, 0, 2, 1]), (62, 49, [2, 1, 1, 0]), (61, 48, [1, 2, 0, 1])] {
            let cfa = ColorFilterArray(rows: 2, columns: 2, colors: colors)
            var random = NoiseCalibration.Gaussian(seed: 13)
            let mosaic = (0..<(width * height)).map { i in 0.05 + 0.04 * Float(i % width) / Float(width) + 0.004 * random.next() }
            let plain = Demosaic.bayer(mosaic, width: width, height: height, cfa: cfa)
            var cells: NoiseReductionPicture?
            let same = Demosaic.bayer(
                mosaic, width: width, height: height, cfa: cfa,
                colour: Demosaic.Colour { start in
                    cells = start
                    return start
                })
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 3
                    XCTAssertEqual(same[i] + 2 * same[i + 1] + same[i + 2], plain[i] + 2 * plain[i + 1] + plain[i + 2], accuracy: 4e-6)
                    // The two outermost pixels' colour comes in part from differences beyond the
                    // picture: the plain demosaic makes those from the continued mosaic, the step's
                    // are its own at the edge.
                    guard x > 1, y > 1, x < width - 2, y < height - 2 else { continue }
                    for c in 0..<3 { XCTAssertEqual(same[i + c], plain[i + c], accuracy: 2e-6) }
                }
            }
            let start = cells!
            XCTAssertEqual(start.width, (width + 1) / 2)
            XCTAssertEqual(start.height, (height + 1) / 2)
            for cy in 0..<(height / 2) {
                for cx in 0..<(width / 2) {
                    for dy in 0..<2 {
                        for dx in 0..<2 where cfa.color(dx, dy) != 1 {
                            let x = 2 * cx + dx, y = 2 * cy + dy, i = (y * width + x) * 3
                            let difference = cfa.color(dx, dy) == 0 ? start.c1[cy * start.width + cx] : start.c2[cy * start.width + cx]
                            XCTAssertEqual(difference, mosaic[y * width + x] - plain[i + 1], accuracy: 2e-6)
                        }
                    }
                }
            }
        }
    }

    /// The colour's reduction inside the demosaic takes the colour noise and leaves every pixel's
    /// luminance what the plain demosaic gives.
    func testColourReducedInsideTheDemosaicKeepsTheLuminance() {
        let side = 192
        let (mosaic, rgb, model) = Self.flatMosaic(level: 0.02, side: side)
        let out = Self.reduced(mosaic, side: side, model: model, luminance: 0, color: 50)
        for i in 0..<(side * side) {
            XCTAssertEqual(out[i * 3] + 2 * out[i * 3 + 1] + out[i * 3 + 2], rgb[i * 3] + 2 * rgb[i * 3 + 1] + rgb[i * 3 + 2], accuracy: 2e-6)
        }
        XCTAssertLessThan(Self.deviation(out, side: side).chroma, 0.1 * Self.deviation(rgb, side: side).chroma)
        // The picture's edges are reduced like the rest: no noisy rows or columns left there.
        func edge(_ a: [Float]) -> Float {
            var sum: Float = 0
            for x in 0..<side { for y in [0, 1, side - 2, side - 1] { sum += abs(a[(y * side + x) * 3 + 2] - a[(y * side + x) * 3 + 1]) + abs(a[(x * side + y) * 3 + 2] - a[(x * side + y) * 3 + 1]) } }
            return sum
        }
        XCTAssertLessThan(edge(out), 0.25 * edge(rgb))
    }

    /// The colour's coarse correction is made of cells, each taken at its middle, but a cell's
    /// R − G is sampled at its red photosite and its B − G at its blue one: each is moved that far
    /// before the picture takes it. Sensors of odd sizes and every layout have a correction of the
    /// demosaiced picture's size.
    func testTheColoursCoarseCorrectionIsReadWhereItsCellsWereSampled() {
        typealias Colour = NoiseReduction.DemosaicColour
        let rggb = Colour.shifts(ColorFilterArray(rows: 2, columns: 2, colors: [0, 1, 1, 2]))
        XCTAssertEqual(rggb.c1, SIMD2(-0.5, -0.5))
        XCTAssertEqual(rggb.c2, SIMD2(0.5, 0.5))
        let grbg = Colour.shifts(ColorFilterArray(rows: 2, columns: 2, colors: [1, 0, 2, 1]))
        XCTAssertEqual(grbg.c1, SIMD2(0.5, -0.5))
        XCTAssertEqual(grbg.c2, SIMD2(-0.5, 0.5))
        // A plane that rises by one a block, moved by a block's worth of pixels: each block has
        // the value of the one before; by half a pixel, an eighth less.
        let ramp = (0..<(12 * 8)).map { Float($0 % 12) }
        let correction = NoiseReduction.Correction(width: 12, height: 8, y: ramp, c1: ramp, c2: ramp)
        let block = correction.moved((c1: SIMD2(4, 0), c2: SIMD2(0.5, 0.5)))
        XCTAssertEqual(block.y, ramp)
        for i in ramp.indices where i % 12 > 1 && i % 12 < 10 {
            XCTAssertEqual(block.c1[i], ramp[i] - 1, accuracy: 1e-5)
            XCTAssertEqual(block.c2[i], ramp[i] - 0.125, accuracy: 1e-5)
        }
        for (width, height, colors) in [(64, 48, [0, 1, 1, 2]), (63, 47, [1, 0, 2, 1]), (62, 49, [2, 1, 1, 0]), (61, 50, [1, 2, 0, 1])] {
            let cfa = ColorFilterArray(rows: 2, columns: 2, colors: colors)
            var random = NoiseCalibration.Gaussian(seed: 17)
            let model = NoiseReduction.Model(scale: .zero, offset: SIMD3(repeating: 1e-5))
            let mosaic = (0..<(width * height)).map { _ in 0.05 + 0.003 * random.next() }
            let plain = Demosaic.bayer(mosaic, width: width, height: height, cfa: cfa)
            let out = NoiseReduction.demosaiced(
                mosaic, width: width, height: height, cfa: cfa, model: model, settings: Self.settings(luminance: 0, color: 50))
            var before: Float = 0, after: Float = 0
            for i in 0..<(width * height) {
                XCTAssertEqual(out[i * 3] + 2 * out[i * 3 + 1] + out[i * 3 + 2], plain[i * 3] + 2 * plain[i * 3 + 1] + plain[i * 3 + 2], accuracy: 4e-6)
                before += abs(plain[i * 3] - plain[i * 3 + 1]) + abs(plain[i * 3 + 2] - plain[i * 3 + 1])
                after += abs(out[i * 3] - out[i * 3 + 1]) + abs(out[i * 3 + 2] - out[i * 3 + 1])
            }
            XCTAssertLessThan(after, 0.3 * before)
        }
    }

    func testFineDetailKeepsSaturatedShadowsColouredWithoutTintingNeutralEdges() {
        let model = NoiseReduction.Model(scale: .zero, offset: SIMD3(repeating: 1e-7))
        let detail: [Float] = [0, -0.001, 0.001, 0.1, 0.0001]
        var p = NoiseReductionPicture(
            width: 5, height: 1, y: [0, 0.002, 0.004, 0.103, 0.0031],
            c1: [0, 0.002, 0.002, 0, 0], c2: [0, -0.001, -0.001, 0, 0])
        let original = p
        p.coupleDetail(detail, model: model, amount: 1)
        XCTAssertEqual(p.y[0], 0)
        XCTAssertEqual(p.y[3], original.y[3], accuracy: 1e-6, "preserve a strong edge")
        XCTAssertLessThan(p.y[4], original.y[4], "attenuate noise near a flat level")
        // The two shadow samples share a base R − G to Y ratio of 0.002 / 0.003.
        for i in [1, 2] {
            let before = original.c1[i] / original.y[i]
            let after = p.c1[i] / p.y[i]
            XCTAssertLessThan(abs(after - 2.0 / 3), abs(before - 2.0 / 3))
            XCTAssertEqual(p.c1[i], -2 * p.c2[i], accuracy: 1e-7, "keep the hue")
            XCTAssertLessThanOrEqual(abs(p.c1[i] / original.c1[i] - 1), 0.2)
        }
        for i in [0, 3, 4] {
            XCTAssertEqual(p.c1[i], 0)
            XCTAssertEqual(p.c2[i], 0)
        }
    }

    /// The same colour noise against two levels of light, with equal noise variance.
    /// The dark field has a blue channel near the noise floor. Its speckles should not
    /// be preserved as if they were detail in the bright field.
    func testColourNoiseInDeepShadows() {
        let side = 192
        let (mosaic, _, camera) = Self.flatMosaic(level: 0.003, side: side)
        let model = NoiseReduction.Model(scale: .zero, offset: camera.variance(SIMD3(repeating: 0.003)))
        func reduced(_ offset: Float) -> (y: Float, chroma: Float, plain: Float) {
            let field = mosaic.map { $0 + offset }
            let plain = Demosaic.bayer(field, width: side, height: side, cfa: NoiseCalibration.rggb, knee: Demosaic.knee(for: Self.iso3200))
            let out = Self.reduced(field, side: side, model: model, luminance: 0, color: 25)
            let d = Self.deviation(out, side: side)
            return (d.y, d.chroma, Self.deviation(plain, side: side).y)
        }
        let shadow = reduced(0), light = reduced(0.2)
        XCTAssertLessThan(shadow.chroma, light.chroma * 0.8)
        XCTAssertEqual(shadow.y, shadow.plain, accuracy: 1e-6, "colour reduction must not smooth luminance")
        XCTAssertEqual(light.y, light.plain, accuracy: 1e-6, "colour reduction must not smooth luminance")
    }

    func testNoiseGoesDownWithStrength() {
        let side = 256
        let (mosaic, rgb, model) = Self.flatMosaic(level: 0.004, side: side)
        let before = Self.deviation(rgb, side: side)
        var previous = before
        for strength in [25.0, 50, 75, 100] {
            let out = Self.reduced(mosaic, side: side, model: model, luminance: strength, color: strength)
            let after = Self.deviation(out, side: side)
            XCTAssertLessThan(after.y, previous.y, "luminance at \(strength)")
            // Colour: a flat field's is gone from 25 on (a fortieth of its deviation stays, whatever
            // the strength: what is larger than the coarsest level).
            XCTAssertLessThan(after.chroma, 0.05 * before.chroma, "colour at \(strength)")
            if strength == 50 {
                // At 50 most of it is gone: as Lightroom (the fit), a third of flat luminance noise's
                // deviation stays.
                XCTAssertLessThan(after.y, 0.4 * before.y)
            }
            previous = after
        }
    }

    /// Smoothing must not move the level or the colour of what it smooths, nor tint a neutral.
    func testLevelAndColourKept() {
        let side = 192
        for level: Float in [0.003, 0.05] {
            let (mosaic, rgb, model) = Self.flatMosaic(level: level, side: side)
            let out = Self.reduced(mosaic, side: side, model: model, luminance: 60, color: 50)
            let before = Self.means(rgb, side: side), after = Self.means(out, side: side)
            for c in 0..<3 { XCTAssertEqual(after[c], before[c], accuracy: 0.02 * level, "channel \(c) at \(level)") }
            XCTAssertEqual(after[0], after[1], accuracy: 0.02 * level)
            XCTAssertEqual(after[2], after[1], accuracy: 0.02 * level)
        }
    }

    /// A strong edge stays sharp through strong smoothing.
    func testEdgesKept() {
        let side = 128
        let model = Self.iso3200
        var mosaic = [Float](repeating: 0, count: side * side)
        var random = NoiseCalibration.Gaussian(seed: 3)
        for y in 0..<side {
            for x in 0..<side {
                let level: Float = x < side / 2 ? 0.01 : 0.06
                let c = NoiseCalibration.rggb.color(x, y)
                mosaic[y * side + x] = level + model.variance(SIMD3(repeating: level))[c].squareRoot() * random.next()
            }
        }
        let rgb = Self.reduced(mosaic, side: side, model: model, luminance: 70, color: 50)
        // Column means of luminance across the edge.
        var columns = [Float](repeating: 0, count: side)
        for x in 0..<side {
            for y in 16..<(side - 16) {
                let i = (y * side + x) * 3
                columns[x] += (rgb[i] + 2 * rgb[i + 1] + rgb[i + 2]) / 4 / Float(side - 32)
            }
        }
        let low = columns[side / 2 - 8], high = columns[side / 2 + 8]
        let width = columns.indices.filter { columns[$0] > low + 0.1 * (high - low) && columns[$0] < low + 0.9 * (high - low) }.count
        XCTAssertLessThanOrEqual(width, 3)
        XCTAssertEqual(low, 0.01, accuracy: 0.001)
        XCTAssertEqual(high, 0.06, accuracy: 0.003)
    }

    /// A thin coloured line through grey keeps its colour through the default colour smoothing.
    func testThinColourKept() {
        let side = 128
        let model = Self.iso3200.balanced(SIMD3(repeating: 0.5))  // about ISO 1000
        let (grey, line): (SIMD3<Float>, SIMD3<Float>) = (SIMD3(repeating: 0.1), SIMD3(0.2, 0.06, 0.05))
        var mosaic = [Float](repeating: 0, count: side * side)
        var random = NoiseCalibration.Gaussian(seed: 5)
        for y in 0..<side {
            for x in 0..<side {
                let value = (x == 63 || x == 64) ? line : grey
                let c = NoiseCalibration.rggb.color(x, y)
                mosaic[y * side + x] = value[c] + model.variance(value)[c].squareRoot() * random.next()
            }
        }
        let rgb = Demosaic.bayer(mosaic, width: side, height: side, cfa: NoiseCalibration.rggb, knee: Demosaic.knee(for: model))
        let out = Self.reduced(mosaic, side: side, model: model, luminance: 0, color: 25, knee: Demosaic.knee(for: model))
        func redness(_ a: [Float]) -> Float {
            var sum: Float = 0
            for y in 16..<(side - 16) { for x in 63...64 { sum += a[(y * side + x) * 3] - a[(y * side + x) * 3 + 1] } }
            return sum / Float((side - 32) * 2)
        }
        XCTAssertGreaterThan(redness(out), 0.8 * redness(rgb))
    }

    /// Pictures stored as three planes (linear DNGs) take the same path without Bayer sites.
    func testPlanes() {
        let side = 128
        let variance = Self.iso3200.variance(SIMD3(repeating: 0.01))
        let picture = NoiseCalibration.flat(bayer: false, side: side, mean: SIMD3(repeating: 0.01), deviation: variance.squareRoot(), seed: 11)
        var rgb = [Float](repeating: 0, count: side * side * 3)
        picture.write(&rgb)
        let before = Self.deviation(rgb, side: side)
        var out = rgb
        NoiseReduction.apply(&out, width: side, height: side, model: Self.iso3200, settings: Self.settings(luminance: 50, color: 50))
        let after = Self.deviation(out, side: side)
        XCTAssertLessThan(after.y, 0.3 * before.y)
        XCTAssertLessThan(after.chroma, 0.2 * before.chroma)
    }

    func testFlatPatchesCannotSilenceNoiseInTheRestOfTheFrame() {
        let side = 768
        let levels: [Float] = [0.012, 0.032, 0.063, 0.125, 0.25, 0.5]
        let profile = NoiseModel(scale: 0.00063, offset: 0.00000225)
        func estimate(_ tag: [NoiseModel], flat: (Int, Int) -> Bool) -> NoiseReduction.Model {
            var samples = [Float](repeating: 0, count: side * side)
            var random = NoiseCalibration.Gaussian(seed: 9)
            for y in 0..<side {
                let level = levels[y / 128]
                let sigma = Float(profile.scale * Double(level) + profile.offset).squareRoot()
                for x in 0..<side {
                    samples[y * side + x] = level + (flat(x, y) ? 0 : sigma * random.next())
                }
            }
            let sensor = RawImage(width: side, height: side, planes: 1, samples: samples)
            return NoiseReduction.estimate(sensor, cfa: NoiseCalibration.rggb, profile: tag)
        }
        let model = estimate([profile]) { x, _ in x < side / 4 }
        for c in 0..<3 {
            XCTAssertEqual(model.scale[c], Float(profile.scale), accuracy: 0.0001)
            XCTAssertEqual(model.offset[c], Float(profile.offset), accuracy: 0.0000005)
        }

        // Without a tag the noisy levels must still drive the fit. Make the
        // three dim levels entirely constant and keep noise in the bright ones.
        let measured = estimate([]) { _, y in y < side / 2 }
        for c in 0..<3 {
            XCTAssertEqual(measured.scale[c], Float(profile.scale), accuracy: 0.00015)
        }
    }

    func testAnImplausibleNoiseTagCannotEraseFineDetail() {
        let points = [0.01, 0.02, 0.05, 0.1, 0.25, 0.5].map { (level: $0, variance: 0.00002 * $0 + 0.0000005) }
        let channels = Array(repeating: points, count: 3)
        let measured = NoiseReduction.model(channels, profile: [])
        for bad in [NoiseModel(scale: 0.006, offset: 0.001), NoiseModel(scale: .nan, offset: 0),
                    NoiseModel(scale: 0, offset: .infinity), NoiseModel(scale: 0, offset: 0)] {
            let result = NoiseReduction.model(channels, profile: [bad])
            XCTAssertEqual(result.scale, measured.scale)
            XCTAssertEqual(result.offset, measured.offset)
        }
        // A near-black exposure with too few levels cannot disprove the profile.
        let sparse = NoiseReduction.model(Array(repeating: [points[0]], count: 3), profile: [NoiseModel(scale: 0.001, offset: 0.00001)])
        XCTAssertEqual(sparse.scale.x, 0.001)
    }

    /// The noise is measured on the photosites: with no profile, a mosaic of known noise per colour
    /// gives it back; with a profile, its shape is kept and each colour's share measured.
    func testEstimate() {
        let side = 1536
        let truth = NoiseReduction.Model(scale: SIMD3(3e-4, 2.5e-4, 2e-4), offset: SIMD3(8e-7, 6e-7, 5e-7))
        var samples = [Float](repeating: 0, count: side * side)
        var random = NoiseCalibration.Gaussian(seed: 9)
        for y in 0..<side {
            for x in 0..<side {
                // Flat patches 48 photosites wide at levels from 0.002 to 0.5.
                let patch = (y / 48) * (side / 48) + x / 48
                let level = Float(0.002 * pow(250.0, Double(patch % 37) / 36))
                let c = NoiseCalibration.rggb.color(x, y)
                samples[y * side + x] = level + truth.variance(SIMD3(repeating: level))[c].squareRoot() * random.next()
            }
        }
        let sensor = RawImage(width: side, height: side, planes: 1, samples: samples)
        let measured = NoiseReduction.estimate(sensor, cfa: NoiseCalibration.rggb, profile: [])
        for c in 0..<3 {
            XCTAssertEqual(measured.scale[c], truth.scale[c], accuracy: 0.15 * truth.scale[c], "scale \(c)")
            XCTAssertEqual(measured.offset[c], truth.offset[c], accuracy: 0.5 * truth.offset[c], "offset \(c)")
        }
        let profiled = NoiseReduction.estimate(sensor, cfa: NoiseCalibration.rggb, profile: [NoiseModel(scale: 2.5e-4, offset: 6e-7)])
        XCTAssertEqual(profiled.scale[0] / 2.5e-4, 1.2, accuracy: 0.12)
        XCTAssertEqual(profiled.scale[1] / 2.5e-4, 1.0, accuracy: 0.1)
        XCTAssertEqual(profiled.scale[2] / 2.5e-4, 0.8, accuracy: 0.08)
    }

    // MARK: Helpers

    /// An iPhone at ISO 3200 under tungsten, white balanced.
    static let iso3200 = NoiseReduction.Model(scale: SIMD3(1.49, 1, 3.14) * 4.8e-4, offset: SIMD3(1.49 * 1.49, 1, 3.14 * 3.14) * 0.96e-6)

    static func settings(luminance: Double, color: Double) -> RenderPlan.RawDevelopment {
        var s = RenderPlan.RawDevelopment(whiteBalance: .asShot)
        s.luminanceSmoothing = luminance
        s.colorNoiseReduction = color
        return s
    }

    /// A flat noisy Bayer picture, demosaiced.
    static func flat(level: Float, side: Int, seed: UInt64 = 7) -> (rgb: [Float], model: NoiseReduction.Model) {
        let variance = iso3200.variance(SIMD3(repeating: level))
        let picture = NoiseCalibration.flat(
            bayer: true, side: side, mean: SIMD3(repeating: level), deviation: variance.squareRoot(), seed: seed, knee: Demosaic.knee(for: iso3200))
        var rgb = [Float](repeating: 0, count: side * side * 3)
        picture.write(&rgb)
        return (rgb, iso3200)
    }

    /// A flat noisy Bayer mosaic, and it demosaiced.
    static func flatMosaic(level: Float, side: Int, seed: UInt64 = 7) -> (mosaic: [Float], rgb: [Float], model: NoiseReduction.Model) {
        let variance = iso3200.variance(SIMD3(repeating: level))
        let mosaic = NoiseCalibration.mosaic(side: side, mean: SIMD3(repeating: level), deviation: variance.squareRoot(), seed: seed)
        return (mosaic, Demosaic.bayer(mosaic, width: side, height: side, cfa: NoiseCalibration.rggb, knee: Demosaic.knee(for: iso3200)), iso3200)
    }

    /// A square RGGB mosaic demosaiced with its noise reduced at these settings (by default on
    /// the curve of the ISO 3200 model's knee, as `flatMosaic` demosaics).
    static func reduced(
        _ mosaic: [Float], side: Int, model: NoiseReduction.Model, luminance: Double, color: Double, knee: Float = Demosaic.knee(for: iso3200)
    ) -> [Float] {
        NoiseReduction.demosaiced(
            mosaic, width: side, height: side, cfa: NoiseCalibration.rggb, knee: knee, model: model, settings: settings(luminance: luminance, color: color))
    }

    static func means(_ rgb: [Float], side: Int, margin: Int = 16) -> SIMD3<Float> {
        var sum = SIMD3<Double>.zero
        for y in margin..<(side - margin) {
            for x in margin..<(side - margin) {
                let i = (y * side + x) * 3
                sum += SIMD3(Double(rgb[i]), Double(rgb[i + 1]), Double(rgb[i + 2]))
            }
        }
        let n = Double((side - 2 * margin) * (side - 2 * margin))
        return SIMD3(Float(sum[0] / n), Float(sum[1] / n), Float(sum[2] / n))
    }

    static func deviation(_ rgb: [Float], side: Int, margin: Int = 24) -> (y: Float, chroma: Float) {
        var ys: [Float] = [], cs: [Float] = []
        for y in margin..<(side - margin) {
            for x in margin..<(side - margin) {
                let i = (y * side + x) * 3
                ys.append((rgb[i] + 2 * rgb[i + 1] + rgb[i + 2]) / 4)
                cs.append(rgb[i + 2] - rgb[i + 1])
            }
        }
        func sd(_ a: [Float]) -> Float {
            let m = a.reduce(0, +) / Float(a.count)
            return (a.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Float(a.count)).squareRoot()
        }
        return (sd(ys), sd(cs))
    }
}

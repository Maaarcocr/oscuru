import Foundation

extension NoiseReduction {
    /// The sensor's noise per colour (R, G, B), in linear raw units (1 at the white level, before white
    /// balance), measured on the photosites themselves.
    ///
    /// Each Bayer position (or plane) is split into 8 × 8 blocks of its own samples; in each block,
    /// the variance of every sample against the mean of its four neighbours (the residual of a
    /// difference filter, scaled to the samples' own variance). Texture only adds to it, so at each
    /// level (logarithmic bins of the blocks' means, from 0.001 to 0.8, clipped blocks left out) the
    /// noise is the 5th percentile of the blocks' variances, corrected for where that percentile of a
    /// χ² with 63 degrees of freedom falls.
    ///
    /// With a NoiseProfile, each colour keeps the profile's shape and takes a factor from those levels
    /// (their 30th percentile of measured over profile, within 0.5…1.5): iPhones' profiles are right for
    /// red, and 13 % high for green and 25 % for blue, whose samples come out lightly smoothed. Without
    /// a credible one, each colour's scale and offset are fitted to the levels, from below.
    static func estimate(_ sensor: RawImage, cfa: ColorFilterArray?, profile: [NoiseModel]) -> Model {
        var blocks = NoiseBlocks(width: sensor.width, height: sensor.height, planes: sensor.planes, cfa: cfa)
        sensor.samples.withUnsafeBufferPointer { s in
            blocks.add(0..<blocks.blockRows, samples: s.baseAddress!, rows: 0..<sensor.height)
        }
        return model(blocks.points, profile: profile)
    }

    /// The model for each colour's (level, noise variance) points.
    static func model(_ points: [[(level: Double, variance: Double)]], profile: [NoiseModel]) -> Model {
        var scale = SIMD3<Float>.zero, offset = SIMD3<Float>.zero
        let pooled = fit(points.flatMap { $0 })
        for c in 0..<3 {
            if !profile.isEmpty {
                let model = profile[min(c, profile.count - 1)]
                let ratios = points[c].map { $0.variance / max(model.scale * $0.level + model.offset, 1e-20) }
                let measured = ratios.count >= 2 ? percentile(ratios.sorted(), 30) : 1
                // Some early phone DNGs report variances orders of magnitude larger
                // than their actual noise. Texture can inflate the measured variance,
                // so only reject on the low side, with several independent signal bins.
                if (0...1).contains(model.scale), (0...1).contains(model.offset),
                   model.scale + model.offset > 0, ratios.count < 3 || measured >= 1.0 / 16 {
                    let factor = min(max(measured, 0.5), 1.5)
                    scale[c] = Float(model.scale * factor)
                    offset[c] = Float(model.offset * factor)
                    continue
                }
            }
            let f = points[c].count >= 3 ? fit(points[c]) : pooled
            scale[c] = Float(f.scale)
            offset[c] = Float(f.offset)
        }
        return Model(scale: scale, offset: offset)
    }

    /// The estimate's blocks, gathered a band of the sensor's rows at a time: each Bayer position's
    /// (or plane's) 8 × 8 blocks of its own samples, each sample against its four neighbours (the
    /// plane mirrored at its edges), binned by the block's mean.
    struct NoiseBlocks {
        static let block = 8
        /// The level bins' edges: 21 logarithmic bins from 0.001 to 0.8.
        static let edges = (0...21).map { 0.001 * pow(800.0, Double($0) / 21) }
        /// The sensor's size and samples a pixel.
        let width: Int, height: Int, planes: Int
        let cfa: ColorFilterArray?
        /// The Bayer positions ((y % 2) · 2 + x % 2) of the three colours, or the planes.
        let positions: [Int]
        /// Each position's bins: its blocks' variances, and the sum of their means.
        private var variances: [[[Double]]]
        private var means: [[Double]]

        init(width: Int, height: Int, planes: Int, cfa: ColorFilterArray?) {
            self.width = width
            self.height = height
            self.planes = planes
            self.cfa = cfa
            positions = cfa.map { cfa in (0..<4).filter { cfa.color($0 & 1, $0 >> 1) < 3 } } ?? Array(0..<min(planes, 3))
            variances = [[[Double]]](repeating: [[Double]](repeating: [], count: 21), count: 4)
            means = [[Double]](repeating: [Double](repeating: 0, count: 21), count: 4)
        }

        /// A position's plane: its size, and where its sample (x, y) is among the sensor's.
        func plane(_ p: Int) -> (width: Int, height: Int) {
            // Count every other site, including the final one when the remaining length is odd.
            cfa == nil ? (width, height) : ((width + 1 - (p & 1)) / 2, (height + 1 - (p >> 1)) / 2)
        }

        /// Rows of blocks: the most any position has.
        var blockRows: Int { positions.map { plane($0).height / Self.block }.max() ?? 0 }
        /// The sensor rows a row of blocks covers, and how many more above and below it its samples'
        /// neighbours take.
        var rowsPerBlockRow: Int { cfa == nil ? Self.block : 2 * Self.block }
        var margin: Int { cfa == nil ? 1 : 2 }

        /// Adds every position's rows of blocks `blockRows`, from the sensor's rows `rows`, whose
        /// samples start at `samples`: rows that hold those blocks and their neighbours.
        mutating func add(_ blockRows: Range<Int>, samples: UnsafePointer<Float>, rows: Range<Int>) {
            add(found(blockRows, samples: samples, rows: rows), blockRows: blockRows)
        }

        /// A block's bin (-1 when it's left out), mean and variance.
        typealias Found = (bin: Int, mean: Double, variance: Double)

        /// What `add` finds in the rows of blocks `blockRows`, by position, row and column, for
        /// `add(_:blockRows:)`. `alone`: on this thread (work already run in parallel with others).
        func found(_ blockRows: Range<Int>, samples: UnsafePointer<Float>, rows: Range<Int>, alone: Bool = false) -> [Found] {
            let block = Self.block, edges = Self.edges
            let shapes = positions.map { plane($0) }
            let across = shapes.map { $0.width / block }
            let jobs = positions.count * blockRows.count
            // Each block's bin (-1 when it's left out), mean and variance, by position, row, column.
            let firsts = (0..<positions.count).map { i in across[..<i].reduce(0, +) * blockRows.count }
            let total = across.reduce(0, +) * blockRows.count
            var found = [Found](repeating: (-1, 0, 0), count: total)
            let width = width, planes = planes, bayer = cfa != nil, positions = positions
            // The difference filter's residual has 1.25 times the samples' own variance.
            let scale = Float(1 / 1.25.squareRoot())
            found.withUnsafeMutableBufferPointer { out in
                let op = out.baseAddress!
                func work(_ job: Int) {
                    let i = job / blockRows.count, by = blockRows.lowerBound + job % blockRows.count
                    let p = positions[i], shape = shapes[i]
                    guard by < shape.height / block else { return }
                    @inline(__always) func at(_ x: Int, _ y: Int) -> Float {
                        let px = NoiseReductionPicture.mirror(x, shape.width), py = NoiseReductionPicture.mirror(y, shape.height)
                        let sx = bayer ? 2 * px + (p & 1) : px, sy = bayer ? 2 * py + (p >> 1) : py
                        return samples[((sy - rows.lowerBound) * width + sx) * planes + (bayer ? 0 : p)]
                    }
                    // Away from the plane's edges the neighbours are where they are: steps of
                    // `dx` and `dy` samples from plane sample (0, 0), at `origin`.
                    let dx = bayer ? 2 : planes, dy = (bayer ? 2 : 1) * width * planes
                    let origin = bayer ? ((p >> 1) - rows.lowerBound) * width + (p & 1) : -rows.lowerBound * width * planes + p
                    let inside = by > 0 && (by + 1) * block < shape.height
                    for bx in 0..<across[i] {
                        var sum = 0.0, top: Float = -.infinity
                        var rs = 0.0, rq = 0.0
                        if inside, bx > 0, (bx + 1) * block < shape.width {
                            var line = origin + by * block * dy + bx * block * dx
                            for _ in 0..<block {
                                var k = line
                                for _ in 0..<block {
                                    let v = samples[k]
                                    sum += Double(v)
                                    top = max(top, v)
                                    let r = Double((v - (samples[k - dx] + samples[k + dx] + samples[k - dy] + samples[k + dy]) / 4) * scale)
                                    rs += r
                                    rq += r * r
                                    k += dx
                                }
                                line += dy
                            }
                        } else {
                            for y in (by * block)..<((by + 1) * block) {
                                for x in (bx * block)..<((bx + 1) * block) {
                                    let v = at(x, y)
                                    sum += Double(v)
                                    top = max(top, v)
                                    let r = Double((v - (at(x - 1, y) + at(x + 1, y) + at(x, y - 1) + at(x, y + 1)) / 4) * scale)
                                    rs += r
                                    rq += r * r
                                }
                            }
                        }
                        let n = Double(block * block)
                        let mean = sum / n
                        let index = firsts[i] + (by - blockRows.lowerBound) * across[i] + bx
                        guard top <= 0.85, mean >= edges[0], mean < edges[21] else { continue }
                        let variance = (rq - rs * rs / n) / (n - 1)
                        op[index] = (min(Int(log(mean / 0.001) / log(800.0) * 21), 20), mean, variance)
                    }
                }
                if alone { for job in 0..<jobs { work(job) } } else { Demosaic.each(jobs, work) }
            }
            return found
        }

        /// Adds what `found` found in the rows of blocks `blockRows`. Rows of blocks are added in
        /// order, so each position's blocks come row by row whatever the rows were split into.
        mutating func add(_ found: [Found], blockRows: Range<Int>) {
            let across = positions.map { plane($0).width / Self.block }
            let firsts = (0..<positions.count).map { i in across[..<i].reduce(0, +) * blockRows.count }
            for i in positions.indices {
                let p = positions[i]
                // The position's bins taken out while they grow, so that each append finds its bin alone.
                var bins: [[Double]] = []
                swap(&bins, &variances[p])
                found.withUnsafeBufferPointer { found in
                    means[p].withUnsafeMutableBufferPointer { means in
                        for j in firsts[i]..<(firsts[i] + across[i] * blockRows.count) where found[j].bin >= 0 {
                            bins[found[j].bin].append(found[j].variance)
                            means[found[j].bin] += found[j].mean
                        }
                    }
                }
                swap(&bins, &variances[p])
            }
        }

        /// The typical signal for deciding whether a block can stand in for its pixels in a
        /// preview. Use the existing green bins, independent of the chosen white balance.
        var medianGreen: Float? {
            let green = positions.filter { p in (cfa.map { $0.color(p & 1, p >> 1) } ?? p) == 1 }
            let counts = (0..<21).map { b in green.reduce(0) { $0 + variances[$1][b].count } }
            let total = counts.reduce(0, +)
            var below = 0
            for b in counts.indices {
                below += counts[b]
                if below > total / 2 {
                    return Float(green.reduce(0.0) { $0 + means[$1][b] } / Double(counts[b]))
                }
            }
            return nil
        }

        /// Each colour's (level, noise variance) points: per position, a point for each level bin
        /// with enough blocks.
        var points: [[(level: Double, variance: Double)]] {
            let correction = 0.7260536  // the 5th percentile of χ²(63) / 63
            var points = [[(level: Double, variance: Double)]](repeating: [], count: 3)
            // Every bin's percentile, the bins in parallel.
            var fifths = [Double](repeating: 0, count: 4 * 21)
            fifths.withUnsafeMutableBufferPointer { fifths in
                let fp = fifths.baseAddress!
                Demosaic.each(positions.count * 21) { job in
                    let p = positions[job / 21], b = job % 21
                    if variances[p][b].count >= 300 { fp[p * 21 + b] = percentile(of: variances[p][b], 5) }
                }
            }
            for p in positions {
                let colour = cfa.map { $0.color(p & 1, p >> 1) } ?? p
                for b in 0..<21 where variances[p][b].count >= 300 {
                    let variance = fifths[p * 21 + b]
                    // A few exactly constant patches can pin the lower tail to zero.
                    // That bin cannot measure the noise floor. Giving it inverse
                    // variance weight would silence the other levels as well.
                    guard variance > 0 else { continue }
                    points[colour].append((means[p][b] / Double(variances[p][b].count), variance / correction))
                }
            }
            return points
        }
    }

    /// The `q`th percentile of sorted values, interpolated between neighbours (as numpy does).
    static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        guard sorted.count > 1 else { return sorted.first ?? 0 }
        let x = q / 100 * Double(sorted.count - 1)
        let i = min(Int(x), sorted.count - 2)
        return sorted[i] + (sorted[i + 1] - sorted[i]) * (x - Double(i))
    }

    /// The `q`th percentile of values in any order: `percentile` of them sorted, without sorting
    /// them (the two neighbours it reads are found by selection).
    static func percentile(of values: [Double], _ q: Double) -> Double {
        guard values.count > 1 else { return values.first ?? 0 }
        let x = q / 100 * Double(values.count - 1)
        let i = min(Int(x), values.count - 2)
        var a = values
        return a.withUnsafeMutableBufferPointer { a in
            // The value sorting would put at i goes there, none before it larger, none after it smaller.
            var low = 0, high = a.count - 1
            while low < high {
                let pivot = a[low + (high - low) / 2]
                var l = low, h = high
                while l <= h {
                    while a[l] < pivot { l += 1 }
                    while a[h] > pivot { h -= 1 }
                    if l <= h {
                        a.swapAt(l, h)
                        l += 1
                        h -= 1
                    }
                }
                if i <= h { high = h } else if i >= l { low = l } else { break }
            }
            var next = a[i + 1]
            for j in (i + 2)..<max(a.count, i + 2) { next = min(next, a[j]) }
            return a[i] + (next - a[i]) * (x - Double(i))
        }
    }

    /// variance = scale · level + offset through the points, from below: least squares on relative
    /// error, then again without the points more than 30 % above the line, twice.
    static func fit(_ points: [(level: Double, variance: Double)]) -> (scale: Double, offset: Double) {
        guard points.count >= 2 else { return (scale: 2e-4, offset: 1e-6) }
        var kept = points
        var result = (scale: 2e-4, offset: 1e-6)
        for _ in 0..<3 {
            // Weighted least squares with weights 1 / variance².
            var sw = 0.0, sx = 0.0, sxx = 0.0, sy = 0.0, sxy = 0.0
            for p in kept {
                let w = 1 / max(p.variance * p.variance, 1e-30)
                sw += w
                sx += w * p.level
                sxx += w * p.level * p.level
                sy += w * p.variance
                sxy += w * p.level * p.variance
            }
            let det = sw * sxx - sx * sx
            guard det > 0 else { break }
            var scale = (sw * sxy - sx * sy) / det
            var offset = (sy - scale * sx) / sw
            if scale < 0 { scale = 0; offset = sy / sw }
            if offset < 0 { offset = 0; scale = sxy / sxx }
            result = (max(scale, 1e-8), max(offset, 1e-10))
            let next = kept.filter { $0.variance <= 1.3 * (result.scale * $0.level + result.offset) }
            guard next.count >= 2, next.count < kept.count else { break }
            kept = next
        }
        return result
    }
}

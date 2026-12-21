import Foundation

#if canImport(Android)
    import Android
#endif

/// Highlight reconstruction, stage 1 of docs/pipeline.md: the photosites that reached the sensor's
/// clip get back a value from the channels that didn't, before demosaic.
///
/// - Clipping is found per Bayer position (or plane) from the histogram: where values pile up just
///   under the white level, everything from the pile's lower edge counts as clipped. iPhones need
///   this: their clipped photosites spread over the top 2 to 5 % of the range, each at its own level.
/// - A chroma field says what colour the clipped areas probably are: the colour of nearby unclipped
///   cells that are almost clipped themselves, as a normalized convolution at two scales that falls
///   back to neutral (the white being developed) where there are none. Cells at edges, beside
///   clipped cells, or much darker than the clip don't vote: their colour belongs to something else.
/// - Each clipped photosite takes a bounded least-chroma estimate relative to that field. In log
///   light a change of tint (green against magenta) costs `tintCost`² times a change of temperature
///   (blue against amber). Only the first stop of green over blue or red informs the extrapolation
///   of the opposite primary. Unclipped channels keep their values. A Bayer photosite takes the
///   brightest such estimate from the four 2×2 windows around it, so that at an edge the side it
///   belongs to wins.
/// - Clipped photosites only ever get brighter.
///
/// The field's sums don't depend on the white balance, so a GPU developer can keep them while the
/// white changes. Everything runs on linear light that is white balanced (a neutral of the white
/// being developed is equal in every channel).
package enum Highlights {
    /// How many times a change of tint costs more than one of temperature (as a factor on log light).
    package static let tintCost: Float = 3
    /// The field's fine and coarse scales: in cells, and as a fraction of the larger side in cells.
    package static let fineSigma = 1.5
    package static let coarseSigma = 0.008
    /// The coarse field is blurred on cells averaged in blocks of this side.
    package static let coarseBlock = 4
    /// The neutral's weight in the field, against cells of weight up to 1.
    package static let neutralWeight: Float = 0.05
    /// A cell votes in full from this fraction of its clip level, not at all below `gate.lower`.
    package static let gate: (lower: Float, upper: Float) = (0.6, 0.9)
    /// A cell's vote grows with its closeness to clipping to this power.
    package static let closenessPower: Float = 8
    /// A Bayer cell whose two greens differ by this fraction (of their sum) votes half.
    package static let edgeContrast: Float = 0.05

    // MARK: Clip levels

    /// For each Bayer position, (y % 2) · 2 + x % 2, or each plane: the linear value from which a
    /// photosite counts as clipped. From the histogram of the top of the range, 0.85 to 1 in bins of
    /// 0.25 % (values above 1 in the last): when its top 20 bins hold a pile at least 5 times the
    /// median of its first 20 (and at least 32), everything from where the pile falls under a tenth
    /// of its peak, less 0.5 %, is clipped; otherwise from 0.998. Floating point pictures don't clip.
    static func clipLevels(_ image: RawImage, cfa: ColorFilterArray?, isFloat: Bool) -> [Float] {
        guard !isFloat else { return [Float](repeating: .infinity, count: cfa != nil ? 4 : image.planes) }
        var histograms = ClipHistograms(positions: cfa != nil ? 4 : image.planes)
        image.samples.withUnsafeBufferPointer { s in
            histograms.add(s.baseAddress!, rows: 0..<image.height, width: image.width, planes: image.planes, bayer: cfa != nil)
        }
        return histograms.levels
    }

    /// The histograms `clipLevels` reads, gathered a band of rows at a time.
    struct ClipHistograms {
        static let start: Float = 0.85, binWidth: Float = 0.0025
        static let bins = 60
        /// Each position's counts, one after another.
        private var counts: [Int]
        let positions: Int

        init(positions: Int) {
            self.positions = positions
            counts = [Int](repeating: 0, count: positions * Self.bins)
        }

        /// Every level `levels` can give, rising: one for each bin a pile's edge can be at, then
        /// the level of a position without a pile. A sample's place among them says whether it
        /// reaches a level before the level is known (`RawDeveloper.survey`).
        static let possible: [Float] = (0..<bins).map { start + Float($0) * binWidth - 0.005 } + [0.998]

        /// Counts the sensor's rows `rows`, whose samples (`width` pixels of `planes`) start at
        /// `samples`.
        mutating func add(_ samples: UnsafePointer<Float>, rows: Range<Int>, width: Int, planes: Int, bayer: Bool) {
            let size = counts.count
            let pieces = min(max(rows.count / 16, 1), 64)
            var partial = [Int](repeating: 0, count: pieces * size)
            partial.withUnsafeMutableBufferPointer { out in
                let op = out.baseAddress!
                Demosaic.each(pieces) { piece in
                    let part = (piece * rows.count / pieces)..<((piece + 1) * rows.count / pieces)
                    Self.count(
                        samples + part.lowerBound * width * planes, rows: (rows.lowerBound + part.lowerBound)..<(rows.lowerBound + part.upperBound),
                        width: width, planes: planes, bayer: bayer, into: op + piece * size)
                }
            }
            for piece in 0..<pieces { partial.withUnsafeBufferPointer { add(counts: $0.baseAddress! + piece * size) } }
        }

        /// The counts of the sensor's rows `rows` (samples from `samples`) added to `counts`: each
        /// position's bins, one position after another, as `add(counts:)` takes them.
        static func count(_ samples: UnsafePointer<Float>, rows: Range<Int>, width: Int, planes: Int, bayer: Bool, into counts: UnsafeMutablePointer<Int>) {
            let bins = Self.bins, start = Self.start, binWidth = Self.binWidth
            let across = width * planes
            @inline(__always) func count(_ v: Float, _ i: Int, _ y: Int) {
                guard v >= start || !v.isFinite else { return }
                let position = bayer ? (y & 1) * 2 + (i / planes & 1) : i % planes
                counts[position * bins + (v.isFinite ? min(Int((v - start) / binWidth), bins - 1) : bins - 1)] += 1
            }
            for row in 0..<rows.count {
                let line = samples + row * across
                let y = rows.lowerBound + row
                var i = 0
                // Sixteen samples at a time while none of them counts (few of a picture's do).
                while i + 16 <= across {
                    if Self.reaches(start, line + i) {
                        for j in i..<(i + 16) { count(line[j], j, y) }
                    }
                    i += 16
                }
                while i < across {
                    count(line[i], i, y)
                    i += 1
                }
            }
        }

        /// Whether any of the sixteen samples at `samples` may reach `level` (above zero): its
        /// size is at least the level's, or it is not a number. Whole numbers' work, which a
        /// processor does sixteen at a time: a float's size orders as its bits do.
        @inline(__always) static func reaches(_ level: Float, _ samples: UnsafePointer<Float>) -> Bool {
            let below = level.bitPattern &- 1
            var any: UInt32 = 0
            for j in 0..<16 { any |= below &- (samples[j].bitPattern & 0x7FFF_FFFF) }
            return any >> 31 != 0
        }

        /// Adds counts made by `count`.
        mutating func add(counts more: UnsafePointer<Int>) {
            for i in counts.indices { counts[i] += more[i] }
        }

        var levels: [Float] {
            let bins = Self.bins
            return (0..<positions).map { position in
                let h = Array(counts[(position * bins)..<((position + 1) * bins)])
                let lower = h[0..<20].sorted()
                let base = lower[10] + 1
                let peakIndex = (bins - 20..<bins).max { h[$0] < h[$1] }!
                let peak = h[peakIndex]
                guard peak >= max(32, 5 * base) else { return Self.possible[bins] }
                var edge = peakIndex
                while edge > 0, Double(h[edge - 1]) >= 0.1 * Double(peak) { edge -= 1 }
                return Self.possible[edge]
            }
        }
    }

    // MARK: Reconstruction

    /// Reconstructs the clipped photosites of a white-balanced picture in place. `clipped` marks
    /// them (one flag a sample); `balance` is what each colour was multiplied by; `levels` are each
    /// colour's clip level before the balance (the lowest over its Bayer positions).
    static func reconstruct(_ image: inout RawImage, clipped: [Bool], cfa: ColorFilterArray?, balance: [Float], levels: [Float]) {
        guard clipped.contains(true) else { return }
        let cells = Cells(image, clipped: clipped, cfa: cfa)
        let sums = fieldSums(cells, balance: balance, levels: levels)
        let neutral = (log(1 / balance[0]), log(1 / balance[2]))
        let ratios = sums.map { s -> SIMD3<Float> in
            let r = (s.x + neutralWeight * neutral.0) / (s.z + neutralWeight)
            let b = (s.y + neutralWeight * neutral.1) / (s.z + neutralWeight)
            return SIMD3(exp(r) * balance[0], 1, exp(b) * balance[2])
        }
        if let cfa {
            reconstructMosaic(&image, clipped: clipped, cfa: cfa, cells: cells, ratios: ratios)
        } else {
            reconstructPixels(&image, clipped: clipped, ratios: ratios)
        }
    }

    /// The picture as cells: a Bayer picture's 2×2 quads, or a three-plane picture's pixels. Each
    /// has its colours' means and which of them clipped (any photosite of the colour).
    struct Cells {
        var width: Int
        var height: Int
        var means: [SIMD3<Float>]
        var clipped: [SIMD3<Float>]
        /// How much the cell looks like an edge: its two greens' difference over their sum.
        var contrast: [Float]

        init(_ image: RawImage, clipped flags: [Bool], cfa: ColorFilterArray?) {
            if cfa != nil {
                width = image.width / 2
                height = image.height / 2
            } else {
                width = image.width
                height = image.height
            }
            means = [SIMD3<Float>](repeating: .zero, count: width * height)
            clipped = [SIMD3<Float>](repeating: .zero, count: width * height)
            contrast = [Float](repeating: 0, count: width * height)
            let w = width
            for cy in 0..<height {
                for cx in 0..<w {
                    var sum = SIMD3<Float>.zero, count = SIMD3<Float>.zero, flag = SIMD3<Float>.zero
                    var greens: [Float] = []
                    if let cfa {
                        for dy in 0..<2 {
                            for dx in 0..<2 {
                                let x = cx * 2 + dx, y = cy * 2 + dy
                                let c = cfa.color(x, y)
                                let v = image.samples[y * image.width + x]
                                sum[c] += v
                                count[c] += 1
                                if flags[y * image.width + x] { flag[c] = 1 }
                                if c == 1 { greens.append(v) }
                            }
                        }
                    } else {
                        for c in 0..<3 {
                            let i = (cy * image.width + cx) * image.planes + c
                            sum[c] = image.samples[i]
                            count[c] = 1
                            if flags[i] { flag[c] = 1 }
                        }
                    }
                    let index = cy * w + cx
                    means[index] = sum / SIMD3(max(count.x, 1), max(count.y, 1), max(count.z, 1))
                    clipped[index] = flag
                    if greens.count == 2 { contrast[index] = abs(greens[0] - greens[1]) / max(greens[0] + greens[1], 1e-6) }
                }
            }
        }
    }

    /// The field's sums for each cell: (Σ w · log(R/G), Σ w · log(B/G), Σ w) of the voting cells
    /// around it, in camera light before the balance, at the fine scale plus the coarse one.
    static func fieldSums(_ cells: Cells, balance: [Float], levels: [Float]) -> [SIMD3<Float>] {
        let w = cells.width, h = cells.height, count = w * h
        // A cell next to a clipped one doesn't vote (the clip's own edge, colour fringes).
        var nearClip = [Bool](repeating: false, count: count)
        for y in 0..<h {
            for x in 0..<w where cells.clipped[y * w + x] != .zero {
                for dy in -1...1 {
                    for dx in -1...1 {
                        let sx = x + dx, sy = y + dy
                        if sx >= 0, sx < w, sy >= 0, sy < h { nearClip[sy * w + sx] = true }
                    }
                }
            }
        }
        let unbalance = SIMD3<Float>(1 / balance[0], 1 / balance[1], 1 / balance[2])
        let level = SIMD3<Float>(levels[0], levels[1], levels[2])
        var weights = [Float](repeating: 0, count: count)
        var redLogs = [Float](repeating: 0, count: count)
        var blueLogs = [Float](repeating: 0, count: count)
        for i in 0..<count where !nearClip[i] {
            let raw = cells.means[i] * unbalance
            guard raw.min() > 0.005 else { continue }
            let closeness = min((raw / level).max(), 1)
            let t = min(max((closeness - gate.lower) / (gate.upper - gate.lower), 0), 1)
            let gated = t * t * (3 - 2 * t)
            let edge = cells.contrast[i] / edgeContrast
            let weight = pow(closeness, closenessPower) * gated / (1 + edge * edge)
            guard weight > 0 else { continue }
            weights[i] = weight
            redLogs[i] = weight * log(raw.x / raw.y)
            blueLogs[i] = weight * log(raw.z / raw.y)
        }
        let maps = [redLogs, blueLogs, weights]
        let fine = maps.map { ReferenceRenderer.blur($0, width: w, height: h, sigma: fineSigma) }
        let coarse = maps.map { coarseBlur($0, width: w, height: h, sigma: coarseSigma * Double(max(w, h))) }
        var out = [SIMD3<Float>](repeating: .zero, count: count)
        for i in 0..<count {
            let red: Float = fine[0][i] + coarse[0][i]
            let blue: Float = fine[1][i] + coarse[1][i]
            let weight: Float = fine[2][i] + coarse[2][i]
            out[i] = SIMD3(red, blue, weight)
        }
        return out
    }

    /// A wide blur done small: means of `coarseBlock`² cells (edge blocks over the cells they hold),
    /// a Gaussian of σ / `coarseBlock` there, and bilinear back up (block centres, edges clamped).
    static func coarseBlur(_ values: [Float], width: Int, height: Int, sigma: Double) -> [Float] {
        let k = coarseBlock
        let sw = (width + k - 1) / k, sh = (height + k - 1) / k
        var small = [Float](repeating: 0, count: sw * sh)
        for by in 0..<sh {
            for bx in 0..<sw {
                var sum: Float = 0
                var n: Float = 0
                for y in (by * k)..<min(by * k + k, height) {
                    for x in (bx * k)..<min(bx * k + k, width) {
                        sum += values[y * width + x]
                        n += 1
                    }
                }
                small[by * sw + bx] = sum / n
            }
        }
        let blurred = ReferenceRenderer.blur(small, width: sw, height: sh, sigma: sigma / Double(k))
        var out = [Float](repeating: 0, count: width * height)
        let half = Float(k - 1) / 2
        for y in 0..<height {
            let v = min(max((Float(y) - half) / Float(k), 0), Float(sh - 1))
            let y0 = Int(v), y1 = min(y0 + 1, sh - 1), fy = v - Float(y0)
            for x in 0..<width {
                let u = min(max((Float(x) - half) / Float(k), 0), Float(sw - 1))
                let x0 = Int(u), x1 = min(x0 + 1, sw - 1), fx = u - Float(x0)
                let top = blurred[y0 * sw + x0] * (1 - fx) + blurred[y0 * sw + x1] * fx
                let bottom = blurred[y1 * sw + x0] * (1 - fx) + blurred[y1 * sw + x1] * fx
                out[y * width + x] = top * (1 - fy) + bottom * fy
            }
        }
        return out
    }

    /// A Bayer picture: each clipped photosite takes the brightest least-chroma estimate of the four
    /// 2×2 windows around it, with the field's colour at the photosite (bilinear between cells).
    static func reconstructMosaic(_ image: inout RawImage, clipped: [Bool], cfa: ColorFilterArray, cells: Cells, ratios: [SIMD3<Float>]) {
        let w = image.width, h = image.height
        let cw = cells.width, ch = cells.height
        let source = image.samples
        image.samples.withUnsafeMutableBufferPointer { out in
            let op = out.baseAddress!
            Demosaic.rows(h) { y in
                for x in 0..<w where clipped[y * w + x] {
                    // The field at this photosite: cells' centres are at 2i + 0.5.
                    let u = min(max((Float(x) - 0.5) / 2, 0), Float(cw - 1))
                    let v = min(max((Float(y) - 0.5) / 2, 0), Float(ch - 1))
                    let x0 = Int(u), x1 = min(x0 + 1, cw - 1), fx = u - Float(x0)
                    let y0 = Int(v), y1 = min(y0 + 1, ch - 1), fy = v - Float(y0)
                    let top = ratios[y0 * cw + x0] * (1 - fx) + ratios[y0 * cw + x1] * fx
                    let bottom = ratios[y1 * cw + x0] * (1 - fx) + ratios[y1 * cw + x1] * fx
                    let ratio = top * (1 - fy) + bottom * fy
                    let colour = cfa.color(x, y)
                    var best = source[y * w + x]
                    for wy in (y - 1)...y where wy >= 0 && wy + 1 < h {
                        for wx in (x - 1)...x where wx >= 0 && wx + 1 < w {
                            var sum = SIMD3<Float>.zero, count = SIMD3<Float>.zero, flag = SIMD3<Float>.zero
                            for dy in 0..<2 {
                                for dx in 0..<2 {
                                    let sx = wx + dx, sy = wy + dy
                                    let c = cfa.color(sx, sy)
                                    sum[c] += source[sy * w + sx]
                                    count[c] += 1
                                    if clipped[sy * w + sx] { flag[c] = 1 }
                                }
                            }
                            let means = sum / SIMD3(max(count.x, 1), max(count.y, 1), max(count.z, 1))
                            best = max(best, estimate(means, clipped: flag, ratio: ratio)[colour])
                        }
                    }
                    op[y * w + x] = best
                }
            }
        }
    }

    /// A three-plane picture: each pixel with a clipped plane takes its least-chroma estimate.
    static func reconstructPixels(_ image: inout RawImage, clipped: [Bool], ratios: [SIMD3<Float>]) {
        let count = image.width * image.height
        for i in 0..<count {
            let flag = SIMD3<Float>(clipped[i * 3] ? 1 : 0, clipped[i * 3 + 1] ? 1 : 0, clipped[i * 3 + 2] ? 1 : 0)
            guard flag != .zero else { continue }
            let values = SIMD3(image.samples[i * 3], image.samples[i * 3 + 1], image.samples[i * 3 + 2])
            let e = estimate(values, clipped: flag, ratio: ratios[i])
            for c in 0..<3 where flag[c] != 0 { image.samples[i * 3 + c] = max(values[c], e[c]) }
        }
    }

    /// The least-chroma values of a cell or window: `values` (white balanced) are exact where
    /// `clipped` is 0 and lower bounds where it is 1; `ratio` is the field's colour (G = 1).
    static func estimate(_ values: SIMD3<Float>, clipped: SIMD3<Float>, ratio: SIMD3<Float>) -> SIMD3<Float> {
        let y = SIMD3(log(max(values.x, 1e-6) / ratio.x), log(max(values.y, 1e-6) / ratio.y), log(max(values.z, 1e-6) / ratio.z))
        let solved = leastChroma(y, clipped: (clipped.x != 0, clipped.y != 0, clipped.z != 0))
        return SIMD3(exp(solved.x), exp(solved.y), exp(solved.z)) * ratio
    }

    /// The cost of a colour in log light: tint (G against the mean of R and B) times `tintCost`,
    /// and temperature (R against B), squared.
    static func chromaCost(_ y: SIMD3<Float>) -> Float {
        let tint = y.y - (y.x + y.z) / 2, temperature = (y.x - y.z) / 2
        return tintCost * tintCost * tint * tint + temperature * temperature
    }

    /// Extrapolating the temperature trend from a channel near black can turn a saturated
    /// light white. Limit the evidence to one stop above that channel in field-relative light.
    static func free(_ c: Int, _ y: SIMD3<Float>) -> Float {
        if c == 1 { return (y.x + y.z) / 2 }
        let opposite = c == 0 ? y.z : y.x
        let difference = min(y.y - opposite, log(Float(2)))
        let k2 = tintCost * tintCost
        return y.y + (k2 - 1) / (k2 + 1) * difference
    }

    /// Choose the bounded estimate with the lowest chroma cost. Each clipped channel keeps at
    /// least its measured value. With every channel clipped, use a neutral at the highest.
    static func leastChroma(_ y: SIMD3<Float>, clipped: (Bool, Bool, Bool)) -> SIMD3<Float> {
        let flags = [clipped.0, clipped.1, clipped.2]
        let open = flags.indices.filter { flags[$0] }
        switch open.count {
        case 0:
            return y
        case 1:
            var out = y
            out[open[0]] = max(y[open[0]], free(open[0], y))
            return out
        case 2:
            let k = flags.firstIndex(of: false)!
            let a = open[0], b = open[1]
            // Both free: the known channel's colour, neutral against the field.
            if y[k] >= y[a], y[k] >= y[b] {
                var out = y
                out[a] = y[k]
                out[b] = y[k]
                return out
            }
            // Otherwise one at its bound and the other free, or both at their bounds.
            var best = y
            var bestCost = chromaCost(y)
            for moving in [a, b] {
                var candidate = y
                candidate[moving] = free(moving, y)
                guard candidate[moving] >= y[moving] else { continue }
                let cost = chromaCost(candidate)
                if cost < bestCost {
                    best = candidate
                    bestCost = cost
                }
            }
            return best
        default:
            let top = y.max()
            return SIMD3(repeating: top)
        }
    }
}

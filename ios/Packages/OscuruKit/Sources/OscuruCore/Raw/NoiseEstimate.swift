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
    /// one, each colour's scale and offset are fitted to the levels, from below.
    static func estimate(_ sensor: RawImage, cfa: ColorFilterArray?, profile: [NoiseModel]) -> Model {
        var points = [[(level: Double, variance: Double)]](repeating: [], count: 3)
        if let cfa {
            for p in 0..<4 {
                let colour = cfa.color(p & 1, p >> 1)
                guard colour < 3 else { continue }
                let w = (sensor.width - (p & 1)) / 2, h = (sensor.height - (p >> 1)) / 2
                var plane = [Float](repeating: 0, count: w * h)
                for y in 0..<h { for x in 0..<w { plane[y * w + x] = sensor.samples[(2 * y + (p >> 1)) * sensor.width + 2 * x + (p & 1)] } }
                points[colour] += levels(plane, width: w, height: h)
            }
        } else {
            for c in 0..<min(sensor.planes, 3) {
                var plane = [Float](repeating: 0, count: sensor.width * sensor.height)
                for i in 0..<plane.count { plane[i] = sensor.samples[i * sensor.planes + c] }
                points[c] = levels(plane, width: sensor.width, height: sensor.height)
            }
        }
        var scale = SIMD3<Float>.zero, offset = SIMD3<Float>.zero
        if !profile.isEmpty {
            for c in 0..<3 {
                let model = profile[min(c, profile.count - 1)]
                let ratios = points[c].map { $0.variance / max(model.scale * $0.level + model.offset, 1e-20) }
                let factor = ratios.count >= 2 ? min(max(percentile(ratios.sorted(), 30), 0.5), 1.5) : 1
                scale[c] = Float(model.scale * factor)
                offset[c] = Float(model.offset * factor)
            }
            return Model(scale: scale, offset: offset)
        }
        let pooled = fit(points.flatMap { $0 })
        for c in 0..<3 {
            let f = points[c].count >= 3 ? fit(points[c]) : pooled
            scale[c] = Float(f.scale)
            offset[c] = Float(f.offset)
        }
        return Model(scale: scale, offset: offset)
    }

    /// (level, noise variance) of one plane's samples, per level bin with enough blocks.
    static func levels(_ plane: [Float], width: Int, height: Int) -> [(level: Double, variance: Double)] {
        let block = 8
        let bw = width / block, bh = height / block
        guard bw > 0, bh > 0 else { return [] }
        let edges = (0...21).map { 0.001 * pow(800.0, Double($0) / 21) }
        var bins = [[Double]](repeating: [], count: 21), means = [Double](repeating: 0, count: 21)
        @inline(__always) func at(_ x: Int, _ y: Int) -> Float {
            plane[NoiseReductionPicture.mirror(y, height) * width + NoiseReductionPicture.mirror(x, width)]
        }
        let correction = 0.7260536  // the 5th percentile of χ²(63) / 63
        let scale = Float(1 / 1.25.squareRoot())
        for by in 0..<bh {
            for bx in 0..<bw {
                var sum = 0.0, top: Float = -.infinity
                var rs = 0.0, rq = 0.0
                for y in (by * block)..<((by + 1) * block) {
                    for x in (bx * block)..<((bx + 1) * block) {
                        let v = plane[y * width + x]
                        sum += Double(v)
                        top = max(top, v)
                        let r = Double((v - (at(x - 1, y) + at(x + 1, y) + at(x, y - 1) + at(x, y + 1)) / 4) * scale)
                        rs += r
                        rq += r * r
                    }
                }
                let n = Double(block * block)
                let mean = sum / n
                guard top <= 0.85, mean >= edges[0], mean < edges[21] else { continue }
                let variance = (rq - rs * rs / n) / (n - 1)
                let bin = min(Int(log(mean / 0.001) / log(800.0) * 21), 20)
                bins[bin].append(variance)
                means[bin] += mean
            }
        }
        var out: [(level: Double, variance: Double)] = []
        for b in 0..<21 where bins[b].count >= 300 {
            out.append((means[b] / Double(bins[b].count), percentile(bins[b].sorted(), 5) / correction))
        }
        return out
    }

    /// The `q`th percentile of sorted values, interpolated between neighbours (as numpy does).
    static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        guard sorted.count > 1 else { return sorted.first ?? 0 }
        let x = q / 100 * Double(sorted.count - 1)
        let i = min(Int(x), sorted.count - 2)
        return sorted[i] + (sorted[i + 1] - sorted[i]) * (x - Double(i))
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

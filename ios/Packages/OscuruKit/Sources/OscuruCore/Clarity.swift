import Foundation
#if canImport(Android)
import Android
#endif

/// Local Laplacian detail on the coarse log-luminance image. The Fourier
/// coefficients approximate d * exp(-d² / 4.5) on a 36-stop period. Keeping
/// each sine and cosine separate lets the whole image share a small pyramid.
package enum Clarity {
    package static let harmonics = 14
    package static let period = 36.0

    package static func levels(_ width: Int, _ height: Int) -> Int {
        max(1, Int.bitWidth - min(width, height).leadingZeroBitCount - 4)
    }

    /// Positive Clarity above this amount also changes light at the scale of the whole frame.
    package static let frameStart = 0.08
    /// The frame-scale response in stops per unit of Clarity past `frameStart`: the two
    /// detail levels past the ordinary ones, the ordinary Laplacian below them, and how far
    /// the frame's 99th and 1st percentiles of log luminance lie from its median.
    package static let frameWeights = SIMD4<Float>(0.6655, -0.1021, 0.0710, -0.0528)

    /// The pyramid level whose percentiles describe the frame: at most 128 pixels on the long edge.
    package static func statisticLevel(_ width: Int, _ height: Int) -> Int {
        var level = 0, edge = max(width, height)
        while edge > 128 { edge = (edge + 1) / 2; level += 1 }
        return min(level, levels(width, height) + 2)
    }

    /// The 1st, 50th and 99th percentiles, linear between ranks.
    package static func percentiles(_ values: [Float]) -> (Float, Float, Float) {
        let sorted = values.sorted()
        func at(_ q: Double) -> Float {
            let r = q * Double(sorted.count - 1)
            let i = Int(r.rounded(.down))
            let low = sorted[i], high = sorted[Swift.min(i + 1, sorted.count - 1)]
            return low + Float(r - Double(i)) * (high - low)
        }
        return (at(0.01), at(0.5), at(0.99))
    }

    /// The guiding image, each harmonic pair and the reconstructed contrast
    /// use the same five-tap binomial filter and reflected image boundary.
    private struct Plane {
        typealias Pixel = SIMD4<Float>
        let width, height: Int
        var pixels: [Pixel]

        init(_ width: Int, _ height: Int, _ sample: (Int) -> Pixel) {
            self.width = width
            self.height = height
            pixels = (0..<(width * height)).map(sample)
        }

        static func reflect(_ i: Int, _ size: Int) -> Int {
            guard size > 1 else { return 0 }
            let period = 2 * (size - 1)
            let x = abs(i) % period
            return min(x, period - x)
        }

        func reduced() -> Plane {
            let w = (width + 1) / 2
            let rows = Plane(w, height) { i in
                let x = 2 * (i % w), offset = i / w * width
                func tap(_ d: Int) -> Pixel { pixels[offset + Self.reflect(x + d, width)] }
                return ((tap(-2) + tap(2)) + (tap(-1) + tap(1)) * 4 + tap(0) * 6) / 16
            }
            return Plane(w, (height + 1) / 2) { i in
                let y = 2 * (i / w), x = i % w
                func tap(_ d: Int) -> Pixel { rows.pixels[Self.reflect(y + d, height) * w + x] }
                return ((tap(-2) + tap(2)) + (tap(-1) + tap(1)) * 4 + tap(0) * 6) / 16
            }
        }

        func expanded(to target: Plane) -> Plane {
            let w = target.width, h = target.height
            let rows = Plane(w, height) { i in
                let x = i % w, offset = i / w * width
                func tap(_ d: Int) -> Pixel { pixels[offset + Self.reflect(x + d, w) / 2] }
                if x % 2 == 1 { return (tap(-1) + tap(1)) / 2 }
                return (tap(-2) + tap(0) * 6 + tap(2)) / 8
            }
            return Plane(w, h) { i in
                let y = i / w, x = i % w
                func tap(_ d: Int) -> Pixel { rows.pixels[Self.reflect(y + d, h) / 2 * w + x] }
                if y % 2 == 1 { return (tap(-1) + tap(1)) / 2 }
                return (tap(-2) + tap(0) * 6 + tap(2)) / 8
            }
        }
    }

    package static func frequency(_ n: Int) -> Float { Float(2 * Double.pi * Double(n) / period) }

    package static func coefficient(_ w: Float) -> Float {
        Float(2 * sqrt(2 * Double.pi) * 3.375 / period) * w * exp(-1.125 * w * w)
    }

    static func detail(_ logLight: [Float], width: Int, height: Int) -> [Float] {
        analyse(logLight, width: width, height: height, frame: false).detail
    }

    /// The detail, and with `frame` the frame-scale response per pixel (`frameWeights`).
    static func analyse(_ logLight: [Float], width: Int, height: Int, frame: Bool) -> (detail: [Float], frame: [Float]) {
        let count = levels(width, height)
        let total = frame ? count + 2 : count
        var guide = [Plane(width, height) { SIMD4(logLight[$0], 0, 0, 0) }]
        var bands = [Plane]()
        for level in 0..<total {
            let current = guide[level], next = current.reduced()
            let blurred = next.expanded(to: current)
            guide.append(next)
            bands.append(Plane(current.width, current.height) { i in
                let ordinary = current.pixels[i].x - blurred.pixels[i].x
                return SIMD4(level == 0 ? 0 : -0.118 * ordinary, 0, 0, 0)
            })
        }
        for first in stride(from: 1, through: harmonics, by: 2) {
            let a = frequency(first), b = frequency(first + 1)
            func phase(_ x: Float) -> SIMD4<Float> { SIMD4(sin(a * x), sin(b * x), cos(a * x), cos(b * x)) }
            let ca = coefficient(a), cb = coefficient(b)
            var signal = Plane(width, height) { phase(logLight[$0]) }
            for level in 0..<total {
                let next = signal.reduced(), low = next.expanded(to: signal)
                let weight: Float = level == 0 ? 1.0028 : 1.1836
                for i in signal.pixels.indices {
                    let light = guide[level].pixels[i].x
                    let lo = floor(light * 2) * 0.5
                    let start = phase(lo)
                    let p = start + (phase(lo + 0.5) - start) * (2 * (light - lo))
                    let d = signal.pixels[i] - low.pixels[i]
                    let value = ca * (d.x * p.z - d.z * p.x) + cb * (d.y * p.w - d.w * p.y)
                    bands[level].pixels[i].x += weight * value
                }
                signal = next
            }
        }
        func added(_ band: Plane, _ coarser: Plane) -> Plane {
            var band = band
            let up = coarser.expanded(to: band)
            for i in band.pixels.indices { band.pixels[i] += up.pixels[i] }
            return band
        }
        var result = bands[count - 1]
        for level in stride(from: count - 2, through: 0, by: -1) { result = added(bands[level], result) }
        let detail = result.pixels.map(\.x)
        guard frame else { return (detail, []) }
        // Expanded from `level` to the full size, each level's band taken as zero.
        func lifted(_ plane: Plane, from level: Int) -> Plane {
            var plane = plane
            for target in stride(from: level - 1, through: 0, by: -1) { plane = plane.expanded(to: guide[target]) }
            return plane
        }
        let extra = lifted(added(bands[count], bands[count + 1]), from: count)
        let fine = lifted(guide[2], from: 2), broad = lifted(guide[count + 2], from: count + 2)
        let (q01, q50, q99) = percentiles(guide[statisticLevel(width, height)].pixels.map(\.x))
        let w = frameWeights
        let spread = w.z * (q99 - q50) + w.w * (q50 - q01)
        let response = extra.pixels.indices.map { i in
            w.x * extra.pixels[i].x + w.y * (fine.pixels[i].x - broad.pixels[i].x) + spread
        }
        return (detail, response)
    }
}

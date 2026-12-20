import Dispatch
import Foundation

/// Fills in the two colours a Bayer photosite didn't see.
///
/// Chosen by measurement (CPSNR on the Kodak set and on 20 pictures made from real sensor data by
/// averaging 4 × 4 photosites, clean and with the noise of ISO 80 to 3200), against bilinear,
/// Malvar–He–Cutler, DLMMSE, Menon's directional filtering, minimized-Laplacian residual
/// interpolation and the gradient-based threshold-free method as published: green is found the
/// gradient-based threshold-free way (Pekkucuksen and Altunbasak, 2010), from Hamilton–Adams
/// estimates of the colour difference along rows and columns, weighted by how little that difference
/// changes on each side; red and blue follow as colour differences, from the diagonal neighbours,
/// then at green sites with the same four weights. All of it works on the square root of the light,
/// which interpolates colour differences about 1 dB better than linear light does: on √(x + knee),
/// straight below zero, where the knee is where the curve turns nearly straight (`knee(for:)`).
///
/// Input: white-balanced linear light (a neutral is equal in every channel), 1 at the sensor's clip
/// for green. Output: three planes.
package enum Demosaic {
    /// The widest chain of interpolation taps reaches nine photosites.
    /// An even margin keeps the pattern in phase.
    package static let reach = 10

    /// Continue the last pair on each side, even on an odd-sized sensor.
    @inline(__always) static func site(_ i: Int, count: Int) -> Int {
        let last = count - 1
        return min(max(i, i & 1), last - ((i ^ last) & 1))
    }

    /// The knee of a clean picture, in white-balanced linear light.
    static let knee: Float = 1.0 / 256

    /// The knee for a picture with this noise (white balanced). An average of square roots of noisy
    /// values comes out low: interpolated values land about 0.12 σ² / (x + knee) under the truth
    /// (Jensen's inequality; the 0.12 measured on flat noise through this demosaic), which with a fixed
    /// knee left blue near-black 8% dark at ISO 3200 under tungsten light. So the knee rises with the
    /// noise until flat light at any level x keeps its level and colour within 1% of the larger of x and
    /// 0.002. Measured on the real sensor crops, that costs 0.06 to 0.1 dB at ISO 200 to 3200, and
    /// nothing on clean pictures.
    static func knee(for noise: NoiseReduction.Model) -> Float {
        let jensen: Float = 0.12, bias: Float = 0.01, floor: Float = 0.002
        var k = knee
        for c in 0..<3 { k = max(k, jensen * (noise.scale[c] + noise.offset[c] / floor) / bias) }
        return k
    }

    /// The curve the interpolation works on.
    struct Curve {
        let knee: Float
        let root: Float

        init(knee: Float) {
            self.knee = knee
            root = knee.squareRoot()
        }

        @inline(__always) func forward(_ x: Float) -> Float {
            x >= 0 ? (x + knee).squareRoot() - root : x / (2 * root)
        }

        @inline(__always) func inverse(_ y: Float) -> Float {
            if y >= 0 {
                let s = y + root
                return s * s - knee
            }
            return y * 2 * root
        }
    }

    /// Demosaics `mosaic` (one sample per photosite, row after row) whose photosite (x, y) is behind
    /// `cfa.color(x, y)`: 0 red, 1 green, 2 blue, on the curve of `knee`. Returns red, green and blue
    /// interleaved.
    static func bayer(
        _ mosaic: [Float], width: Int, height: Int, cfa: ColorFilterArray, knee: Float = Demosaic.knee,
        greenBlend: SIMD2<Float> = .zero, noise: NoiseReduction.Model? = nil
    ) -> [Float] {
        precondition(cfa.isBayer && width >= 4 && height >= 4)
        let curve = Curve(knee: knee)
        // Extend just the input. Interpolated values outside the picture
        // still depend on its interior, so copying those would change the edge.
        let w = width + 2 * reach, h = height + 2 * reach, n = w * h
        @inline(__always) func read(_ x: Int, _ y: Int) -> Float {
            mosaic[site(y - reach, count: height) * width + site(x - reach, count: width)]
        }
        // Colour of each place of the 2 × 2 pattern.
        let pattern = [cfa.color(0, 0), cfa.color(1, 0), cfa.color(0, 1), cfa.color(1, 1)]
        @inline(__always) func color(_ x: Int, _ y: Int) -> Int { pattern[(y & 1) << 1 | (x & 1)] }
        // These bounds only affect the discarded fringe of the scratch arrays.
        @inline(__always) func mx(_ x: Int) -> Int { x < 0 ? -x : (x >= w ? 2 * w - 2 - x : x) }
        @inline(__always) func my(_ y: Int) -> Int { y < 0 ? -y : (y >= h ? 2 * h - 2 - y : y) }

        var f = [Float](repeating: 0, count: n)
        f.withUnsafeMutableBufferPointer { f in
            let fp = f.baseAddress!
            rows(h) { y in
                for x in 0..<w { fp[y * w + x] = curve.forward(read(x, y)) }
            }
        }
        // Colour differences (green minus the other colour of the row or column) estimated along rows
        // (dh) and columns (dv) by Hamilton–Adams.
        var dh = [Float](repeating: 0, count: n), dv = [Float](repeating: 0, count: n)
        f.withUnsafeBufferPointer { f in
            dh.withUnsafeMutableBufferPointer { dh in
                dv.withUnsafeMutableBufferPointer { dv in
                    let dhp = dh.baseAddress!, dvp = dv.baseAddress!
                    rows(h) { y in
                        let ym2 = my(y - 2) * w, ym1 = my(y - 1) * w, y0 = y * w, yp1 = my(y + 1) * w, yp2 = my(y + 2) * w
                        for x in 0..<w {
                            let c = f[y0 + x]
                            let eh: Float = 0.5 * (f[y0 + mx(x - 1)] + f[y0 + mx(x + 1)]) + 0.25 * (2 * c - f[y0 + mx(x - 2)] - f[y0 + mx(x + 2)])
                            let ev: Float = 0.5 * (f[ym1 + x] + f[yp1 + x]) + 0.25 * (2 * c - f[ym2 + x] - f[yp2 + x])
                            let green = color(x, y) == 1
                            dhp[y0 + x] = green ? c - eh : eh - c
                            dvp[y0 + x] = green ? c - ev : ev - c
                        }
                    }
                }
            }
        }
        // How much each difference changes across a pixel, summed over 5 × 5.
        var sh = [Float](repeating: 0, count: n), sv = [Float](repeating: 0, count: n)
        do {
            var gh = [Float](repeating: 0, count: n), gv = [Float](repeating: 0, count: n)
            dh.withUnsafeBufferPointer { dh in
                dv.withUnsafeBufferPointer { dv in
                    gh.withUnsafeMutableBufferPointer { gh in
                        gv.withUnsafeMutableBufferPointer { gv in
                            let ghp = gh.baseAddress!, gvp = gv.baseAddress!
                            rows(h) { y in
                                let y0 = y * w, ym = my(y - 1) * w, yp = my(y + 1) * w
                                for x in 0..<w {
                                    ghp[y0 + x] = abs(dh[y0 + mx(x - 1)] - dh[y0 + mx(x + 1)])
                                    gvp[y0 + x] = abs(dv[ym + x] - dv[yp + x])
                                }
                            }
                        }
                    }
                }
            }
            sh = boxSum5(gh, width: w, height: h)
            sv = boxSum5(gv, width: w, height: h)
        }
        let epsilon: Float = 1e-10
        var green = f
        var weights = [Float](repeating: 0, count: n * 4)  // north, south, west, east
        f.withUnsafeBufferPointer { f in
            dh.withUnsafeBufferPointer { dh in
                dv.withUnsafeBufferPointer { dv in
                    sh.withUnsafeBufferPointer { sh in
                        sv.withUnsafeBufferPointer { sv in
                            green.withUnsafeMutableBufferPointer { g in
                                weights.withUnsafeMutableBufferPointer { wt in
                                    let gp = g.baseAddress!, wp = wt.baseAddress!
                                    rows(h) { y in
                                        let y0 = y * w
                                        let ym2 = my(y - 2) * w, ym1 = my(y - 1) * w, yp1 = my(y + 1) * w, yp2 = my(y + 2) * w
                                        for x in 0..<w {
                                            let a = sv[ym2 + x] + epsilon, b = sv[yp2 + x] + epsilon
                                            let c = sh[y0 + mx(x - 2)] + epsilon, d = sh[y0 + mx(x + 2)] + epsilon
                                            let wn = 1 / (a * a), ws = 1 / (b * b), ww = 1 / (c * c), we = 1 / (d * d)
                                            let i = (y0 + x) * 4
                                            wp[i] = wn
                                            wp[i + 1] = ws
                                            wp[i + 2] = ww
                                            wp[i + 3] = we
                                            guard color(x, y) != 1 else { continue }
                                            let north: Float = (dv[ym2 + x] + dv[ym1 + x] + dv[y0 + x]) / 3
                                            let south: Float = (dv[y0 + x] + dv[yp1 + x] + dv[yp2 + x]) / 3
                                            let west: Float = (dh[y0 + mx(x - 2)] + dh[y0 + mx(x - 1)] + dh[y0 + x]) / 3
                                            let east: Float = (dh[y0 + x] + dh[y0 + mx(x + 1)] + dh[y0 + mx(x + 2)]) / 3
                                            let difference: Float = (wn * north + ws * south + ww * west + we * east) / (wn + ws + ww + we)
                                            let estimate = f[y0 + x] + difference
                                            let channel = color(x, y)
                                            let blend = channel == 0 ? greenBlend.x : greenBlend.y
                                            guard blend > 0, let noise else {
                                                gp[y0 + x] = estimate
                                                continue
                                            }
                                            // With colour noise reduction off, an amplified sample can pass
                                            // too much noise to green. Use the same directional weights on
                                            // the measured greens. Protect real structure when the estimates
                                            // disagree by over four sensor deviations on the sqrt curve.
                                            let vertical = wn * f[ym1 + x] + ws * f[yp1 + x]
                                            let horizontal = ww * f[y0 + mx(x - 1)] + we * f[y0 + mx(x + 1)]
                                            let base = (vertical + horizontal) / (wn + ws + ww + we)
                                            let m = max(base, 0)
                                            let level = m * (m + 2 * curve.root)
                                            let v = max(4 * (noise.scale[channel] * level + noise.offset[channel]), 1e-14)
                                            let residual = estimate - base
                                            let weight = blend * (v / (v + residual * residual * (curve.knee + level)))
                                            gp[y0 + x] = estimate - weight * residual
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        // At the sampling limit two internally consistent green phases can
        // disagree. Leaving them separate prints a checkerboard into RGB.
        // Require strong evidence from both phases before changing a sample.
        green.withUnsafeMutableBufferPointer { greens in
            let dest = greens.baseAddress!
            rows(h) { y in
                for x in 0..<w {
                    let i = y * w + x
                    let diagonal = color(x, y) == 1
                    let offset = diagonal ? 1 : 0
                    let a = read(x - 1, y - offset), b = read(x + 1, y + offset)
                    let c = read(x + offset, y - 1), d = read(x - offset, y + 1)
                    let measured = read(x, y)
                    let u = diagonal ? measured : 0.5 * (a + b)
                    let v = diagonal ? 0.25 * (a + b + c + d) : 0.5 * (c + d)
                    let span = max(a, b, c, d) - min(a, b, c, d)
                    let spread = diagonal ? span : max(abs(a - b), abs(c - d))
                    let peak = max(0.002, u, v)
                    let variation = max(sh[i], sv[i]) / 25
                    let scatter = max(spread, 2 * variation * (peak + knee).squareRoot())
                    let threshold = max(0.1 * peak, 4 * scatter)
                    let gap = abs(u - v)
                    guard gap > threshold, min(u, v) >= 0 else { continue }
                    // A point or edge that stands out from sites of the same
                    // phase two steps away is detail, even if the other phase is flat.
                    let horizontal = max(abs(read(x - 2, y) - measured), abs(read(x + 2, y) - measured))
                    let vertical = max(abs(read(x, y - 2) - measured), abs(read(x, y + 2) - measured))
                    let limit = max(threshold, 4 * max(horizontal, vertical))
                    let t = min(1, max(0, (gap - limit) / limit))
                    // A geometric mean with a toe measured on linear Lightroom
                    // renders of alternating columns and rows, across all Bayer layouts.
                    let level = ((u + 0.024) * (v + 0.024)).squareRoot() - 0.024
                    dest[i] += t * t * (3 - 2 * t) * (curve.forward(level) - dest[i])
                }
            }
        }
        // Green minus red, and green minus blue: known at their own sites; at the other colour's
        // sites from its four diagonal neighbours.
        var gr = [Float](repeating: 0, count: n), gb = [Float](repeating: 0, count: n)
        f.withUnsafeBufferPointer { f in
            green.withUnsafeBufferPointer { g in
                gr.withUnsafeMutableBufferPointer { gr in
                    gb.withUnsafeMutableBufferPointer { gb in
                        let grp = gr.baseAddress!, gbp = gb.baseAddress!
                        rows(h) { y in
                            let y0 = y * w
                            for x in 0..<w where color(x, y) != 1 {
                                grp[y0 + x] = color(x, y) == 0 ? g[y0 + x] - f[y0 + x] : 0
                                gbp[y0 + x] = color(x, y) == 2 ? g[y0 + x] - f[y0 + x] : 0
                            }
                        }
                    }
                }
            }
        }
        for (target, own) in [(0, 2), (2, 0)] {
            // Fill the differences of colour `target` at the sites of colour `own`.
            let source = target == 0 ? gr : gb
            var filled = source
            source.withUnsafeBufferPointer { s in
                filled.withUnsafeMutableBufferPointer { out in
                    let op = out.baseAddress!
                    rows(h) { y in
                        let ym = my(y - 1) * w, yp = my(y + 1) * w, y0 = y * w
                        for x in 0..<w where color(x, y) == own {
                            op[y0 + x] = 0.25 * (s[ym + mx(x - 1)] + s[ym + mx(x + 1)] + s[yp + mx(x - 1)] + s[yp + mx(x + 1)])
                        }
                    }
                }
            }
            if target == 0 { gr = filled } else { gb = filled }
        }
        // At green sites: the four neighbours, weighted as green was.
        var out = [Float](repeating: 0, count: width * height * 3)
        f.withUnsafeBufferPointer { f in
            green.withUnsafeBufferPointer { g in
                gr.withUnsafeBufferPointer { gr in
                    gb.withUnsafeBufferPointer { gb in
                        weights.withUnsafeBufferPointer { wt in
                            out.withUnsafeMutableBufferPointer { o in
                                let op = o.baseAddress!
                                rows(height) { row in
                                    let y = row + reach
                                    let y0 = y * w, ym = y0 - w, yp = y0 + w
                                    for x in reach..<(reach + width) {
                                        let i = y0 + x
                                        let gv = g[i]
                                        var r: Float, b: Float
                                        switch color(x, y) {
                                        case 0:
                                            r = f[i]
                                            b = gv - gb[i]
                                        case 2:
                                            r = gv - gr[i]
                                            b = f[i]
                                        default:
                                            let wn = wt[i * 4], ws = wt[i * 4 + 1], ww = wt[i * 4 + 2], we = wt[i * 4 + 3]
                                            let total = wn + ws + ww + we
                                            let west = i - 1, east = i + 1, north = ym + x, south = yp + x
                                            let dr = (wn * gr[north] + ws * gr[south] + ww * gr[west] + we * gr[east]) / total
                                            let db = (wn * gb[north] + ws * gb[south] + ww * gb[west] + we * gb[east]) / total
                                            r = gv - dr
                                            b = gv - db
                                        }
                                        let j = (row * width + x - reach) * 3
                                        op[j] = curve.inverse(r)
                                        op[j + 1] = curve.inverse(gv)
                                        op[j + 2] = curve.inverse(b)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// Sums over 5 × 5 around each pixel, edges mirrored.
    static func boxSum5(_ a: [Float], width w: Int, height h: Int) -> [Float] {
        @inline(__always) func mx(_ x: Int) -> Int { x < 0 ? -x : (x >= w ? 2 * w - 2 - x : x) }
        @inline(__always) func my(_ y: Int) -> Int { y < 0 ? -y : (y >= h ? 2 * h - 2 - y : y) }
        var across = [Float](repeating: 0, count: w * h)
        a.withUnsafeBufferPointer { a in
            across.withUnsafeMutableBufferPointer { o in
                let op = o.baseAddress!
                rows(h) { y in
                    let y0 = y * w
                    for x in 0..<w { op[y0 + x] = a[y0 + mx(x - 2)] + a[y0 + mx(x - 1)] + a[y0 + x] + a[y0 + mx(x + 1)] + a[y0 + mx(x + 2)] }
                }
            }
        }
        var out = [Float](repeating: 0, count: w * h)
        across.withUnsafeBufferPointer { a in
            out.withUnsafeMutableBufferPointer { o in
                let op = o.baseAddress!
                rows(h) { y in
                    let r0 = my(y - 2) * w, r1 = my(y - 1) * w, r2 = y * w, r3 = my(y + 1) * w, r4 = my(y + 2) * w
                    for x in 0..<w { op[r2 + x] = a[r0 + x] + a[r1 + x] + a[r2 + x] + a[r3 + x] + a[r4 + x] }
                }
            }
        }
        return out
    }

    /// Runs `body` for every row, in parallel bands (of at least 8 rows, at most 64 of them). Each
    /// row's work must touch only its own outputs.
    static func rows(_ height: Int, alone: Bool = false, _ body: (Int) -> Void) {
        if alone {
            for y in 0..<height { body(y) }
            return
        }
        let bands = min(max(height / 8, 1), 64)
        each(bands) { band in
            for y in (band * height / bands)..<((band + 1) * height / bands) { body(y) }
        }
    }

    /// Runs `body` for every index, in parallel, each a task of its own: for a few large pieces of
    /// work. Each index's work must touch only its own outputs.
    static func each(_ count: Int, _ body: (Int) -> Void) {
        withoutActuallyEscaping(body) { body in
            let work = RowWork(body: body)
            DispatchQueue.concurrentPerform(iterations: count) { work.body($0) }
        }
    }
}

/// Work on rows that write disjoint outputs, run in parallel.
private struct RowWork: @unchecked Sendable {
    let body: (Int) -> Void
}

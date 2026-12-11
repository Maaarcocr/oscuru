import Foundation

/// The file's own lens warp (opcode list 3: WarpRectilinear, WarpRectilinear2 or WarpFisheye),
/// split the way the pipeline applies it, so that the picture is resampled once wherever it can be:
///
/// - One warp the same for every colour (`shared`) goes to the geometry stage's single resampling,
///   reported upright as `RawFacts.lens`: the file's own when it is a WarpRectilinear with one set of
///   coefficients, or the one for green; otherwise the WarpRectilinear closest to green's warp
///   (least squares over the picture).
/// - What is left of each colour's own warp (lateral chromatic aberration; the higher orders of the
///   newer warps) is resampled here, on the developed picture before the crop: a pixel takes colour
///   c from where c's own warp says the place the shared warp later brings to that pixel comes from.
///   Colours left within 0.01 pixel aren't touched.
/// - Gains that list 3 applies after the warp (GainMap, FixVignetteRadial) are taken at that place
///   too, the corrected picture being theirs.
///
/// Positions are pixel indices of the stage-3 picture (the active area), the DNG SDK's: pixel i at i.
package struct LensCorrection: Sendable {
    /// A WarpRectilinear with one set of coefficients: where a place of the corrected picture comes
    /// from, around `centre`, in units of `radius`.
    package struct Rectilinear: Equatable, Sendable {
        package var centre: (x: Double, y: Double)
        package var radius: Double
        /// kr0…kr3, on r⁰ … r⁶.
        package var radial: [Double]
        /// kt0, kt1.
        package var tangential: [Double]

        package static func == (a: Rectilinear, b: Rectilinear) -> Bool {
            a.centre == b.centre && a.radius == b.radius && a.radial == b.radial && a.tangential == b.tangential
        }

        /// Whether it moves nothing.
        package var isIdentity: Bool { radial == [1, 0, 0, 0] && tangential == [0, 0] }

        package func source(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
            let nx = (x - centre.x) / radius, ny = (y - centre.y) / radius
            let rr = min(nx * nx + ny * ny, 1)
            let ratio = radial[0] + rr * (radial[1] + rr * (radial[2] + rr * radial[3]))
            let tx = 2 * tangential[0] * nx * ny + tangential[1] * (rr + 2 * nx * nx)
            let ty = 2 * tangential[1] * nx * ny + tangential[0] * (rr + 2 * ny * ny)
            return (centre.x + radius * (nx * ratio + tx), centre.y + radius * (ny * ratio + ty))
        }

        /// The place whose `source` is (x, y), by Newton's method.
        package func place(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
            var px = x, py = y
            for _ in 0..<12 {
                let s = source(px, py)
                let ex = s.x - x, ey = s.y - y
                if ex * ex + ey * ey < 1e-14 { break }
                let nx = (px - centre.x) / radius, ny = (py - centre.y) / radius
                let rr = nx * nx + ny * ny
                let ratio = radial[0] + rr * (radial[1] + rr * (radial[2] + rr * radial[3]))
                let slope = rr < 1 ? radial[1] + rr * (2 * radial[2] + 3 * rr * radial[3]) : 0
                let (k0, k1) = (tangential[0], tangential[1])
                let a = ratio + 2 * slope * nx * nx + 2 * k0 * ny + 6 * k1 * nx
                let b = 2 * slope * nx * ny + 2 * k0 * nx + 2 * k1 * ny
                let d = ratio + 2 * slope * ny * ny + 6 * k0 * ny + 2 * k1 * nx
                let det = a * d - b * b
                guard abs(det) > 1e-12 else { break }
                px -= (d * ex - b * ey) / det
                py -= (a * ey - b * ex) / det
            }
            return (px, py)
        }

        /// The same warp for the picture cropped to `crop` and turned upright by TIFF orientation
        /// `orientation`, as the geometry stage takes it: positions in fractions of that picture, pixel
        /// i's centre at (i + 0.5) / size, the radius the largest distance from the centre to its
        /// corners.
        func upright(crop: RawRect, orientation: Int) -> RenderPlan.WarpRectilinear {
            let w = Double(crop.width), h = Double(crop.height)
            let cx = centre.x - Double(crop.x) + 0.5, cy = centre.y - Double(crop.y) + 0.5
            let corner = max(hypot(cx, cy), hypot(w - cx, cy), hypot(cx, h - cy), hypot(w - cx, h - cy))
            let s = corner / radius
            let radial = self.radial.enumerated().map { $0.element * pow(s, Double(2 * $0.offset)) }
            let k0 = tangential[0] * s, k1 = tangential[1] * s
            // Upright (x, y) is stored (m00 x + m01 y + ox, m10 x + m11 y + oy).
            let o = LensCorrection.orientation(orientation, width: w, height: h)
            let quarter = orientation >= 5
            let uw = quarter ? h : w, uh = quarter ? w : h
            // The centre, upright: the inverse of an orthogonal map is its transpose.
            let dx = cx - o.offset.x, dy = cy - o.offset.y
            let ux = o.m[0] * dx + o.m[2] * dy, uy = o.m[1] * dx + o.m[3] * dy
            // The tangential terms, upright: T'(n) = M⁻¹ T(M n), read at n = (1, 0), where
            // T(1, 0) = (3 kt1, kt0).
            func t(_ nx: Double, _ ny: Double) -> (Double, Double) {
                let rr = nx * nx + ny * ny
                return (2 * k0 * nx * ny + k1 * (rr + 2 * nx * nx), 2 * k1 * nx * ny + k0 * (rr + 2 * ny * ny))
            }
            let (tx, ty) = t(o.m[0], o.m[2])
            let back = (o.m[0] * tx + o.m[2] * ty, o.m[1] * tx + o.m[3] * ty)
            return RenderPlan.WarpRectilinear(radial: radial, tangential: [back.1, back.0 / 3], centre: [ux / uw, uy / uh])
        }
    }

    /// Where upright continuous position (x, y) is in the stored picture of size `width` ×
    /// `height`, as `RawDeveloper.oriented` lays pixels out: a signed permutation `m` (row by row)
    /// and an offset.
    static func orientation(_ orientation: Int, width w: Double, height h: Double) -> (m: [Double], offset: (x: Double, y: Double)) {
        switch orientation {
        case 2: return ([-1, 0, 0, 1], (w, 0))
        case 3: return ([-1, 0, 0, -1], (w, h))
        case 4: return ([1, 0, 0, -1], (0, h))
        case 5: return ([0, 1, 1, 0], (0, 0))
        case 6: return ([0, 1, -1, 0], (0, h))
        case 7: return ([0, -1, -1, 0], (w, h))
        case 8: return ([0, -1, 1, 0], (w, 0))
        default: return ([1, 0, 0, 1], (0, 0))
        }
    }

    package let warp: LensWarp
    /// The stage-3 picture's size.
    package let bounds: (width: Int, height: Int)
    package let pixelAspect: Double
    package let shared: Rectilinear
    /// For each colour, whether its own warp is left to do here.
    package let residual: [Bool]

    /// The correction for `warp` on a stage-3 picture `bounds` big whose crop is `crop`, or nil when
    /// it is no warp at all.
    init?(_ warp: LensWarp, bounds: (width: Int, height: Int), crop: RawRect, pixelAspect: Double) {
        self.warp = warp
        self.bounds = bounds
        self.pixelAspect = pixelAspect
        let green = min(1, warp.planes.count - 1)
        let w = Double(bounds.width), h = Double(bounds.height)
        let cx = warp.centre.x * w, cy = warp.centre.y * h
        let radius = max(hypot(cx, cy), hypot(w - cx, cy), hypot(cx, h - cy), hypot(w - cx, h - cy))
        // Points over the crop, for the fit and for measuring what is left.
        var points: [(Double, Double)] = []
        for j in 0...32 {
            for i in 0...32 {
                points.append((Double(crop.x) + Double(i) / 32 * Double(crop.width - 1), Double(crop.y) + Double(j) / 32 * Double(crop.height - 1)))
            }
        }
        let shared: Rectilinear
        if case .rectilinear = warp.kind, pixelAspect == 1 {
            let p = warp.plane(green)
            shared = Rectilinear(centre: (cx, cy), radius: radius, radial: p.radial, tangential: p.tangential)
        } else {
            shared = LensCorrection.fit(warp, plane: green, centre: (cx, cy), radius: radius, points: points, bounds: bounds, pixelAspect: pixelAspect)
        }
        let residual = (0..<3).map { c in
            points.contains { q in
                let p = shared.place(q.0, q.1)
                let s = warp.source(p.x, p.y, plane: c, width: bounds.width, height: bounds.height, pixelAspect: pixelAspect)
                return hypot(s.x - q.0, s.y - q.1) > 0.01
            }
        }
        if shared.isIdentity, !residual.contains(true) { return nil }
        self.shared = shared
        self.residual = residual
    }

    /// How far, in pixels, a colour's own warp takes any pixel of `crop` from where the shared warp
    /// would: what a part of the picture resampled here reads beyond itself.
    package func reach(crop: RawRect) -> Double {
        guard residual.contains(true) else { return 0 }
        var most = 0.0
        for j in 0...32 {
            for i in 0...32 {
                let q = (Double(crop.x) + Double(i) / 32 * Double(crop.width - 1), Double(crop.y) + Double(j) / 32 * Double(crop.height - 1))
                let p = shared.place(q.0, q.1)
                for c in 0..<3 where residual[c] {
                    let s = warp.source(p.x, p.y, plane: c, width: bounds.width, height: bounds.height, pixelAspect: pixelAspect)
                    most = max(most, hypot(s.x - q.0, s.y - q.1))
                }
            }
        }
        return most
    }

    /// The WarpRectilinear closest to `plane`'s warp at `points` (least squares on where each comes
    /// from), around the warp's own centre.
    static func fit(
        _ warp: LensWarp, plane: Int, centre: (x: Double, y: Double), radius: Double, points: [(Double, Double)], bounds: (width: Int, height: Int), pixelAspect: Double
    ) -> Rectilinear {
        // Unknowns kr0…kr3, kt0, kt1; two equations a point.
        var normal = [Double](repeating: 0, count: 36), right = [Double](repeating: 0, count: 6)
        for (x, y) in points {
            let s = warp.source(x, y, plane: plane, width: bounds.width, height: bounds.height, pixelAspect: pixelAspect)
            let nx = (x - centre.x) / radius, ny = (y - centre.y) / radius
            let rr = min(nx * nx + ny * ny, 1)
            let rows: [([Double], Double)] = [
                ([nx, nx * rr, nx * rr * rr, nx * rr * rr * rr, 2 * nx * ny, rr + 2 * nx * nx], (s.x - centre.x) / radius),
                ([ny, ny * rr, ny * rr * rr, ny * rr * rr * rr, rr + 2 * ny * ny, 2 * nx * ny], (s.y - centre.y) / radius),
            ]
            for (row, target) in rows {
                for i in 0..<6 {
                    right[i] += row[i] * target
                    for j in 0..<6 { normal[i * 6 + j] += row[i] * row[j] }
                }
            }
        }
        let k = solve(normal, right) ?? [1, 0, 0, 0, 0, 0]
        return Rectilinear(centre: centre, radius: radius, radial: Array(k[0..<4]), tangential: [k[4], k[5]])
    }

    /// Solves the symmetric system `a` x = `b` (n × n, row by row) by Gaussian elimination with
    /// partial pivoting; nil when it is singular.
    static func solve(_ a: [Double], _ b: [Double]) -> [Double]? {
        let n = b.count
        var m = a, v = b
        for col in 0..<n {
            var pivot = col
            for row in (col + 1)..<n where abs(m[row * n + col]) > abs(m[pivot * n + col]) { pivot = row }
            guard abs(m[pivot * n + col]) > 1e-300 else { return nil }
            if pivot != col {
                for j in 0..<n { m.swapAt(col * n + j, pivot * n + j) }
                v.swapAt(col, pivot)
            }
            for row in (col + 1)..<n {
                let f = m[row * n + col] / m[col * n + col]
                if f == 0 { continue }
                for j in col..<n { m[row * n + j] -= f * m[col * n + j] }
                v[row] -= f * v[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = v[row]
            for j in (row + 1)..<n { sum -= m[row * n + j] * x[j] }
            x[row] = sum / m[row * n + row]
        }
        return x
    }

    /// Applies the colours' own warps to `image` (the stage-3 picture, three planes) inside `crop`,
    /// and then `after`, list 3's opcodes after the warp: gains at the places the shared warp brings
    /// to each pixel, the rest as they are.
    func apply(to image: inout RawImage, crop: RawRect, after: [RawOpcode], vignetting: [Double], cfa: ColorFilterArray?) {
        let positional = after.indices.filter {
            switch after[$0].operation {
            case .gainMap, .fixVignetteRadial: return true
            default: return false
            }
        }
        guard residual.contains(true) || !positional.isEmpty else {
            for (opcode, strength) in zip(after, vignetting) {
                opcode.apply(to: &image, bounds: bounds, cfa: cfa, stage: 3, pixelAspect: pixelAspect, vignetting: strength)
            }
            return
        }
        let source = image
        let width = image.width, planes = image.planes
        let residual = self.residual, warp = self.warp, bounds = self.bounds, pixelAspect = self.pixelAspect, shared = self.shared
        let gains: [(Double, Double, Int) -> Double] = positional.map { index in
            let strength = vignetting[index]
            switch after[index].operation {
            case .gainMap(let area, let map):
                return { x, y, plane in
                    guard plane >= area.plane, plane < area.plane + area.planes else { return 1 }
                    let g = Double(map.gain(at: x, y, plane: plane, width: bounds.width, height: bounds.height))
                    return strength == 1 ? g : pow(max(g, 0), strength)
                }
            case .fixVignetteRadial(let k, let centre):
                let gain = RawOpcode.vignetteGains(k, centre: centre, bounds: bounds, pixelAspect: pixelAspect, strength: strength)
                return { x, y, _ in gain(x, y) }
            default:
                return { _, _, _ in 1 }
            }
        }
        image.samples.withUnsafeMutableBufferPointer { out in
            let op = out.baseAddress!
            source.samples.withUnsafeBufferPointer { s in
                Demosaic.rows(crop.height) { row in
                    let y = crop.y + row
                    for x in crop.x..<crop.maxX {
                        let place = shared.place(Double(x), Double(y))
                        let i = (y * width + x) * planes
                        for c in 0..<min(planes, 3) {
                            var value = s[i + c]
                            if residual[c] {
                                let from = warp.source(place.x, place.y, plane: c, width: bounds.width, height: bounds.height, pixelAspect: pixelAspect)
                                value = LensCorrection.catmullRom(s, width: width, height: source.height, planes: planes, plane: c, from.x, from.y)
                            }
                            var gain = 1.0
                            for g in gains { gain *= g(place.x, place.y, c) }
                            op[i + c] = value * Float(gain)
                        }
                    }
                }
            }
        }
        for (index, opcode) in after.enumerated() where !positional.contains(index) {
            opcode.apply(to: &image, bounds: bounds, cfa: cfa, stage: 3, pixelAspect: pixelAspect, vignetting: vignetting[index])
        }
    }

    /// Catmull-Rom (Keys, a = −0.5) at pixel-index position (x, y) of one plane, edges clamped.
    @inline(__always)
    static func catmullRom(_ s: UnsafeBufferPointer<Float>, width: Int, height: Int, planes: Int, plane: Int, _ x: Double, _ y: Double) -> Float {
        let fx = x.rounded(.down), fy = y.rounded(.down)
        let tx = Float(x - fx), ty = Float(y - fy)
        let x0 = Int(fx), y0 = Int(fy)
        func weights(_ t: Float) -> (Float, Float, Float, Float) {
            let t2 = t * t, t3 = t2 * t
            return (-0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1, -1.5 * t3 + 2 * t2 + 0.5 * t, 0.5 * t3 - 0.5 * t2)
        }
        let wx = weights(tx), wy = weights(ty)
        let wxs = [wx.0, wx.1, wx.2, wx.3], wys = [wy.0, wy.1, wy.2, wy.3]
        var sum: Float = 0
        for j in 0..<4 {
            let yy = min(max(y0 - 1 + j, 0), height - 1)
            var rowSum: Float = 0
            for i in 0..<4 {
                let xx = min(max(x0 - 1 + i, 0), width - 1)
                rowSum += wxs[i] * s[(yy * width + xx) * planes + plane]
            }
            sum += wys[j] * rowSum
        }
        return sum
    }
}

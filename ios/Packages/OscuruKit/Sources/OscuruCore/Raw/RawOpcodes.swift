import Foundation

/// One correction from a DNG opcode list (DNG 1.7.1, chapter 7): what the camera asks a reader to
/// do to its picture as read (list 1), just after linearization (list 2) or just after
/// demosaicing (list 3).
public struct RawOpcode: Equatable, Sendable {
    public var id: Int
    /// The DNG version the opcode was defined in.
    public var version: Int
    /// A reader may leave an optional opcode out.
    public var optional: Bool
    /// Only full-quality processing needs it; a preview may skip it.
    public var skipForPreview: Bool
    public var operation: Operation

    public enum Operation: Equatable, Sendable {
        /// Geometric distortion and lateral chromatic aberration of a rectilinear lens: per plane
        /// (or one for all), radial and tangential coefficients, around `centre`.
        case warpRectilinear(LensWarp)
        /// The same, for a fisheye lens mapped to a perspective projection.
        case warpFisheye(LensWarp)
        /// A radially symmetric gain: 1 + k0 r² + k1 r⁴ + k2 r⁶ + k3 r⁸ + k4 r¹⁰.
        case fixVignetteRadial(coefficients: [Double], centre: (x: Double, y: Double))
        /// Photosites marked with `constant` are filled from their neighbours.
        case fixBadPixelsConstant(constant: Int, bayerPhase: Int)
        /// Listed photosites and rectangles are filled from their neighbours.
        case fixBadPixelsList(bayerPhase: Int, points: [(x: Int, y: Int)], rectangles: [RawRect])
        case trimBounds(RawRect)
        case mapTable(OpcodeArea, table: [UInt16])
        case mapPolynomial(OpcodeArea, coefficients: [Double])
        case gainMap(OpcodeArea, GainMap)
        case deltaPerRow(OpcodeArea, [Float])
        case deltaPerColumn(OpcodeArea, [Float])
        case scalePerRow(OpcodeArea, [Float])
        case scalePerColumn(OpcodeArea, [Float])
        /// An opcode this reader doesn't know.
        case unknown

        public static func == (a: Operation, b: Operation) -> Bool {
            switch (a, b) {
            case (.warpRectilinear(let x), .warpRectilinear(let y)), (.warpFisheye(let x), .warpFisheye(let y)): return x == y
            case (.fixVignetteRadial(let k1, let c1), .fixVignetteRadial(let k2, let c2)): return k1 == k2 && c1 == c2
            case (.fixBadPixelsConstant(let c1, let p1), .fixBadPixelsConstant(let c2, let p2)): return c1 == c2 && p1 == p2
            case (.fixBadPixelsList(let p1, let a, let r1), .fixBadPixelsList(let p2, let b, let r2)):
                return p1 == p2 && r1 == r2 && a.count == b.count && zip(a, b).allSatisfy { $0 == $1 }
            case (.trimBounds(let x), .trimBounds(let y)): return x == y
            case (.mapTable(let a1, let t1), .mapTable(let a2, let t2)): return a1 == a2 && t1 == t2
            case (.mapPolynomial(let a1, let c1), .mapPolynomial(let a2, let c2)): return a1 == a2 && c1 == c2
            case (.gainMap(let a1, let m1), .gainMap(let a2, let m2)): return a1 == a2 && m1 == m2
            case (.deltaPerRow(let a1, let v1), .deltaPerRow(let a2, let v2)), (.deltaPerColumn(let a1, let v1), .deltaPerColumn(let a2, let v2)),
                (.scalePerRow(let a1, let v1), .scalePerRow(let a2, let v2)), (.scalePerColumn(let a1, let v1), .scalePerColumn(let a2, let v2)):
                return a1 == a2 && v1 == v2
            case (.unknown, .unknown): return true
            default: return false
            }
        }
    }

    /// Reads an opcode list (always big-endian). The DNG 1.6 skip rule is applied here: an optional
    /// WarpRectilinear2 replaces a WarpRectilinear or WarpFisheye straight after it.
    static func list(_ bytes: [UInt8]) throws -> [RawOpcode] {
        var reader = ByteReader(bytes)
        let count = try reader.u32()
        guard count <= 4096 else { throw RawNegative.Failure.damaged("a list of corrections is too long") }
        var opcodes: [RawOpcode] = []
        var skipNextWarp = false
        for _ in 0..<count {
            let id = try reader.u32()
            let version = try reader.u32()
            let flags = try reader.u32()
            let size = try reader.u32()
            guard size <= reader.remaining else { throw RawNegative.Failure.damaged("a correction runs past its list") }
            let parameters = Array(bytes[reader.position..<(reader.position + size)])
            reader.position += size
            let isWarp = id == 1 || id == 2
            if skipNextWarp, isWarp {
                skipNextWarp = false
                continue
            }
            skipNextWarp = false
            let operation = (try? RawOpcode.operation(id: id, parameters)) ?? .unknown
            if id == 14, flags & 1 != 0 { skipNextWarp = true }
            opcodes.append(RawOpcode(id: id, version: version, optional: flags & 1 != 0, skipForPreview: flags & 2 != 0, operation: operation))
        }
        return opcodes
    }

    static func operation(id: Int, _ bytes: [UInt8]) throws -> Operation {
        var r = ByteReader(bytes)
        switch id {
        case 1:
            let sets = try r.u32()
            guard (1...4).contains(sets) else { return .unknown }
            var planes: [LensWarp.Plane] = []
            for _ in 0..<sets {
                let radial = try (0..<4).map { _ in try r.f64() }
                let tangential = try (0..<2).map { _ in try r.f64() }
                planes.append(LensWarp.Plane(radial: radial, tangential: tangential))
            }
            let cx = try r.f64(), cy = try r.f64()
            return .warpRectilinear(LensWarp(planes: planes, centre: (cx, cy), kind: .rectilinear))
        case 14:
            let sets = try r.u32()
            guard (1...4).contains(sets) else { return .unknown }
            var planes: [LensWarp.Plane] = []
            for _ in 0..<sets {
                let radial = try (0..<15).map { _ in try r.f64() }
                let tangential = try (0..<2).map { _ in try r.f64() }
                let minimum = try r.f64(), maximum = try r.f64()
                planes.append(LensWarp.Plane(radial: radial, tangential: tangential, validRadius: (minimum, maximum)))
            }
            let cx = try r.f64(), cy = try r.f64()
            let reciprocal = try r.u32() != 0
            return .warpRectilinear(LensWarp(planes: planes, centre: (cx, cy), kind: .rectilinear2(reciprocal: reciprocal)))
        case 2:
            let sets = try r.u32()
            guard (1...4).contains(sets) else { return .unknown }
            var planes: [LensWarp.Plane] = []
            for _ in 0..<sets { planes.append(LensWarp.Plane(radial: try (0..<4).map { _ in try r.f64() }, tangential: [0, 0])) }
            let cx = try r.f64(), cy = try r.f64()
            return .warpFisheye(LensWarp(planes: planes, centre: (cx, cy), kind: .fisheye))
        case 3:
            let k = try (0..<5).map { _ in try r.f64() }
            let cx = try r.f64(), cy = try r.f64()
            return .fixVignetteRadial(coefficients: k, centre: (cx, cy))
        case 4:
            return .fixBadPixelsConstant(constant: try r.u32(), bayerPhase: try r.u32())
        case 5:
            let phase = try r.u32(), pointCount = try r.u32(), rectCount = try r.u32()
            guard pointCount <= 1 << 22, rectCount <= 1 << 20 else { return .unknown }
            var points: [(x: Int, y: Int)] = []
            for _ in 0..<pointCount {
                let row = try r.u32(), column = try r.u32()
                points.append((column, row))
            }
            var rects: [RawRect] = []
            for _ in 0..<rectCount {
                let top = try r.u32(), left = try r.u32(), bottom = try r.u32(), right = try r.u32()
                rects.append(RawRect(x: left, y: top, width: right - left, height: bottom - top))
            }
            return .fixBadPixelsList(bayerPhase: phase, points: points, rectangles: rects)
        case 6:
            let top = try r.u32(), left = try r.u32(), bottom = try r.u32(), right = try r.u32()
            return .trimBounds(RawRect(x: left, y: top, width: right - left, height: bottom - top))
        case 7:
            let area = try OpcodeArea(&r)
            let size = try r.u32()
            guard (1...65536).contains(size) else { return .unknown }
            return .mapTable(area, table: try (0..<size).map { _ in UInt16(try r.u16()) })
        case 8:
            let area = try OpcodeArea(&r)
            let degree = try r.u32()
            guard degree <= 8 else { return .unknown }
            return .mapPolynomial(area, coefficients: try (0...degree).map { _ in try r.f64() })
        case 9:
            let area = try OpcodeArea(&r)
            return .gainMap(area, try GainMap(&r))
        case 10, 11, 12, 13:
            let area = try OpcodeArea(&r)
            let count = try r.u32()
            guard count <= 1 << 20 else { return .unknown }
            let values = try (0..<count).map { _ in try r.f32() }
            switch id {
            case 10: return .deltaPerRow(area, values)
            case 11: return .deltaPerColumn(area, values)
            case 12: return .scalePerRow(area, values)
            default: return .scalePerColumn(area, values)
            }
        default:
            return .unknown
        }
    }
}

/// Where an opcode applies: a rectangle, a range of planes, and every `rowPitch`th row and
/// `columnPitch`th column from its top-left corner.
public struct OpcodeArea: Equatable, Sendable {
    public var rect: RawRect
    public var plane: Int
    public var planes: Int
    public var rowPitch: Int
    public var columnPitch: Int

    init(_ r: inout ByteReader) throws {
        let top = try r.i32(), left = try r.i32(), bottom = try r.i32(), right = try r.i32()
        rect = RawRect(x: left, y: top, width: right - left, height: bottom - top)
        plane = try r.u32()
        planes = try r.u32()
        rowPitch = max(1, try r.u32())
        columnPitch = max(1, try r.u32())
        guard planes >= 1 else { throw RawNegative.Failure.damaged("a correction applies to no planes") }
    }

    init(rect: RawRect, plane: Int = 0, planes: Int = 1, rowPitch: Int = 1, columnPitch: Int = 1) {
        self.rect = rect
        self.plane = plane
        self.planes = planes
        self.rowPitch = rowPitch
        self.columnPitch = columnPitch
    }

    /// Whether (x, y) of the stage image is one of the area's pixels.
    @inline(__always)
    func contains(_ x: Int, _ y: Int) -> Bool {
        x >= rect.x && x < rect.maxX && y >= rect.y && y < rect.maxY && (y - rect.y) % rowPitch == 0 && (x - rect.x) % columnPitch == 0
    }
}

/// A gain map: a grid of gains over the image (relative coordinates), bilinear inside, edges
/// replicated outside.
public struct GainMap: Equatable, Sendable {
    public var pointsV: Int
    public var pointsH: Int
    public var spacingV: Double
    public var spacingH: Double
    public var originV: Double
    public var originH: Double
    public var planes: Int
    /// Row after row of points, each point's gains for every plane.
    public var gains: [Float]

    init(_ r: inout ByteReader) throws {
        pointsV = try r.u32()
        pointsH = try r.u32()
        spacingV = try r.f64()
        spacingH = try r.f64()
        originV = try r.f64()
        originH = try r.f64()
        planes = try r.u32()
        guard pointsV >= 1, pointsH >= 1, planes >= 1, pointsV * pointsH * planes <= 1 << 24 else { throw RawNegative.Failure.damaged("a gain map has no points") }
        gains = try (0..<(pointsV * pointsH * planes)).map { _ in try r.f32() }
    }

    init(pointsV: Int, pointsH: Int, spacingV: Double, spacingH: Double, originV: Double, originH: Double, planes: Int, gains: [Float]) {
        self.pointsV = pointsV
        self.pointsH = pointsH
        self.spacingV = spacingV
        self.spacingH = spacingH
        self.originV = originV
        self.originH = originH
        self.planes = planes
        self.gains = gains
    }

    /// The gain at pixel (x, y) of an image `width` × `height`, for `plane` (the last plane serves
    /// for any beyond it). Pixel centres are at half-pixel positions, as the SDK samples them.
    func gain(_ x: Int, _ y: Int, plane: Int, width: Int, height: Int) -> Float {
        gain(at: Double(x), Double(y), plane: plane, width: width, height: height)
    }

    /// The gain at a place between pixels: (x, y) in pixel indices, pixel i at i.
    package func gain(at x: Double, _ y: Double, plane: Int, width: Int, height: Int) -> Float {
        let mapPlane = min(plane, planes - 1)
        func index(_ position: Double, origin: Double, spacing: Double, points: Int) -> (Int, Int, Double) {
            let f = spacing > 0 ? (position - origin) / spacing : 0
            if f <= 0 || points == 1 { return (0, 0, 0) }
            let last = Double(points - 1)
            if f >= last { return (points - 1, points - 1, 0) }
            let low = Int(f)
            return (low, low + 1, f - Double(low))
        }
        let (r0, r1, fr) = index((y + 0.5) / Double(height), origin: originV, spacing: spacingV, points: pointsV)
        let (c0, c1, fc) = index((x + 0.5) / Double(width), origin: originH, spacing: spacingH, points: pointsH)
        func at(_ row: Int, _ column: Int) -> Double { Double(gains[(row * pointsH + column) * planes + mapPlane]) }
        let top = at(r0, c0) * (1 - fc) + at(r0, c1) * fc
        let bottom = at(r1, c0) * (1 - fc) + at(r1, c1) * fc
        return Float(top * (1 - fr) + bottom * fr)
    }

    /// Where pixel i of `count` along an axis falls among the map's points: the points before and
    /// after it and how far between them (as `gain` finds them).
    func place(_ i: Int, of count: Int, vertical: Bool) -> (low: Int, high: Int, fraction: Double) {
        let (origin, spacing, points) = vertical ? (originV, spacingV, pointsV) : (originH, spacingH, pointsH)
        let f = spacing > 0 ? ((Double(i) + 0.5) / Double(count) - origin) / spacing : 0
        if f <= 0 || points == 1 { return (0, 0, 0) }
        let last = Double(points - 1)
        if f >= last { return (points - 1, points - 1, 0) }
        let low = Int(f)
        return (low, low + 1, f - Double(low))
    }
}

/// A lens warp from a DNG opcode: for each plane, where a pixel of the corrected image comes from
/// in the file's image.
public struct LensWarp: Equatable, Sendable {
    public struct Plane: Equatable, Sendable {
        /// kr0…kr3 for WarpRectilinear and WarpFisheye; kr0…kr14 for WarpRectilinear2.
        public var radial: [Double]
        public var tangential: [Double]
        /// WarpRectilinear2's valid range of normalized radius.
        public var validRadius: (Double, Double) = (0, 1)

        public static func == (a: Plane, b: Plane) -> Bool { a.radial == b.radial && a.tangential == b.tangential && a.validRadius == b.validRadius }
    }

    public enum Kind: Equatable, Sendable {
        case rectilinear
        case rectilinear2(reciprocal: Bool)
        case fisheye
    }

    /// One set for every plane, or one per plane.
    public var planes: [Plane]
    /// Normalized optical centre (0…1 across the image).
    public var centre: (x: Double, y: Double)
    public var kind: Kind

    public static func == (a: LensWarp, b: LensWarp) -> Bool { a.planes == b.planes && a.centre == b.centre && a.kind == b.kind }

    package func plane(_ index: Int) -> Plane { planes[min(index, planes.count - 1)] }

    /// The warp's frame on an image `width` × `height` of pixels `pixelAspect` times as tall as
    /// wide, as the DNG SDK takes it: the centre (pixel indices), the radius positions are
    /// normalized by (the largest distance from the centre to the corners, in square pixels), and the
    /// vertical scale to square pixels.
    package func frame(width: Int, height: Int, pixelAspect: Double = 1) -> (cx: Double, cy: Double, m: Double, scaleV: Double) {
        let cx = centre.x * Double(width), cy = centre.y * Double(height)
        let scaleV = 1 / pixelAspect
        let squareHeight = (Double(height) * scaleV).rounded()
        let scy = centre.y * squareHeight
        let m = max(hypot(cx, scy), hypot(Double(width) - cx, scy), hypot(cx, squareHeight - scy), hypot(Double(width) - cx, squareHeight - scy))
        return (cx, cy, m, scaleV)
    }

    /// Whether every plane warps alike.
    var isShared: Bool { planes.count == 1 || planes.dropFirst().allSatisfy { $0 == planes[0] } }

    /// Where pixel (x, y) of the corrected image takes `plane` from, in the file's image, for an
    /// image `width` × `height` whose pixels are `pixelAspect` times as tall as wide. Positions are
    /// pixel indices, as the DNG SDK takes them: the centre is at `centre` × size, and the radius
    /// is normalized by the largest distance from the centre to the image's corners.
    package func source(_ x: Double, _ y: Double, plane index: Int, width: Int, height: Int, pixelAspect: Double = 1) -> (x: Double, y: Double) {
        let p = plane(index)
        let (cx, cy, m, scaleV) = frame(width: width, height: height, pixelAspect: pixelAspect)
        let dx = x - cx, dy = y - cy
        let nx = dx / m, ny = dy / m * scaleV
        let rr = min(nx * nx + ny * ny, 1)
        switch kind {
        case .rectilinear:
            let k = p.radial
            let ratio = k[0] + rr * (k[1] + rr * (k[2] + rr * k[3]))
            let tx = p.tangential[0] * 2 * nx * ny + p.tangential[1] * (rr + 2 * nx * nx)
            let ty = p.tangential[1] * 2 * nx * ny + p.tangential[0] * (rr + 2 * ny * ny)
            return (cx + dx * ratio + m * tx, cy + dy * ratio + m * ty / scaleV)
        case .rectilinear2(let reciprocal):
            let r = rr.squareRoot()
            let clamped = min(max(r, p.validRadius.0), p.validRadius.1)
            var f = 0.0
            for power in stride(from: p.radial.count - 1, through: 0, by: -1) { f = f * clamped + p.radial[power] }
            let ratio = reciprocal ? (f != 0 ? 1 / f : 1) : f
            let tx = p.tangential[0] * 2 * nx * ny + p.tangential[1] * (rr + 2 * nx * nx)
            let ty = p.tangential[1] * 2 * nx * ny + p.tangential[0] * (rr + 2 * ny * ny)
            return (cx + dx * ratio + m * tx, cy + dy * ratio + m * ty / scaleV)
        case .fisheye:
            let r = rr.squareRoot()
            guard r > 0 else { return (cx, cy) }
            let theta = atan(r)
            let t2 = theta * theta
            let k = p.radial
            let f = (k[0] * theta + k[1] * theta * t2 + k[2] * theta * t2 * t2 + k[3] * theta * t2 * t2 * t2) / r
            return (cx + dx * f, cy + dy * f)
        }
    }
}

// MARK: - Applying opcodes on the CPU

/// A picture of float samples, planes interleaved, row after row: a stage of the developer on the
/// CPU. `origin` is where its top-left pixel is in the stage's own coordinates (the active area's
/// for stages 2 and 3), so a region can be processed like the whole.
package struct RawImage: Sendable {
    package var width: Int
    package var height: Int
    package var planes: Int
    package var samples: [Float]
    package var origin = (x: 0, y: 0)

    package init(width: Int, height: Int, planes: Int, samples: [Float]? = nil, origin: (x: Int, y: Int) = (0, 0)) {
        self.width = width
        self.height = height
        self.planes = planes
        self.samples = samples ?? [Float](repeating: 0, count: width * height * planes)
        self.origin = origin
    }

    @inline(__always)
    package subscript(x: Int, y: Int, plane: Int) -> Float {
        get { samples[(y * width + x) * planes + plane] }
        set { samples[(y * width + x) * planes + plane] = newValue }
    }
}

extension RawOpcode {
    /// The lens warp, for a warp opcode.
    package var warp: LensWarp? {
        switch operation {
        case .warpRectilinear(let warp), .warpFisheye(let warp): return warp
        default: return nil
        }
    }

    /// Whether the opcode changes each sample from that sample alone (and its place), so that it
    /// can run on any part of the picture on its own; the bad-pixel fixes read their neighbours.
    package var isPointwise: Bool {
        switch operation {
        case .fixBadPixelsConstant, .fixBadPixelsList: return false
        default: return true
        }
    }

    /// Applies a pointwise or local opcode to `image`, part of a stage image `bounds` big. `cfa`
    /// is the mosaic's pattern from the stage image's origin (for the bad-pixel fixes); `stage` is
    /// 1 for the stored samples (logical range 0…65535) or 2 and 3 after linearization (0…1, but
    /// left unclipped: Oscuru keeps light above the sensor's white for highlight recovery).
    /// The developer handles warps and supplies any camera calibration before applying the list.
    func apply(to image: inout RawImage, bounds: (width: Int, height: Int), cfa: ColorFilterArray?, stage: Int, pixelAspect: Double = 1) {
        let top: Float = stage == 1 ? 65535 : .infinity
        let unit: Double = stage == 1 ? 65535 : 1
        func each(_ area: OpcodeArea, _ body: (Int, Int, Int, Int, Int) -> Void) {
            // body(x, y in the image; stage x, stage y; plane)
            let rect = area.rect.intersection(RawRect(x: image.origin.x, y: image.origin.y, width: image.width, height: image.height))
            guard !rect.isEmpty else { return }
            for plane in area.plane..<min(area.plane + area.planes, image.planes) {
                var sy = rect.y
                // The first affected row at or after rect.y.
                let rowOffset = (sy - area.rect.y) % area.rowPitch
                if rowOffset != 0 { sy += area.rowPitch - rowOffset }
                while sy < rect.maxY {
                    var sx = rect.x
                    let columnOffset = (sx - area.rect.x) % area.columnPitch
                    if columnOffset != 0 { sx += area.columnPitch - columnOffset }
                    while sx < rect.maxX {
                        body(sx - image.origin.x, sy - image.origin.y, sx, sy, plane)
                        sx += area.columnPitch
                    }
                    sy += area.rowPitch
                }
            }
        }
        switch operation {
        case .mapTable(let area, let table):
            let last = table.count - 1
            each(area) { x, y, _, _, plane in
                let v = Double(image[x, y, plane]) * (stage == 1 ? 1 : 65535)
                let clamped = min(max(v, 0), Double(last))
                let low = Int(clamped), high = min(low + 1, last)
                let f = clamped - Double(low)
                let mapped = (Double(table[low]) * (1 - f) + Double(table[high]) * f) / (stage == 1 ? 1 : 65535)
                image[x, y, plane] = Float(mapped)
            }
        case .mapPolynomial(let area, let coefficients):
            each(area) { x, y, _, _, plane in
                let v = Double(image[x, y, plane]) / unit
                var sum = 0.0
                for c in coefficients.reversed() { sum = sum * v + c }
                image[x, y, plane] = min(max(Float(sum * unit), stage == 1 ? 0 : -.infinity), top)
            }
        case .gainMap(let area, let map):
            // Every sample on its own, so rows run in parallel (a phone's lens shading maps cover
            // the whole picture, four of them).
            let rect = area.rect.intersection(RawRect(x: image.origin.x, y: image.origin.y, width: image.width, height: image.height))
            guard !rect.isEmpty else { return }
            let rowOffset = (rect.y - area.rect.y) % area.rowPitch
            let firstRow = rect.y + (rowOffset == 0 ? 0 : area.rowPitch - rowOffset)
            let columnOffset = (rect.x - area.rect.x) % area.columnPitch
            let firstColumn = rect.x + (columnOffset == 0 ? 0 : area.columnPitch - columnOffset)
            guard firstRow < rect.maxY else { return }
            let rows = (rect.maxY - firstRow + area.rowPitch - 1) / area.rowPitch
            let planes = area.plane..<min(area.plane + area.planes, image.planes)
            let (width, imagePlanes, origin) = (image.width, image.planes, image.origin)
            let ceiling = top
            // Where each column falls among the map's points, worked out once rather than for
            // every sample (the same sums as `GainMap.gain`, so the same gains).
            let columns = (rect.maxX - firstColumn + area.columnPitch - 1) / area.columnPitch
            let across = (0..<columns).map { map.place(firstColumn + $0 * area.columnPitch, of: bounds.width, vertical: false) }
            image.samples.withUnsafeMutableBufferPointer { samples in
                let base = samples.baseAddress!
                map.gains.withUnsafeBufferPointer { g in
                    across.withUnsafeBufferPointer { a in
                        Demosaic.rows(rows) { row in
                            let sy = firstRow + row * area.rowPitch
                            let down = map.place(sy, of: bounds.height, vertical: true)
                            for plane in planes {
                                let mapPlane = min(plane, map.planes - 1)
                                let row0 = g.baseAddress! + down.low * map.pointsH * map.planes + mapPlane
                                let row1 = g.baseAddress! + down.high * map.pointsH * map.planes + mapPlane
                                var i = ((sy - origin.y) * width + firstColumn - origin.x) * imagePlanes + plane
                                let step = area.columnPitch * imagePlanes
                                for c in 0..<columns {
                                    let place = a[c]
                                    let c0 = place.low * map.planes, c1 = place.high * map.planes, fc = place.fraction
                                    let top = Double(row0[c0]) * (1 - fc) + Double(row0[c1]) * fc
                                    let bottom = Double(row1[c0]) * (1 - fc) + Double(row1[c1]) * fc
                                    base[i] = min(base[i] * Float(top * (1 - down.fraction) + bottom * down.fraction), ceiling)
                                    i += step
                                }
                            }
                        }
                    }
                }
            }
        case .deltaPerRow(let area, let deltas):
            each(area) { x, y, _, sy, plane in
                let index = (sy - area.rect.y) / area.rowPitch
                if index < deltas.count { image[x, y, plane] = min(image[x, y, plane] + deltas[index] * Float(unit), top) }
            }
        case .deltaPerColumn(let area, let deltas):
            each(area) { x, y, sx, _, plane in
                let index = (sx - area.rect.x) / area.columnPitch
                if index < deltas.count { image[x, y, plane] = min(image[x, y, plane] + deltas[index] * Float(unit), top) }
            }
        case .scalePerRow(let area, let scales):
            each(area) { x, y, _, sy, plane in
                let index = (sy - area.rect.y) / area.rowPitch
                if index < scales.count { image[x, y, plane] = min(image[x, y, plane] * scales[index], top) }
            }
        case .scalePerColumn(let area, let scales):
            each(area) { x, y, sx, _, plane in
                let index = (sx - area.rect.x) / area.columnPitch
                if index < scales.count { image[x, y, plane] = min(image[x, y, plane] * scales[index], top) }
            }
        case .fixVignetteRadial(let k, let centre):
            let gains = RawOpcode.vignetteGains(k, centre: centre, bounds: bounds, pixelAspect: pixelAspect)
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let gain = Float(gains(Double(x + image.origin.x), Double(y + image.origin.y)))
                    for plane in 0..<image.planes { image[x, y, plane] = min(image[x, y, plane] * gain, top) }
                }
            }
        case .fixBadPixelsConstant(let constant, let phase):
            fixBadPixels(&image, isBad: { value, _, _ in Int(value) == constant }, phase: phase, cfa: cfa, points: [], rects: [])
        case .fixBadPixelsList(let phase, let points, let rects):
            fixBadPixels(&image, isBad: nil, phase: phase, cfa: cfa, points: points, rects: rects)
        case .trimBounds, .warpRectilinear, .warpFisheye, .unknown:
            break
        }
        if stage == 1 {
            for index in image.samples.indices { image.samples[index] = min(max(image.samples[index], 0), 65535) }
        }
    }

    /// FixVignetteRadial's gain at each place of a stage image `bounds` big (in pixel indices, pixel
    /// i at i), as the DNG SDK takes it: pixel centres at half-pixel positions, the optical centre at
    /// `centre` × size, the radius normalized by the largest distance from it to the image's corners.
    package static func vignetteGains(_ k: [Double], centre: (x: Double, y: Double), bounds: (width: Int, height: Int), pixelAspect: Double = 1)
        -> (Double, Double) -> Double
    {
        let (cx, cy, radius, scaleV) = vignetteFrame(centre: centre, bounds: bounds, pixelAspect: pixelAspect)
        return { x, y in
            let dx = (x + 0.5 - cx) / radius, dy = (y + 0.5 - cy) * scaleV / radius
            let r2 = min(dx * dx + dy * dy, 1)
            var sum = 0.0
            for c in k.reversed() { sum = r2 * (c + sum) }
            return 1 + sum
        }
    }

    /// FixVignetteRadial's frame on a stage image `bounds` big: its optical centre (pixel indices),
    /// the radius it normalizes by, and the vertical scale to square pixels.
    package static func vignetteFrame(centre: (x: Double, y: Double), bounds: (width: Int, height: Int), pixelAspect: Double = 1)
        -> (cx: Double, cy: Double, radius: Double, scaleV: Double)
    {
        let w = Double(bounds.width), h = Double(bounds.height)
        let cx = centre.x * w, cy = centre.y * h
        let scaleV = 1 / pixelAspect
        return (cx, cy, hypot(max(abs(cy), abs(cy - h)) * scaleV, max(abs(cx), abs(cx - w))), scaleV)
    }

    /// Fills bad photosites of a Bayer mosaic from their nearest good neighbours of the same colour.
    private func fixBadPixels(
        _ image: inout RawImage, isBad: ((Float, Int, Int) -> Bool)?, phase: Int, cfa: ColorFilterArray?, points: [(x: Int, y: Int)], rects: [RawRect]
    ) {
        guard image.planes == 1 else { return }
        // Bayer phase 0: red at the top-left; 1: green in a red row; 2: green in a blue row; 3: blue.
        let greenAtOrigin = phase == 1 || phase == 2
        func isGreen(_ sx: Int, _ sy: Int) -> Bool { ((sx + sy) & 1 == 0) == greenAtOrigin }
        var bad = [Bool](repeating: false, count: image.width * image.height)
        if let isBad {
            for y in 0..<image.height { for x in 0..<image.width where isBad(image[x, y, 0], x, y) { bad[y * image.width + x] = true } }
        }
        for point in points {
            let x = point.x - image.origin.x, y = point.y - image.origin.y
            if x >= 0, y >= 0, x < image.width, y < image.height { bad[y * image.width + x] = true }
        }
        for rect in rects {
            let clipped = rect.offsetBy(x: -image.origin.x, y: -image.origin.y).intersection(RawRect(x: 0, y: 0, width: image.width, height: image.height))
            guard !clipped.isEmpty else { continue }
            for y in clipped.y..<clipped.maxY { for x in clipped.x..<clipped.maxX { bad[y * image.width + x] = true } }
        }
        let source = image
        func sameColour(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Bool {
            let g0 = isGreen(x0 + image.origin.x, y0 + image.origin.y), g1 = isGreen(x1 + image.origin.x, y1 + image.origin.y)
            if g0 { return g1 }
            return !g1 && (x0 - x1) & 1 == 0 && (y0 - y1) & 1 == 0
        }
        for y in 0..<image.height {
            for x in 0..<image.width where bad[y * image.width + x] {
                // The nearest ring (by the larger of the two distances) that has good photosites
                // of the same colour: the four diagonal greens for a green, the reds or blues two
                // away for the others, as the DNG SDK does, wider when those are bad too.
                var total: Float = 0, count = 0
                for ring in 1...8 where count == 0 {
                    for dy in -ring...ring {
                        for dx in -ring...ring where max(abs(dx), abs(dy)) == ring {
                            let nx = x + dx, ny = y + dy
                            guard nx >= 0, ny >= 0, nx < image.width, ny < image.height, !bad[ny * image.width + nx], sameColour(x, y, nx, ny) else { continue }
                            total += source[nx, ny, 0]
                            count += 1
                        }
                    }
                }
                if count > 0 { image[x, y, 0] = total / Float(count) }
            }
        }
    }
}

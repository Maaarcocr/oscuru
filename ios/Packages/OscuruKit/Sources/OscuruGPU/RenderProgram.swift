import Foundation
import OscuruCore

/// A plan written as the words the render kernels read (`program.wgsl`, `render.wgsl`,
/// `mask.wgsl`): tables, cubes, maps, the geometry, the masks and each run's operations, floats as
/// their bits. One per render pass, uploaded once as a storage buffer.
struct RenderProgram {
    static let none = UInt32.max

    private(set) var words: [UInt32] = []

    var offset: UInt32 { UInt32(words.count) }

    mutating func uint(_ value: Int) { words.append(UInt32(truncatingIfNeeded: value)) }
    mutating func uint(_ value: UInt32) { words.append(value) }
    mutating func float(_ value: Double) { words.append(Float(value).bitPattern) }
    mutating func floats(_ values: [Double], count: Int? = nil) {
        let count = count ?? values.count
        for index in 0..<count { float(index < values.count ? values[index] : 0) }
    }
    mutating func flag(_ value: Bool) { words.append(value ? 1 : 0) }

    // MARK: Tables

    /// [encoding, a, b, count, values…]
    mutating func table(_ table: RenderPlan.Table) -> UInt32 {
        precondition(table.values.count >= 2, "a table needs at least two values")
        let at = offset
        switch table.encoding {
        case .linear(let low, let high):
            uint(0)
            float(low)
            float(high)
        case .log2(let minEV, let maxEV):
            uint(1)
            float(minEV)
            float(maxEV)
        case .gamma18:
            uint(2)
            floats([0, 0])
        case .sRGB:
            uint(3)
            floats([0, 0])
        }
        uint(table.values.count)
        words += table.values.map(\.bitPattern)
        return at
    }

    static func code(_ encoding: RenderPlan.Encoding) -> Int {
        switch encoding {
        case .linear: 0
        case .sRGB: 1
        case .gamma18: 2
        }
    }

    /// [size, input encoding, output encoding, values…]
    mutating func cube(_ cube: RenderPlan.Cube) -> UInt32 {
        precondition(cube.size >= 2 && cube.values.count == cube.size * cube.size * cube.size * 3, "a cube of \(cube.size)³ RGB values")
        let at = offset
        uint(cube.size)
        uint(Self.code(cube.input))
        uint(Self.code(cube.output))
        words += cube.values.map(\.bitPattern)
        return at
    }

    /// [hue nodes, saturation nodes, hue shifts…, log saturations…, log values…]
    mutating func map(_ map: RenderPlan.HueSatMap) -> UInt32 {
        let nodes = map.hueNodes * map.saturationNodes
        precondition(map.hueNodes >= 1 && map.saturationNodes >= 2, "a hue/saturation map needs hue nodes and at least two saturation nodes")
        precondition(map.hueShift.count == nodes && map.logSaturation.count == nodes && map.logValue.count == nodes, "a map's values, one per node")
        let at = offset
        uint(map.hueNodes)
        uint(map.saturationNodes)
        floats(map.hueShift)
        floats(map.logSaturation)
        floats(map.logValue)
        return at
    }

    // MARK: Geometry

    /// The block `render.wgsl`'s `place_and_gain` and `resample` read, for a developed image of
    /// `sourceWidth` × `sourceHeight` averaged in blocks of `k`.
    mutating func geometry(_ g: RenderPlan.Geometry, sourceWidth: Int, sourceHeight: Int, k: Int) -> UInt32 {
        let at = offset
        floats(g.homography, count: 9)
        flag(g.distortion != [1, 0, 0, 0])
        floats(g.distortion, count: 4)
        floats(g.centre, count: 2)
        let width = Double(sourceWidth)
        let height = Double(sourceHeight)
        if let lens = g.lens {
            uint(1)
            floats(lens.radial, count: 4)
            floats(lens.tangential, count: 2)
            let cx = lens.centre[0] * width
            let cy = lens.centre[1] * height
            float(cx)
            float(cy)
            float([hypot(cx, cy), hypot(width - cx, cy), hypot(cx, height - cy), hypot(width - cx, height - cy)].max()!)
        } else {
            uint(0)
            floats([], count: 8)
            float(1)
        }
        float(width)
        float(height)
        float(hypot(width / 2, height / 2))
        uint(k)
        uint((sourceWidth + k - 1) / k)
        uint((sourceHeight + k - 1) / k)
        if let vignette = g.vignette, !vignette.coefficients.isEmpty {
            uint(vignette.coefficients.count)
            float(vignette.exponent)
            floats(vignette.coefficients)
        } else {
            uint(0)
            float(0)
        }
        return at
    }

    // MARK: Masks

    /// An area, in the layout `mask.wgsl` reads; `matte` gives a platform matte's index (or `none`).
    mutating func area(_ area: MaskArea, op: Int, matte: (MaskArea) -> UInt32) -> UInt32 {
        let at = offset
        uint(op)
        func head(_ kind: Int) {
            uint(kind)
            flag(area.invert)
            float(area.feather)
        }
        switch area.type {
        case "radial":
            head(0)
            floats([area.x, area.y, area.width, area.height])
            let radians = area.angle * .pi / 180
            floats([cos(radians), sin(radians)])
            profile(Self.radialProfile(feather: area.feather * 100))
        case "linear":
            head(1)
            floats(area.from, count: 2)
            floats(area.to, count: 2)
            let masks = FittedModel.Parameters.fitted.masks
            profile((masks.t, masks.linear))
        case "frame":
            head(2)
        case "subject", "people", "object", "sky":
            head(3)
            uint(matte(area))
        case "outline":
            head(4)
            uint(area.points.count)
            for point in area.points { floats(point, count: 2) }
        case "brush":
            head(5)
            float(area.size)
            var segments: [[Double]] = []
            for stroke in area.strokes {
                if stroke.count == 1 { segments.append(stroke[0] + stroke[0]) }
                for index in stroke.indices.dropLast() { segments.append(stroke[index] + stroke[index + 1]) }
            }
            uint(segments.count)
            for segment in segments { floats(segment, count: 4) }
        default:
            head(6)
        }
        return at
    }

    /// A piecewise-linear profile, as `mask.wgsl`'s `profile` reads it: [count, knots…, values…].
    mutating func profile(_ profile: (knots: [Double], values: [Double])) {
        precondition(profile.knots.count >= 2 && profile.knots.count == profile.values.count, "a profile of knots and their values")
        uint(profile.knots.count)
        floats(profile.knots)
        floats(profile.values)
    }

    /// `FittedModel.radialMask` at Camera Raw's `feather` (0 to 100) as one profile over the
    /// normalised radius: its measured profiles are mixed linearly in feather, and interpolating is
    /// linear in the values, so the mix of the two profiles' values is the profile of the mix.
    static func radialProfile(feather: Double) -> (knots: [Double], values: [Double]) {
        let masks = FittedModel.Parameters.fitted.masks
        let feathers = masks.feathers
        let f = Swift.min(feathers.last!, Swift.max(feathers.first!, feather))
        var i = 0
        while i < feathers.count - 2 && f >= feathers[i + 1] { i += 1 }
        let w = (f - feathers[i]) / (feathers[i + 1] - feathers[i])
        return (masks.d, zip(masks.radial[i], masks.radial[i + 1]).map { (1 - w) * $0 + w * $1 })
    }

    /// A mask, in the layout `mask.wgsl` reads.
    mutating func mask(_ mask: Mask, coarseLayer: Int?, depth: UInt32, matte: (MaskArea) -> UInt32) -> UInt32 {
        var areas = [area(mask.area, op: 0, matte: matte)]
        for other in mask.add { areas.append(area(other, op: 1, matte: matte)) }
        for other in mask.intersect { areas.append(area(other, op: 2, matte: matte)) }
        for other in mask.subtract { areas.append(area(other, op: 3, matte: matte)) }
        let at = offset
        uint(areas.count)
        flag(mask.invert)
        uint(mask.measure == "original" ? 1 : 0)
        func band(_ range: ValueRange?) {
            flag(range != nil)
            floats(range.map { [$0.from, $0.to, $0.feather] } ?? [], count: 3)
        }
        band(mask.luminance)
        flag(mask.color != nil)
        floats(mask.color.map { [$0.hue, $0.range] } ?? [], count: 2)
        band(mask.depth)
        uint(coarseLayer.map(UInt32.init) ?? Self.none)
        float(mask.refine > 0 ? 1 + 2 * Swift.min(1, mask.refine) : 0)
        uint(depth)
        for area in areas { uint(area) }
        return at
    }
}

// MARK: - Runs

/// One run of a plan's stages over a frame: the segments of fused per-pixel work between the
/// spatial stages, each spatial stage starting the segment that applies it.
struct RenderRun {
    enum Spatial {
        /// The adaptive tone at `index` (of the run's stages), with which of its fields it needs.
        case adaptiveTone(index: Int, RenderPlan.AdaptiveTone, clarity: Bool, texture: Bool, dehaze: Bool)
        case detail(RenderPlan.Detail, smoothing: Bool)
        case halation(index: Int, RenderPlan.Halation)
    }

    struct Segment {
        /// The spatial stage whose fields are worked out from the segment's input; nil for the first.
        var spatial: Spatial?
        var opStart: UInt32 = 0
        var opCount = 0
    }

    var segments: [Segment]

    /// How a run ends.
    enum Ending {
        /// Display-light linear ProPhoto, as the stages leave it.
        case linear
        /// Encoded in the output space, fitted into range (ReferenceRenderer.output).
        case output(RenderPlan.Output.Space)
        /// Encoded Display P3, clamped: what masks measure (ReferenceRenderer.toDisplayP3).
        case measure
    }
}

extension RenderProgram {
    /// Writes `stages` as a run over a `frame`-sized frame. A local adjustment applies through
    /// one of the plan's `masks` masks (one naming no mask is left out, as the reference leaves
    /// it); a measurement runs with `locals` off, without any.
    mutating func run(_ stages: [RenderPlan.Stage], frame: (width: Int, height: Int), locals: Bool, masks: Int, ending: RenderRun.Ending) -> RenderRun {
        var segments: [RenderRun.Segment] = []
        var current = RenderRun.Segment()
        var ops: [(UInt32, UInt32)] = []
        func close() {
            current.opStart = offset
            current.opCount = ops.count
            for (code, at) in ops {
                uint(code)
                uint(at)
            }
            segments.append(current)
            ops = []
        }
        func start(_ spatial: RenderRun.Spatial) {
            close()
            current = RenderRun.Segment(spatial: spatial)
        }
        func kept<Value>(_ list: [RenderPlan.Local<Value>]) -> [RenderPlan.Local<Value>] { locals ? list.filter { (0..<masks).contains($0.mask) } : [] }
        let longEdge = Double(Swift.max(frame.width, frame.height))

        for (index, stage) in stages.enumerated() {
            switch stage {
            case .geometry:
                break
            case .exposure(let exposure):
                let at = offset
                float(exposure.gain)
                let list = kept(exposure.local)
                uint(list.count)
                for local in list {
                    uint(local.mask)
                    floats(local.value, count: 3)
                }
                ops.append((Op.exposure, at))
            case .profile(let profile):
                let maps = profile.maps.map { map($0) }
                let at = offset
                uint(maps.count)
                float(profile.shadowTint)
                for map in maps { uint(map) }
                ops.append((Op.profile, at))
            case .adaptiveTone(let tone):
                let list = kept(tone.local)
                let clarity = tone.amounts.clarity != 0 || list.contains { $0.value.clarity != 0 }
                let texture = tone.amounts.texture != 0 || list.contains { $0.value.texture != 0 }
                let dehaze = tone.amounts.dehaze != 0 || list.contains { $0.value.dehaze != 0 }
                start(.adaptiveTone(index: index, tone, clarity: clarity, texture: texture, dehaze: dehaze))
                let at = offset
                func amounts(_ a: RenderPlan.AdaptiveTone.Amounts) { floats([a.highlights, a.shadows, a.clarity, a.texture, a.dehaze]) }
                amounts(tone.amounts)
                uint((clarity ? 1 : 0) | (texture ? 2 : 0) | (dehaze ? 4 : 0))
                uint(list.count)
                for local in list {
                    uint(local.mask)
                    amounts(local.value)
                }
                ops.append((Op.adaptiveTone, at))
            case .toneCurve(let tone):
                let curve = table(tone.curve)
                let list = kept(tone.local).map { ($0.mask, table($0.value)) }
                let at = offset
                uint(curve)
                uint(list.count)
                for (mask, table) in list {
                    uint(mask)
                    uint(table)
                }
                ops.append((Op.toneCurve, at))
            case .creativeProfile(let creative):
                let values = cube(creative)
                let at = offset
                uint(values)
                ops.append((Op.cube, at))
            case .pointColor(let colour):
                if let global = colour.cube {
                    let values = cube(global)
                    let at = offset
                    uint(values)
                    ops.append((Op.cube, at))
                }
                let list = kept(colour.local).map { ($0.mask, cube($0.value)) }
                if !list.isEmpty {
                    let at = offset
                    uint(list.count)
                    for (mask, values) in list {
                        uint(mask)
                        uint(values)
                    }
                    ops.append((Op.localCubes, at))
                }
            case .detail(let detail):
                let sharpen = kept(detail.localSharpen)
                let smooth = kept(detail.localSmooth)
                start(.detail(detail, smoothing: !smooth.isEmpty))
                let at = offset
                float(detail.sharpen)
                flag(!smooth.isEmpty)
                uint(sharpen.count)
                for local in sharpen {
                    uint(local.mask)
                    float(local.value)
                }
                uint(smooth.count)
                for local in smooth {
                    uint(local.mask)
                    float(local.value)
                }
                ops.append((Op.detail, at))
            case .vignette(let vignette):
                // ReferenceRenderer.vignette's constants for this frame.
                let aspect = Double(frame.width) / Double(frame.height)
                let rho = (vignette.roundness + 1) / 2
                let sx = pow(aspect, rho / 2)
                let sy = pow(aspect, -rho / 2)
                let inner = vignette.midpoint * (1 - vignette.feather)
                let outer = Swift.max(inner + 0.01, vignette.midpoint + vignette.feather * (1.42 - vignette.midpoint))
                let at = offset
                floats([vignette.amount, sx, sy, hypot(0.5 * sx, 0.5 * sy), inner, outer])
                ops.append((Op.vignette, at))
            case .halation(let halation):
                start(.halation(index: index, halation))
                let at = offset
                float(halation.strength)
                floats(halation.color, count: 3)
                ops.append((Op.halation, at))
            case .grain(let grain):
                let at = offset
                float(grain.strength)
                float(Swift.max(0.5, grain.size * longEdge))
                float(grain.roughness)
                uint(grain.seed)
                ops.append((Op.grain, at))
            }
        }
        switch ending {
        case .linear:
            break
        case .output(let space):
            let at = offset
            floats(RenderPlan.Output.matrix(space), count: 9)
            floats(RenderPlan.Output.lumaWeights(space), count: 3)
            ops.append((Op.output, at))
        case .measure:
            let at = offset
            floats(RenderPlan.Output.matrix(.displayP3), count: 9)
            ops.append((Op.measure, at))
        }
        close()
        return RenderRun(segments: segments)
    }

    /// `render.wgsl`'s operation codes.
    enum Op {
        static let exposure: UInt32 = 1
        static let profile: UInt32 = 2
        static let adaptiveTone: UInt32 = 3
        static let toneCurve: UInt32 = 4
        static let cube: UInt32 = 5
        static let localCubes: UInt32 = 6
        static let detail: UInt32 = 7
        static let vignette: UInt32 = 8
        static let halation: UInt32 = 9
        static let grain: UInt32 = 10
        static let output: UInt32 = 11
        static let measure: UInt32 = 12
    }
}

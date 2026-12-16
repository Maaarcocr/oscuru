import Foundation
import OscuruCore

/// A plan written as the words the render kernels read (`program.wgsl`, `render.wgsl`,
/// `mask.wgsl`): tables, cubes, maps, the geometry, the masks and each run's operations, floats as
/// their bits. One per render pass, uploaded once as a storage buffer.
struct RenderProgram {
    static let none = UInt32.max

    private(set) var words: [UInt32] = []
    /// Where the fitted model of Whites, Blacks and Contrast is (`levelsModel`), once written.
    private var levelsModelAt: UInt32?

    var offset: UInt32 { UInt32(words.count) }

    mutating func uint(_ value: Int) { words.append(UInt32(truncatingIfNeeded: value)) }
    mutating func uint(_ value: UInt32) { words.append(value) }
    mutating func float(_ value: Double) { words.append(Float(value).bitPattern) }
    mutating func floats(_ values: [Double], count: Int? = nil) {
        let count = count ?? values.count
        for index in 0..<count { float(index < values.count ? values[index] : 0) }
    }
    mutating func flag(_ value: Bool) { words.append(value ? 1 : 0) }

    private var renderedAt: (RenderPlan.RenderedExposure, UInt32)?

    /// Scene conversion and the return to display light are shared by the
    /// image, the original and edited mask measurements, and picture levels.
    mutating func rendered(_ step: RenderPlan.RenderedExposure?) -> UInt32 {
        guard let step else { return Self.none }
        if let (prior, at) = renderedAt, prior == step { return at }
        let scene = table(RenderPlan.RenderedExposure.toScene)
        let positive = step.positive.map { table($0) } ?? Self.none
        let display = table(step.display)
        let at = offset
        uint(scene)
        uint(positive)
        uint(display)
        flag(step.calibration != nil)
        if let matrix = step.calibration { floats(matrix, count: 9) }
        renderedAt = (step, at)
        return at
    }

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

    /// Camera responses use linear gains, with optional interpolation over value.
    mutating func cameraMap(_ map: CameraResponse.Map) -> UInt32 {
        let at = offset
        uint(map.hues)
        uint(map.saturations)
        uint(map.values)
        flag(map.encoded)
        words += map.entries.map(\.bitPattern)
        return at
    }

    mutating func cameraScene(_ profile: RenderPlan.Profile) -> UInt32 {
        guard let scene = profile.response?.scene else { return Self.none }
        let balance = cameraMap(scene.balance)
        let look = cameraMap(scene.look)
        let color = cameraMap(scene.color)
        let at = offset
        uint(balance)
        uint(look)
        uint(color)
        float(profile.sceneGain ?? 1)
        return at
    }

    mutating func cameraFinish(_ tone: RenderPlan.ToneCurve) -> UInt32 {
        guard let finish = tone.response?.finish else { return Self.none }
        let look = cameraMap(finish.look)
        let curve = table(finish.curve)
        let at = offset
        uint(look)
        uint(curve)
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

    /// Where areas placed on the sensor (`MaskArea.space` "sensor") are: the program's geometry
    /// block, which carries the frame onto the developed image, and the EXIF orientation stage 1
    /// turned the photo upright by (`ReferenceRenderer.SensorFrame`).
    struct Sensor {
        let geometry: UInt32
        let orientation: Int
        /// The sensor's size in pixels: the developed image's, turned back.
        let width: Int
        let height: Int

        init(geometry: UInt32, orientation: Int, developedWidth: Int, developedHeight: Int) {
            self.geometry = geometry
            self.orientation = orientation
            let turned = (5...8).contains(orientation)
            width = turned ? developedHeight : developedWidth
            height = turned ? developedWidth : developedHeight
        }
    }

    /// An area, in the layout `mask.wgsl` reads; `matte` gives a platform matte's index, or `none`
    /// where the model found nothing.
    mutating func area(_ area: MaskArea, op: Int, sensor: Sensor, matte: (MaskArea) -> UInt32) -> UInt32 {
        let at = offset
        uint(op)
        func head(_ kind: Int, inverted: Bool? = nil) {
            uint(kind)
            flag(inverted ?? area.invert)
            float(area.feather)
        }
        let masks = FittedModel.Parameters.fitted.masks
        let onSensor = area.space == "sensor" && (area.type == "radial" || area.type == "linear")
        if onSensor {
            // ReferenceRenderer.sensorArea, in the sensor's pixels.
            head(area.type == "radial" ? 7 : 8)
            uint(sensor.geometry)
            uint(sensor.orientation)
            let (sw, sh) = (Double(sensor.width), Double(sensor.height))
            floats([sw, sh])
            if area.type == "radial" {
                floats([area.x, area.y])
                // Camera Raw's ellipse for the box (FittedModel.radialEllipse), inverted.
                let c = FittedModel.radialEllipse(halfWidth: area.width * sw / 2, halfHeight: area.height * sh / 2, angle: area.angle)
                let determinant = Swift.max(c.xx * c.yy - c.xy * c.xy, 1e-12)
                floats([c.yy / determinant, -c.xy / determinant, c.xx / determinant])
                profile(Self.radialProfile(feather: area.feather * 100))
            } else {
                let fx = area.from[0] * sw
                let fy = area.from[1] * sh
                let dx = area.to[0] * sw - fx
                let dy = area.to[1] * sh - fy
                floats([fx, fy, dx, dy, dx * dx + dy * dy])
                profile((masks.t, masks.linear))
            }
            return at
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
            profile((masks.t, masks.linear))
        case "frame":
            head(2)
        case "subject", "people", "object", "sky":
            // Where the model found nothing (`none`) the area is empty, inverted or not.
            let index = matte(area)
            head(3, inverted: area.invert && index != Self.none)
            uint(index)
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

    // MARK: Levels

    /// The fitted model Whites, Blacks and Contrast follow (`FittedModel.toneLevel`), written once,
    /// as `levels_finish.wgsl` and `render.wgsl`'s `tone_levels` read it: the offsets of the lists of
    /// knots ([count, knots…]: the curves', the black levels', the white levels', Contrast's), then
    /// the offsets of Blacks', Whites' and Contrast's fitted rows in turn, four each (at −100, −50,
    /// 50 and 100). A Blacks or Whites row is its curve's values on the knots, then its black level's
    /// on the black knots (of p1), then its white level's on the white knots (of p99.9); a Contrast
    /// row its change's values on the contrast knots, then its pivot's constant and weights on the
    /// median and the mean.
    mutating func levelsModel() -> UInt32 {
        if let levelsModelAt { return levelsModelAt }
        let fitted = FittedModel.Parameters.fitted.toneLevels
        func list(_ values: [Double]) -> UInt32 {
            let at = offset
            uint(values.count)
            floats(values)
            return at
        }
        let lists = [list(fitted.knots), list(fitted.blackKnots), list(fitted.whiteKnots), list(fitted.contrastKnots)]
        var rows: [UInt32] = []
        for slider in [fitted.blacks, fitted.whites, fitted.contrast] {
            precondition(slider.count == 4, "Whites, Blacks and Contrast are fitted at −100, −50, 50 and 100")
            for row in slider {
                rows.append(offset)
                floats(row)
            }
        }
        let at = offset
        for list in lists { uint(list) }
        for row in rows { uint(row) }
        levelsModelAt = at
        return at
    }

    /// Whites, Blacks and Contrast at `levels`, as `render.wgsl`'s `tone_levels` reads them: the
    /// model's offset (`levelsModel`), then for Blacks, Whites and Contrast in turn [blend, row a,
    /// row b], the slider's value lying between its fitted rows a and b (each 0 to 3, at −100, −50,
    /// 50 and 100, or `none` for the slider's own value at 0, which changes nothing); 0, `none`,
    /// `none` for a slider at 0.
    mutating func levels(_ levels: RenderPlan.Levels) -> UInt32 {
        let model = levelsModel()
        var sliders: [(blend: Double, a: UInt32, b: UInt32)] = []
        for value in [levels.blacks, levels.whites, levels.contrast] {
            guard value != 0 else {
                sliders.append((0, Self.none, Self.none))
                continue
            }
            let values = [-100.0, -50, 0, 50, 100]
            let v = Swift.min(100, Swift.max(-100, value))
            var i = 0
            while i < 3 && v >= values[i + 1] { i += 1 }
            func row(_ index: Int) -> UInt32 { index == 2 ? Self.none : UInt32(index < 2 ? index : index - 1) }
            sliders.append(((v - values[i]) / (values[i + 1] - values[i]), row(i), row(i + 1)))
        }
        let at = offset
        uint(model)
        for slider in sliders {
            float(slider.blend)
            uint(slider.a)
            uint(slider.b)
        }
        return at
    }

    /// Local adjustments' Temperature and Tint (`RenderPlan.Balance`), as `render.wgsl`'s
    /// `tone_balance` reads them: [to scene table, to display table, count, (mask, red, green and
    /// blue gains)…]; `none` when no local adjustment has any.
    mutating func balance(_ list: [RenderPlan.Local<[Double]>], toScene: RenderPlan.Table, toDisplay: RenderPlan.Table) -> UInt32 {
        guard !list.isEmpty else { return Self.none }
        let scene = table(toScene)
        let display = table(toDisplay)
        let at = offset
        uint(scene)
        uint(display)
        uint(list.count)
        for local in list {
            uint(local.mask)
            floats(local.value, count: 3)
        }
        return at
    }

    /// A mask, in the layout `mask.wgsl` reads.
    mutating func mask(_ mask: Mask, coarseLayer: Int?, depth: UInt32, sensor: Sensor, matte: (MaskArea) -> UInt32) -> UInt32 {
        var areas = [area(mask.area, op: 0, sensor: sensor, matte: matte)]
        for other in mask.add { areas.append(area(other, op: 1, sensor: sensor, matte: matte)) }
        for other in mask.intersect { areas.append(area(other, op: 2, sensor: sensor, matte: matte)) }
        for other in mask.subtract { areas.append(area(other, op: 3, sensor: sensor, matte: matte)) }
        let at = offset
        uint(areas.count)
        flag(mask.invert)
        uint(mask.measure == "original" ? 1 : 0)
        func band(_ range: ValueRange?) {
            uint(range == nil ? 0 : range?.rank == true ? 2 : 1)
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
    /// Exactly the fields read by adaptive_tone, after discarding unavailable masks.
    struct ToneFields: OptionSet {
        let rawValue: Int
        static let clarity = Self(rawValue: 1)
        static let texture = Self(rawValue: 2)
        static let dehaze = Self(rawValue: 4)
        static let middles = Self(rawValue: 8)
        static let backlitShadows = Self(rawValue: 16)
        static let soften = Self(rawValue: 32)
        /// Positive global Dehaze reads the frame's 90th percentile from the middles.
        static let dehazeMeter = Self(rawValue: 64)
        /// Positive Clarity past `Clarity.frameStart` also needs the frame-scale response.
        static let clarityFrame = Self(rawValue: 128)

        var needsBase: Bool { !isDisjoint(with: [.soften, .middles]) }
        var needsMiddles: Bool { !isDisjoint(with: [.middles, .dehazeMeter]) }
        var needsProxy: Bool { needsBase || contains(.clarity) || contains(.dehaze) }

        mutating func include(_ amounts: RenderPlan.AdaptiveTone.Amounts) {
            if amounts.clarity < 0 { insert(.soften) }
            if amounts.clarity > 0 { insert(.clarity) }
            if amounts.clarity > Clarity.frameStart { insert(.clarityFrame) }
            if amounts.texture != 0 { insert(.texture) }
            if amounts.dehaze != 0 { insert(.dehaze) }
            if amounts.highlights != 0 || amounts.shadows != 0 { insert(.middles) }
        }
    }

    enum Spatial {
        /// The adaptive tone at `index` (of the run's stages), with which of its fields it needs.
        case adaptiveTone(index: Int, RenderPlan.AdaptiveTone, ToneFields)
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
        /// Encoded in the output space, clamped per channel (ReferenceRenderer.output).
        case output(RenderPlan.Output.Space)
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
        var canvasHeight: Double?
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
            case .geometry(let geometry):
                canvasHeight = geometry.canvasHeight
            case .exposure(let exposure):
                let response = rendered(exposure.rendered)
                let at = offset
                float(exposure.gain)
                let list = kept(exposure.local)
                uint(list.count)
                uint(response)
                for local in list {
                    uint(local.mask)
                    floats(local.value, count: 3)
                }
                ops.append((Op.exposure, at))
            case .profile(let profile):
                let scene = cameraScene(profile)
                let maps = profile.maps.map { map($0) }
                let at = offset
                uint(maps.count)
                float(profile.shadowTint)
                float(profile.blackFloorWeight ?? 0)
                uint(scene)
                for map in maps { uint(map) }
                ops.append((Op.profile, at))
            case .adaptiveTone(let tone):
                let list = kept(tone.local)
                var fields = RenderRun.ToneFields()
                fields.include(tone.amounts)
                for local in list { fields.include(local.value) }
                if fields.isEmpty { continue }
                if tone.amounts.dehaze > 0 { fields.insert(.dehazeMeter) }
                start(.adaptiveTone(index: index, tone, fields))
                let at = offset
                func amounts(_ a: RenderPlan.AdaptiveTone.Amounts) { floats([a.highlights, a.shadows, a.clarity, a.texture, a.dehaze]) }
                amounts(tone.amounts)
                let backlit = tone.shadowExposureEV != nil && tone.amounts.shadows > 0
                uint(backlit ? fields.union(.backlitShadows).rawValue : fields.rawValue)
                uint(list.count)
                float(tone.shadowProtection ?? 0)
                float(tone.shadowExposureEV ?? 0)
                for local in list {
                    uint(local.mask)
                    amounts(local.value)
                }
                ops.append((Op.adaptiveTone, at))
            case .toneCurve(let tone):
                // Scene gains use the camera's gray. Only the remaining display
                // controls need the picture levels measured by RenderPass.
                let finish = cameraFinish(tone)
                let curve = table(tone.curve)
                let global = tone.levels.map { levels($0) } ?? Self.none
                // Raised Whites' scene response takes the display controls but Whites. Its
                // frame white comes with the picture levels (`levels_finish`, texel 13).
                let raised = (tone.scene?.whiteBlend ?? 0) > 0
                let rest = raised ? tone.levelsWithoutWhites.map { levels($0) } ?? Self.none : Self.none
                let balanced = tone.balance.map { balance(kept($0.local), toScene: $0.toScene, toDisplay: $0.toDisplay) } ?? Self.none
                let list = kept(tone.localTones).map { local in
                    (local.mask, local.value.channels.map { table($0) } ?? Self.none, local.value.tone.map { table($0) } ?? Self.none)
                }
                let at = offset
                uint(curve)
                uint(global)
                uint(balanced)
                uint(list.count)
                float(tone.shoulder ?? 0)
                float(tone.greenKnee ?? 0)
                uint(finish)
                float(tone.scene?.whiteScale ?? 1)
                float(tone.scene?.whiteRate ?? 0)
                float(tone.scene?.whiteSpan ?? 0)
                float(tone.scene?.blackLift ?? 0)
                float(tone.scene?.blackKnee ?? 1)
                float(tone.scene?.whiteBlend ?? 0)
                float(tone.scene?.whiteGain ?? 0)
                float(tone.scene?.whiteFall ?? 0)
                float(tone.scene?.whiteStretch ?? 0)
                float(tone.scene?.whiteCeiling ?? 0)
                uint(rest)
                // The toe: 0 none, 1 display light, 2 encoded; alpha, beta, weight, fixed amplitude (or −1).
                uint(tone.toe.map { $0.encoded ? 2 : 1 } ?? 0)
                float(tone.toe?.alpha ?? 0)
                float(tone.toe?.beta ?? 0)
                float(tone.toe?.weight ?? 0)
                float(tone.toe?.fixed ?? -1)
                for (mask, channels, toned) in list {
                    uint(mask)
                    uint(channels)
                    uint(toned)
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
                let response = FittedModel.sharpening(detail, longEdge: longEdge)
                floats([response.gain, response.rolloff, response.threshold, response.nativeWeight])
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
                // ReferenceRenderer.vignette: its value by radius, and for darkening the way to
                // scene light and back.
                let radius = table(vignette.byRadius)
                let scene = vignette.lighten ? Self.none : table(vignette.toScene)
                let display = vignette.lighten ? Self.none : table(vignette.toDisplay)
                let at = offset
                if let light = vignette.light {
                    let axes = light.axes(width: frame.width, height: frame.height)
                    uint(2)
                    uint(radius)
                    floats([light.white, axes.x, axes.y, axes.z])
                } else {
                    flag(vignette.lighten)
                    uint(radius)
                    uint(scene)
                    uint(display)
                }
                ops.append((Op.vignette, at))
            case .halation(let halation):
                start(.halation(index: index, halation))
                let at = offset
                float(halation.strength)
                floats(halation.color, count: 3)
                ops.append((Op.halation, at))
            case .grain(let grain):
                let at = offset
                let field = grain.field(longEdge: longEdge)
                float(field.strength)
                float(field.cell)
                float(field.roughness)
                uint(grain.seed)
                ops.append((Op.grain, at))
            }
        }
        // Mask measurements keep the clamped samples used by the spatial stages.
        if locals, let canvasHeight {
            ops.append((Op.canvas, offset))
            float(canvasHeight)
        }
        switch ending {
        case .linear:
            break
        case .output(let space):
            let at = offset
            floats(RenderPlan.Output.matrix(space), count: 9)
            ops.append((Op.output, at))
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
        static let canvas: UInt32 = 12
    }
}

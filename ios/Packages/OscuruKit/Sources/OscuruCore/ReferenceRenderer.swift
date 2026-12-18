import Foundation

/// An RGB picture of floats, rows from the top, three values per pixel.
public struct ReferenceImage: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var pixels: [Float]

    public init(width: Int, height: Int, pixels: [Float]) {
        precondition(pixels.count == width * height * 3, "an RGB image needs width × height × 3 values")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Fills each pixel from its column and row.
    public init(width: Int, height: Int, _ color: (Int, Int) -> [Double]) {
        var pixels = [Float](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let value = color(x, y)
                for channel in 0..<3 { pixels[(y * width + x) * 3 + channel] = Float(value[channel]) }
            }
        }
        self.init(width: width, height: height, pixels: pixels)
    }

    public subscript(x: Int, y: Int) -> [Double] {
        get {
            let index = (y * width + x) * 3
            return [Double(pixels[index]), Double(pixels[index + 1]), Double(pixels[index + 2])]
        }
        set {
            let index = (y * width + x) * 3
            for channel in 0..<3 { pixels[index + channel] = Float(newValue[channel]) }
        }
    }

    public var longEdge: Int { Swift.max(width, height) }
}

/// A grey picture over the output frame (a subject matte, a depth estimate), sampled bilinearly
/// at fractions of the frame, so it can be any size.
public struct ReferenceMatte: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var values: [Float]

    public init(width: Int, height: Int, values: [Float]) {
        precondition(values.count == width * height, "a matte needs width × height values")
        self.width = width
        self.height = height
        self.values = values
    }

    /// The value at (u, v), fractions of the frame from its top-left corner; edges clamped.
    public func sample(_ u: Double, _ v: Double) -> Double {
        let x = Swift.min(Swift.max(u * Double(width) - 0.5, 0), Double(width - 1))
        let y = Swift.min(Swift.max(v * Double(height) - 0.5, 0), Double(height - 1))
        let x0 = Int(x)
        let y0 = Int(y)
        let x1 = Swift.min(x0 + 1, width - 1)
        let y1 = Swift.min(y0 + 1, height - 1)
        let fx = x - Double(x0)
        let fy = y - Double(y0)
        func at(_ x: Int, _ y: Int) -> Double { Double(values[y * width + x]) }
        let top = at(x0, y0) * (1 - fx) + at(x1, y0) * fx
        let bottom = at(x0, y1) * (1 - fx) + at(x1, y1) * fx
        return top * (1 - fy) + bottom * fy
    }
}

extension ReferenceMatte {
    /// Bilinearly brought to another size, pixel centres aligned.
    func resized(width: Int, height: Int) -> [Float] {
        var out = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                out[y * width + x] = Float(sample((Double(x) + 0.5) / Double(width), (Double(y) + 0.5) / Double(height)))
            }
        }
        return out
    }
}

/// The specification of Oscuru's rendering: every stage of a `RenderPlan`, exactly, on the CPU in
/// double precision. Deliberately simple and slow; the GPU renderer must match it stage by stage
/// (`docs/pipeline.md` gives the tolerances). Wherever this file and another renderer disagree,
/// this file is right.
///
/// Spatial work happens on two tiers. The detail tier is the working picture itself, radii being
/// fractions of its long edge. The coarse tier is the stage's input area-averaged to
/// `RenderPlan.proxyEdge` pixels on the long edge (or left as it is when smaller); fields worked out there come back to full size
/// bilinearly (pixel centres aligned), edge-aware ones as a guided filter's coefficients A and B
/// applied to the full-size picture (A · I + B), so edges stay sharp.
public enum ReferenceRenderer {
    /// What the photo itself provides for masks: the subject, people or a tapped object as a matte
    /// (nil when the phone found nothing, which leaves the area empty), and the phone's depth
    /// estimate (0 nearest, 1 farthest). Both cover the output frame.
    public struct MaskInputs {
        public var matte: (MaskArea) -> ReferenceMatte?
        public var depth: ReferenceMatte?
        /// Where "sensor" areas lie. Nil takes the frame for the sensor; `renderLinear` sets it
        /// from the plan's geometry and orientation when it is nil.
        public var sensor: SensorFrame?

        public init(matte: @escaping (MaskArea) -> ReferenceMatte? = { _ in nil }, depth: ReferenceMatte? = nil, sensor: SensorFrame? = nil) {
            self.matte = matte
            self.depth = depth
            self.sensor = sensor
        }
    }

    /// The sensor's size in pixels, and where a place on the output frame (fractions from its
    /// top-left) is on it (fractions of the sensor's rows and columns).
    public struct SensorFrame {
        public var width: Int
        public var height: Int
        public var place: (Double, Double) -> (Double, Double)

        public init(width: Int, height: Int, place: @escaping (Double, Double) -> (Double, Double)) {
            self.width = width
            self.height = height
            self.place = place
        }

        /// Through the geometry onto the developed image (`place`), then back to the sensor by
        /// the orientation stage 1 applied (`RenderPlan.sensorPoint`).
        public init(geometry: RenderPlan.Geometry, developedWidth: Int, developedHeight: Int, orientation: Int) {
            let turned = (5...8).contains(orientation)
            width = turned ? developedHeight : developedWidth
            height = turned ? developedWidth : developedHeight
            place = { u, v in
                let (x, y) = ReferenceRenderer.place(geometry, u, v, sourceWidth: developedWidth, sourceHeight: developedHeight)
                return RenderPlan.sensorPoint(x, y, orientation: orientation)
            }
        }
    }

    /// Renders `developed` (scene-linear ProPhoto, from the RAW developer) through the plan into a
    /// `width` × `height` picture, encoded in the plan's output space.
    /// `areas` holds one developed image per `plan.areas` entry, the same size as `developed`.
    public static func render(
        _ plan: RenderPlan, developed: ReferenceImage, areas: [ReferenceImage] = [], width: Int, height: Int, inputs: MaskInputs = MaskInputs()
    ) -> ReferenceImage {
        output(renderLinear(plan, developed: developed, areas: areas, width: width, height: height, inputs: inputs), space: plan.output.space)
    }

    /// The plan up to output: display-light linear ProPhoto.
    ///
    /// A frame longer than twice `proxyEdge` takes its coarse-tier inputs from a first pass of the
    /// whole plan at exactly twice the coarse tier's size (the developed image resampled straight to
    /// it), 2 × 2-averaged to the coarse tier, so tiled exports need no full-size pass for
    /// them. Up to that size the coarse inputs come from the frame itself.
    public static func renderLinear(
        _ plan: RenderPlan, developed: ReferenceImage, areas: [ReferenceImage] = [], width: Int, height: Int, inputs: MaskInputs = MaskInputs()
    ) -> ReferenceImage {
        precondition(areas.count == plan.areas.count, "one developed image for each of the plan's areas")
        let geometry = plan.stages.lazy.compactMap { stage -> RenderPlan.Geometry? in
            if case .geometry(let geometry) = stage { return geometry }
            return nil
        }.first ?? RenderPlan.Geometry(outputAspect: Double(width) / Double(height), homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])
        var inputs = inputs
        if inputs.sensor == nil {
            inputs.sensor = SensorFrame(geometry: geometry, developedWidth: developed.width, developedHeight: developed.height, orientation: plan.orientation)
        }
        var coarse: Coarse?
        let limit = 2 * plan.proxyEdge
        if Swift.max(width, height) > limit {
            // Exactly twice the coarse tier, so its coarse pictures are 2 × 2 averages on the same grid.
            let (pw, ph) = proxySize(width: width, height: height, edge: plan.proxyEdge)
            coarse = pass(
                plan, framed: resample(developed, geometry: geometry, width: 2 * pw, height: 2 * ph),
                areas: areas.map { resample($0, geometry: geometry, width: 2 * pw, height: 2 * ph) }, inputs: inputs, coarse: nil
            ).1
        }
        let k = blockSize(geometry, sourceWidth: developed.width, sourceHeight: developed.height, width: width, height: height)
        let sampling = PreviewSampling(plan, geometry: geometry, sourceWidth: developed.width,
                                       sourceHeight: developed.height, width: width, height: height, k: k)
        var meter: ReferenceImage?
        if sampling?.meter == true, coarse == nil {
            var original = resample(developed, geometry: geometry, width: width, height: height)
            for stage in plan.stages {
                switch stage {
                case .exposure(let e): exposure(&original, e) { _ in nil }
                case .profile(let p): profile(&original, p)
                default: break
                }
            }
            meter = proxy(original, edge: plan.proxyEdge)
        }
        var image = pass(
            plan, framed: resample(developed, geometry: geometry, width: width, height: height, sampling: sampling),
            areas: areas.map { resample($0, geometry: geometry, width: width, height: height) }, inputs: inputs, coarse: coarse, meter: meter
        ).0
        // Keep edge samples for the filters. Only the finished picture reveals the canvas,
        // and the file's own lens correction never changes its coverage.
        if let canvas = geometry.canvasHeight {
            var coverage = geometry
            coverage.lens = nil
            coverage.vignette = nil
            let scale = Double(height) / (canvas * Double(developed.height))
            func weight(_ p: Double, _ size: Int) -> Double {
                guard p.isFinite else { return 0 }
                return min(1, max(0, 1 + min(p, 1 - p) * Double(size) * scale))
            }
            for y in 0..<height {
                let v = (Double(y) + 0.5) / Double(height)
                for x in 0..<width {
                    let u = (Double(x) + 0.5) / Double(width)
                    let (sx, sy) = place(coverage, u, v, sourceWidth: developed.width, sourceHeight: developed.height)
                    if (0...1).contains(sx) && (0...1).contains(sy) { continue }
                    // Across the last pixel Lightroom blends toward white in square-root light.
                    let a = weight(sx, developed.width) * weight(sy, developed.height)
                    image[x, y] = a == 0 ? [1, 1, 1] : image[x, y].map {
                        let c = (1 - a) + a * max(0, $0).squareRoot()
                        return c * c
                    }
                }
            }
        }
        return image
    }

    /// Coarse-tier inputs by stage index, for the plan, its "current" measurement and its
    /// "original" one, and the two measured pictures on the coarse tier.
    struct Coarse {
        var main: [Int: ReferenceImage] = [:]
        var current: [Int: ReferenceImage] = [:]
        var original: [Int: ReferenceImage] = [:]
        var currentMeasured: ReferenceImage?
        var originalMeasured: ReferenceImage?
        /// The framed picture on the coarse tier, which the tone levels are measured from.
        var framed: ReferenceImage?
    }

    /// Masks (measured on `framed` alone), the framed areas laid over it by theirs, then every
    /// stage; with the coarse-tier inputs it used.
    static func pass(_ plan: RenderPlan, framed: ReferenceImage, areas: [ReferenceImage] = [], inputs: MaskInputs, coarse: Coarse?, meter: ReferenceImage? = nil) -> (ReferenceImage, Coarse) {
        var used = Coarse()
        var levels: FittedModel.ImageLevels?
        if plan.stages.contains(where: { if case .toneCurve(let tone) = $0 { return tone.measuresLevels } else { return false } }) {
            let picture = coarse?.framed ?? proxy(framed, edge: plan.proxyEdge)
            used.framed = picture
            levels = pictureLevels(plan, picture)
        }
        var weights: [[Float]] = []
        if !plan.masks.isEmpty {
            func measures(_ mask: Mask) -> Bool { mask.luminance != nil || mask.color != nil || mask.refine > 0 }
            var current: ReferenceImage?
            var original: ReferenceImage?
            if plan.masks.contains(where: { measures($0.mask) && $0.mask.measure != "original" }) {
                current = toDisplayP3(run(measurementStages(plan, original: false), on: framed, weights: [], proxyEdge: plan.proxyEdge, coarse: coarse?.current, used: &used.current, levels: levels, meter: meter))
                used.currentMeasured = coarse?.currentMeasured ?? current.map { proxy($0, edge: plan.proxyEdge) }
            }
            if plan.masks.contains(where: { measures($0.mask) && $0.mask.measure == "original" }) {
                original = toDisplayP3(run(measurementStages(plan, original: true), on: framed, weights: [], proxyEdge: plan.proxyEdge, coarse: coarse?.original, used: &used.original))
                used.originalMeasured = coarse?.originalMeasured ?? original.map { proxy($0, edge: plan.proxyEdge) }
            }
            weights = plan.masks.map {
                let isOriginal = $0.mask.measure == "original"
                return mask(
                    $0.mask, width: framed.width, height: framed.height, measured: isOriginal ? original : current, inputs: inputs, proxyEdge: plan.proxyEdge,
                    measuredProxy: isOriginal ? used.originalMeasured : used.currentMeasured)
            }
        }
        var composed = framed
        for (area, picture) in zip(plan.areas, areas) { mix(&composed, picture, by: weights[area.mask]) }
        let image = run(plan.stages, on: composed, weights: weights, proxyEdge: plan.proxyEdge, coarse: coarse?.main, used: &used.main, levels: levels, meter: meter)
        return (image, used)
    }

    /// The levels Whites, Blacks and Contrast follow (measured: Camera Raw's are of the picture
    /// before any slider): of the framed picture on the coarse tier through exposure's global gain
    /// and the base curve (the "original" measurement's stages); the frame's white raised Whites
    /// follows (`frameWhite`) of the same picture through the gain alone.
    static func pictureLevels(_ plan: RenderPlan, _ picture: ReferenceImage) -> FittedModel.ImageLevels {
        var image = picture
        var curve = RenderPlan.table(.sRGB) { $0 }
        for stage in measurementStages(plan, original: true) {
            switch stage {
            case .exposure(let exposure): self.exposure(&image, exposure) { _ in nil }
            case .toneCurve(let tone): curve = tone.curve
            default: break
            }
        }
        return imageLevels(image, curve: curve)
    }

    /// What tone and colour ranges are measured through: "current", every stage up to and
    /// including point colour without local adjustments; "original", exposure's global gain and
    /// the base tone curve only.
    public static func measurementStages(_ plan: RenderPlan, original: Bool) -> [RenderPlan.Stage] {
        guard original else {
            return plan.stages.filter {
                switch $0 {
                case .detail, .vignette, .halation, .grain: return false
                default: return true
                }
            }
        }
        return plan.stages.compactMap { stage -> RenderPlan.Stage? in
            switch stage {
            case .exposure(var exposure):
                exposure.local = []
                return .exposure(exposure)
            case .toneCurve(let curve): return .toneCurve(RenderPlan.ToneCurve(curve: curve.curve))
            default: return nil
            }
        }
    }

    /// Every stage but geometry, in order, with masks given as weights over the frame (one per
    /// `plan.masks` entry; none runs the plan without its local adjustments). A spatial stage's
    /// coarse input is `coarse[index]` when given, else its input area-averaged; `used` gets the one it took.
    static func run(_ stages: [RenderPlan.Stage], on framed: ReferenceImage, weights: [[Float]], proxyEdge: Int, levels: FittedModel.ImageLevels? = nil) -> ReferenceImage {
        var used: [Int: ReferenceImage] = [:]
        return run(stages, on: framed, weights: weights, proxyEdge: proxyEdge, coarse: nil, used: &used, levels: levels)
    }

    /// `levels` are the picture's (`pictureLevels`), for a tone curve stage that has any.
    static func run(
        _ stages: [RenderPlan.Stage], on framed: ReferenceImage, weights: [[Float]], proxyEdge: Int, coarse: [Int: ReferenceImage]?, used: inout [Int: ReferenceImage],
        levels: FittedModel.ImageLevels? = nil, meter: ReferenceImage? = nil
    ) -> ReferenceImage {
        var image = framed
        var gains: [Float]?
        // Raised Whites' stretch follows the frame's white after negative Highlights (`adaptiveTone`).
        var whiteShift = 0.0
        func weight(_ mask: Int) -> [Float]? { mask < weights.count ? weights[mask] : nil }
        func coarseInput(_ index: Int) -> ReferenceImage {
            let input = coarse?[index] ?? proxy(image, edge: proxyEdge)
            used[index] = input
            return input
        }
        for (index, stage) in stages.enumerated() {
            switch stage {
            case .geometry: break
            case .exposure(let exposure): self.exposure(&image, exposure, weight: weight)
            case .profile(let profile): self.profile(&image, profile)
            case .adaptiveTone(let tone):
                let input = coarseInput(index)
                var keepGain = false
                if index + 1 < stages.count, case .vignette(let vignette) = stages[index + 1] {
                    keepGain = vignette.light != nil
                }
                gains = adaptiveTone(&image, tone, weight: weight, coarse: input, meter: meter, keepGain: keepGain,
                                     white: levels?.white) { whiteShift = $0 }
            case .toneCurve(let curve): toneCurve(&image, curve, levels: levels, whiteShift: whiteShift, weight: weight)
            case .creativeProfile(let cube): apply(cube, to: &image)
            case .pointColor(let colour):
                if let cube = colour.cube { apply(cube, to: &image) }
                for local in colour.local {
                    guard let w = weight(local.mask) else { continue }
                    var adjusted = image
                    apply(local.value, to: &adjusted)
                    mix(&image, adjusted, by: w)
                }
            case .detail(let detail): self.detail(&image, detail, weight: weight)
            case .vignette(let vignette): self.vignette(&image, vignette, gains: gains)
            case .halation(let halation):
                let input = coarseInput(index)
                self.halation(&image, halation, coarse: input)
            case .grain(let grain): self.grain(&image, grain)
            }
        }
        return image
    }

    // MARK: Geometry

    /// Where output position (u, v) (fractions of the output frame) takes the developed image
    /// from, in fractions of it: the homography, the radial distortion, then the file's own lens
    /// warp. With it, the lens vignetting's gain there, at the radius after the homography.
    public static func place(_ g: RenderPlan.Geometry, _ u: Double, _ v: Double, sourceWidth: Int, sourceHeight: Int) -> (Double, Double) {
        placeAndGain(g, u, v, sourceWidth: sourceWidth, sourceHeight: sourceHeight).0
    }

    static func placeAndGain(_ g: RenderPlan.Geometry, _ u: Double, _ v: Double, sourceWidth: Int, sourceHeight: Int) -> ((Double, Double), Double) {
        let h = g.homography
        let w = h[6] * u + h[7] * v + h[8]
        guard w > 1e-6 else { return ((-1, -1), 1) }
        var x = (h[0] * u + h[1] * v + h[2]) / w
        var y = (h[3] * u + h[4] * v + h[5]) / w
        // Extrapolating lens polynomials far outside the sensor can fold a
        // point near the perspective horizon back onto the photograph.
        guard (-1...2).contains(x), (-1...2).contains(y) else { return ((x, y), 1) }
        let width = Double(sourceWidth)
        let height = Double(sourceHeight)
        let corner = hypot(width / 2, height / 2)
        let dx = (x - g.centre[0]) * width
        let dy = (y - g.centre[1]) * height
        let r2 = (dx * dx + dy * dy) / (corner * corner)
        let gain = g.vignette?.gain(r2.squareRoot()) ?? 1
        if g.distortion != [1, 0, 0, 0] {
            // The manual curve is measured out to the corner, where its
            // scale is one. Beyond it extrapolation can reflect the image
            // back into the uncovered canvas when the photo is scaled down.
            let k = g.distortion
            let t = min(1, r2)
            let factor = k[0] + k[1] * t + k[2] * t * t + k[3] * t * t * t
            x = g.centre[0] + (x - g.centre[0]) * factor
            y = g.centre[1] + (y - g.centre[1]) * factor
        }
        if let lens = g.lens {
            let cx = lens.centre[0] * width
            let cy = lens.centre[1] * height
            let m = [hypot(cx, cy), hypot(width - cx, cy), hypot(cx, height - cy), hypot(width - cx, height - cy)].max()!
            let xn = (x * width - cx) / m
            let yn = (y * height - cy) / m
            let r2 = xn * xn + yn * yn
            let k = lens.radial
            let radial = k[0] + k[1] * r2 + k[2] * r2 * r2 + k[3] * r2 * r2 * r2
            let xs = xn * radial + 2 * lens.tangential[0] * xn * yn + lens.tangential[1] * (r2 + 2 * xn * xn)
            let ys = yn * radial + 2 * lens.tangential[1] * xn * yn + lens.tangential[0] * (r2 + 2 * yn * yn)
            x = (cx + xs * m) / width
            y = (cy + ys * m) / height
        }
        return ((x, y), gain)
    }

    /// Each output pixel's centre goes through `place`, and its value is times the lens vignetting's gain. Where an output pixel spans s source
    /// pixels (measured at the frame's middle, the larger of its two steps), the source is first
    /// averaged in blocks of k × k pixels (`blockSize`; blocks at the right and bottom edges average
    /// the pixels they have); then sampled with Catmull-Rom weights, edges clamped.
    static func resample(_ source: ReferenceImage, geometry g: RenderPlan.Geometry, width: Int, height: Int, sampling: PreviewSampling? = nil) -> ReferenceImage {
        let sw = Double(source.width)
        let sh = Double(source.height)
        let k = blockSize(g, sourceWidth: source.width, sourceHeight: source.height, width: width, height: height)
        let prefiltered = k == 1 ? source : blockAverage(source, k)
        var out = ReferenceImage(width: width, height: height, pixels: [Float](repeating: 0, count: width * height * 3))
        for y in 0..<height {
            for x in 0..<width {
                let ((sx, sy), gain) = placeAndGain(g, (Double(x) + 0.5) / Double(width), (Double(y) + 0.5) / Double(height), sourceWidth: source.width, sourceHeight: source.height)
                let u = sx * sw / Double(k) - 0.5, v = sy * sh / Double(k) - 0.5
                let sample = catmullRom(prefiltered, u, v, sampling: sampling)
                out[x, y] = sample.map { $0 * gain }
            }
        }
        return out
    }

    /// The block the source is averaged in before sampling: the smallest power of two at least
    /// s / 2, s the source pixels one output pixel spans at the frame's middle (the larger of its two
    /// steps); 1 when s ≤ 2. An output pixel then spans more than one block and at most two, so the
    /// box is half to one output pixel wide and Catmull-Rom never samples sparser than 2:1. Powers of
    /// two so that a raw development's noise reduction, made at 1/2 or 1/4 inside the blocks, nests
    /// in them (docs/pipeline.md, stage 1).
    public static func blockSize(_ g: RenderPlan.Geometry, sourceWidth: Int, sourceHeight: Int, width: Int, height: Int) -> Int {
        let span = span(g, sourceWidth: sourceWidth, sourceHeight: sourceHeight, width: width, height: height)
        let limit = Swift.max(sourceWidth, sourceHeight)
        let half = span.isFinite ? Swift.max(1, Int(Swift.min(Double(limit), (span / 2).rounded(.up)))) : limit
        var k = 1
        while k < half { k *= 2 }
        return k
    }

    /// The source pixels one output pixel spans at the frame's middle: the larger of its two steps.
    public static func span(_ g: RenderPlan.Geometry, sourceWidth: Int, sourceHeight: Int, width: Int, height: Int) -> Double {
        func at(_ u: Double, _ v: Double) -> (Double, Double) { place(g, u, v, sourceWidth: sourceWidth, sourceHeight: sourceHeight) }
        let (cx, cy) = at(0.5, 0.5)
        let (ax, ay) = at(0.5 + 1 / Double(width), 0.5)
        let (bx, by) = at(0.5, 0.5 + 1 / Double(height))
        let sw = Double(sourceWidth)
        let sh = Double(sourceHeight)
        return Swift.max(hypot((ax - cx) * sw, (ay - cy) * sh), hypot((bx - cx) * sw, (by - cy) * sh))
    }

    static func blockAverage(_ image: ReferenceImage, _ k: Int) -> ReferenceImage {
        let width = (image.width + k - 1) / k
        let height = (image.height + k - 1) / k
        return ReferenceImage(width: width, height: height) { bx, by in
            var sum = [0.0, 0.0, 0.0]
            var count = 0.0
            for y in (by * k)..<Swift.min((by + 1) * k, image.height) {
                for x in (bx * k)..<Swift.min((bx + 1) * k, image.width) {
                    let p = image[x, y]
                    for c in 0..<3 { sum[c] += p[c] }
                    count += 1
                }
            }
            return sum.map { $0 / count }
        }
    }

    static func cubicWeights(_ t: Double) -> [Double] {
        let t2 = t * t
        let t3 = t2 * t
        return [(-t3 + 2 * t2 - t) / 2, (3 * t3 - 5 * t2 + 2) / 2, (-3 * t3 + 4 * t2 + t) / 2, (t3 - t2) / 2]
    }

    static func catmullRom(_ image: ReferenceImage, _ x: Double, _ y: Double, sampling: PreviewSampling? = nil) -> [Double] {
        // Match the GPU's resampler. All four taps coincide beyond the edge.
        let x = Swift.min(Double(image.width + 3), Swift.max(-4, x))
        let y = Swift.min(Double(image.height + 3), Swift.max(-4, y))
        let x0 = Int(floor(x))
        let y0 = Int(floor(y))
        let tx = x - Double(x0), ty = y - Double(y0)
        let wx = cubicWeights(tx), wy = cubicWeights(ty)
        let px = sampling.map { PreviewSampling.weights(tx, $0.radius.x) } ?? wx
        let py = sampling.map { PreviewSampling.weights(ty, $0.radius.y) } ?? wy
        var sum = [0.0, 0.0, 0.0], linear = sum, toe = sum
        for j in 0..<4 {
            let row = Swift.min(Swift.max(y0 - 1 + j, 0), image.height - 1)
            for i in 0..<4 {
                let column = Swift.min(Swift.max(x0 - 1 + i, 0), image.width - 1)
                let w = wx[i] * wy[j]
                let index = (row * image.width + column) * 3
                for c in 0..<3 {
                    let value = Double(image.pixels[index + c])
                    sum[c] += w * value
                    if let sampling {
                        let z = max(value, 0)
                        let weight = px[i] * py[j]
                        linear[c] += weight * value
                        toe[c] += weight * z * (z / (z + sampling.knee))
                    }
                }
            }
        }
        return sampling?.combine(linear, toe: toe, original: sum) ?? sum
    }

    // MARK: Tiers

    /// The coarse tier's size for a picture: `edge` on the long side (or the picture's own, when
    /// smaller), the other in proportion (rounded, at least 1).
    public static func proxySize(width: Int, height: Int, edge: Int) -> (Int, Int) {
        let long = Swift.max(width, height)
        guard long > edge else { return (width, height) }
        let scale = Double(edge) / Double(long)
        return (Swift.max(1, Int((Double(width) * scale).rounded())), Swift.max(1, Int((Double(height) * scale).rounded())))
    }

    /// Area-average resampling of `channels`-interleaved values: output pixel i covers input
    /// [i · W / w, (i + 1) · W / w), each input pixel weighted by its overlap. Rows, then columns.
    static func areaResample(_ values: [Float], channels: Int, width: Int, height: Int, to newWidth: Int, _ newHeight: Int) -> [Float] {
        func weights(_ from: Int, _ to: Int) -> [[(Int, Double)]] {
            let scale = Double(from) / Double(to)
            return (0..<to).map { i in
                let start = Double(i) * scale
                let end = Double(i + 1) * scale
                var list: [(Int, Double)] = []
                var j = Int(floor(start))
                while Double(j) < end, j < from {
                    let overlap = Swift.min(end, Double(j + 1)) - Swift.max(start, Double(j))
                    if overlap > 0 { list.append((j, overlap / scale)) }
                    j += 1
                }
                return list
            }
        }
        let columns = weights(width, newWidth)
        let rows = weights(height, newHeight)
        var across = [Float](repeating: 0, count: newWidth * height * channels)
        for y in 0..<height {
            for x in 0..<newWidth {
                for c in 0..<channels {
                    var sum = 0.0
                    for (j, w) in columns[x] { sum += w * Double(values[(y * width + j) * channels + c]) }
                    across[(y * newWidth + x) * channels + c] = Float(sum)
                }
            }
        }
        var out = [Float](repeating: 0, count: newWidth * newHeight * channels)
        for y in 0..<newHeight {
            for x in 0..<newWidth {
                for c in 0..<channels {
                    var sum = 0.0
                    for (j, w) in rows[y] { sum += w * Double(across[(j * newWidth + x) * channels + c]) }
                    out[(y * newWidth + x) * channels + c] = Float(sum)
                }
            }
        }
        return out
    }

    static func proxy(_ image: ReferenceImage, edge: Int) -> ReferenceImage {
        let (w, h) = proxySize(width: image.width, height: image.height, edge: edge)
        return ReferenceImage(width: w, height: h, pixels: areaResample(image.pixels, channels: 3, width: image.width, height: image.height, to: w, h))
    }

    static func upsample(_ values: [Float], width: Int, height: Int, to newWidth: Int, _ newHeight: Int) -> [Float] {
        if width == newWidth && height == newHeight { return values }
        return ReferenceMatte(width: width, height: height, values: values).resized(width: newWidth, height: newHeight)
    }

    // MARK: Masks

    /// One mask over a `width` × `height` frame. A mask that grows, shrinks or snaps to edges is
    /// worked out on the coarse tier (its measured picture there, `measuredProxy` or the measured
    /// picture area-averaged) and brought back: bilinearly, or when it snaps, as the guided
    /// filter's coefficients applied to the full-size measured luma.
    public static func mask(
        _ mask: Mask, width: Int, height: Int, measured: ReferenceImage?, inputs: MaskInputs, proxyEdge: Int = 1024, measuredProxy: ReferenceImage? = nil
    ) -> [Float] {
        let (pw, ph) = proxySize(width: width, height: height, edge: proxyEdge)
        let needsProxy = mask.grow != 0 || mask.refine > 0 || mask.luminance?.rank == true
        let measuredProxy = needsProxy ? measuredProxy ?? measured.map { proxy($0, edge: proxyEdge) } : nil
        // Ranks come from the coarse tier's picture, so every size of a frame gets the same ones.
        let ranks = mask.luminance?.rank == true ? measuredProxy.map(luminanceRanks) : nil
        guard mask.grow != 0 || mask.refine > 0 else { return weights(mask, width: width, height: height, measured: measured, inputs: inputs, ranks: ranks) }
        var values = weights(mask, width: pw, height: ph, measured: measuredProxy, inputs: inputs, ranks: ranks)
        if mask.grow != 0 {
            let radius = abs(mask.grow) * Double(Swift.max(pw, ph))
            values = morphology(values, width: pw, height: ph, radius: radius, grow: mask.grow > 0)
        }
        guard mask.refine > 0, let measured, let measuredProxy else { return upsample(values, width: pw, height: ph, to: width, height) }
        // EdgeSnap's guided filter, its coefficients brought to full size and applied to full-size luma.
        let strength = Swift.min(1, mask.refine)
        let radius = Swift.max(1, Int(((0.006 + 0.03 * strength) * Double(Swift.max(pw, ph))).rounded()))
        let guideProxy = channel(measuredProxy, ColorPipeline.luma)
        let (a, b) = guidedCoefficients(values, guide: guideProxy, width: pw, height: ph, radius: radius, epsilon: 0.001)
        let fullA = upsample(a, width: pw, height: ph, to: width, height)
        let fullB = upsample(b, width: pw, height: ph, to: width, height)
        let guide = channel(measured, ColorPipeline.luma)
        let gain = 1 + 2 * strength
        return (0..<(width * height)).map { index in
            let q = Double(fullA[index]) * Double(guide[index]) + Double(fullB[index])
            return Float(Swift.min(1, Swift.max(0, 0.5 + (q - 0.5) * gain)))
        }
    }

    /// A mask's weights before growing and snapping: its areas joined (the strongest wins),
    /// intersected (the weakest wins), subtracted (times one minus the area), inverted, then times
    /// its tone and colour ranges (`ColorPipeline.rangeWeight` of the measured picture; a ranked
    /// tone band of the luma's rank, `ranks`) and its depth band.
    static func weights(_ mask: Mask, width: Int, height: Int, measured: ReferenceImage?, inputs: MaskInputs, ranks: [Double]? = nil) -> [Float] {
        func area(_ area: MaskArea) -> [Float] { self.area(area, width: width, height: height, inputs: inputs) }
        var result = area(mask.area)
        for other in mask.add { result = zip(result, area(other)).map { Swift.max($0, $1) } }
        for other in mask.intersect { result = zip(result, area(other)).map { Swift.min($0, $1) } }
        for other in mask.subtract { result = zip(result, area(other)).map { $0 * (1 - $1) } }
        if mask.invert { result = result.map { 1 - $0 } }
        if mask.luminance != nil || mask.color != nil, let measured {
            let ranked = mask.luminance?.rank == true
            let ranks = ranks ?? (ranked ? luminanceRanks(measured) : [])
            for index in 0..<(width * height) {
                let p = index * 3
                let (r, g, b) = (Double(measured.pixels[p]), Double(measured.pixels[p + 1]), Double(measured.pixels[p + 2]))
                var weight = ColorPipeline.rangeWeight(r, g, b, luminance: ranked ? nil : mask.luminance, color: mask.color)
                if ranked, let band = mask.luminance { weight *= band.weight(rank(ColorPipeline.luma(r, g, b), ranks)) }
                result[index] *= Float(weight)
            }
        }
        if let band = mask.depth {
            // Without a depth estimate nothing is at any distance: the mask is empty.
            let depth = inputs.depth?.resized(width: width, height: height)
            for index in 0..<(width * height) { result[index] *= Float(depth.map { band.weight(Double($0[index])) } ?? 0) }
        }
        return result.map { Swift.min(1, Swift.max(0, $0)) }
    }

    /// One area's weight at each pixel's centre.
    /// - Radial: r the distance from the centre in the ellipse's own frame (1 on the ellipse): 1
    ///   within 1 − feather, falling linearly to 0 at 1.
    /// - Linear: 1 at `from`, falling linearly to 0 at `to`, along the line between them.
    /// - Outline and brush: s the signed distance in pixels to the polygon's edge (even-odd, inside
    ///   positive) or to the strokes' edge (`size` wide, round ends); the weight is
    ///   ½ erfc(−s / (σ √2)), σ = feather / 2 of the long edge and at least half a pixel: a straight
    ///   edge blurred by a Gaussian of σ.
    /// - Subject, people, object and sky: the platform's matte. Where it found nothing (no matte,
    ///   or none of it reaching `foundMatte`) the area is empty, inverted or not.
    /// - An inverted area is one minus all that.
    /// The share of `picture` (a measured one) whose luma lies below each of 257 evenly spaced
    /// levels from 0 to 1: its 256-bin histogram, summed. Each pixel is shared linearly between
    /// the two bins whose centres it lies between (all in the end bin beyond the end centres), so
    /// ranks move continuously with luma and float precision can't jump a bin.
    static func luminanceRanks(_ picture: ReferenceImage) -> [Double] {
        var counts = [Double](repeating: 0, count: 256)
        let count = picture.width * picture.height
        for index in 0..<count {
            let p = index * 3
            let luma = ColorPipeline.luma(Double(picture.pixels[p]), Double(picture.pixels[p + 1]), Double(picture.pixels[p + 2]))
            let s = Swift.min(255.5, Swift.max(0.5, luma * 256)) - 0.5
            let j = Int(s)
            let f = s - Double(j)
            counts[j] += 1 - f
            if f > 0 { counts[j + 1] += f }
        }
        var ranks = [0.0]
        for value in counts { ranks.append(ranks.last! + value / Double(Swift.max(1, count))) }
        return ranks
    }

    /// A luma's rank: `ranks` (`luminanceRanks`) at it, linear between levels.
    static func rank(_ luma: Double, _ ranks: [Double]) -> Double {
        let x = Swift.min(256, Swift.max(0, luma * 256))
        let i = Swift.min(255, Int(x))
        return ranks[i] + (ranks[i + 1] - ranks[i]) * (x - Double(i))
    }

    /// The least a matte must reach somewhere for its area to count as found.
    public static let foundMatte: Float = 0.5

    static func area(_ area: MaskArea, width: Int, height: Int, inputs: MaskInputs) -> [Float] {
        if area.space == "sensor", area.type == "radial" || area.type == "linear" { return sensorArea(area, width: width, height: height, inputs: inputs) }
        var values = [Float](repeating: 0, count: width * height)
        let longEdge = Double(Swift.max(width, height))
        func each(_ f: (Double, Double) -> Double) {
            for y in 0..<height {
                for x in 0..<width { values[y * width + x] = Float(f(Double(x) + 0.5, Double(y) + 0.5)) }
            }
        }
        let sigma = Swift.max(0.5, area.feather * longEdge / 2)
        func soft(_ signed: Double) -> Double { 0.5 * erfc(-signed / (sigma * 2.0.squareRoot())) }
        switch area.type {
        case "radial":
            let radians = area.angle * .pi / 180
            let (c, s) = (cos(radians), sin(radians))
            let feather = area.feather * 100
            each { px, py in
                // Into the ellipse's own frame: undo the move, the clockwise turn and the stretch.
                let dx = px - area.x * Double(width)
                let dy = py - area.y * Double(height)
                let ex = (c * dx + s * dy) / (area.width * Double(width) / 2)
                let ey = (-s * dx + c * dy) / (area.height * Double(height) / 2)
                // Camera Raw's measured falloff around the ellipse (FittedModel.radialMask).
                return FittedModel.radialMask(distance: (ex * ex + ey * ey).squareRoot(), feather: feather)
            }
        case "linear":
            let fx = area.from[0] * Double(width)
            let fy = area.from[1] * Double(height)
            let dx = area.to[0] * Double(width) - fx
            let dy = area.to[1] * Double(height) - fy
            let length2 = dx * dx + dy * dy
            // Camera Raw's measured profile along the gradient (FittedModel.linearMask): t is 1 at `from`.
            each { px, py in FittedModel.linearMask(1 - ((px - fx) * dx + (py - fy) * dy) / length2) }
        case "frame":
            values = [Float](repeating: 1, count: width * height)
        case "subject", "people", "object", "sky":
            // Measured: where Camera Raw finds nothing, the area is empty inverted or not (no
            // subject, no background either).
            guard let matte = inputs.matte(area), matte.values.contains(where: { $0 >= Self.foundMatte }) else { return values }
            values = matte.resized(width: width, height: height)
        case "outline":
            let polygon = area.points.map { ($0[0] * Double(width), $0[1] * Double(height)) }
            each { px, py in
                var inside = false
                var nearest = Double.infinity
                for index in polygon.indices {
                    let a = polygon[index]
                    let b = polygon[(index + 1) % polygon.count]
                    if (a.1 > py) != (b.1 > py), px < a.0 + (py - a.1) * (b.0 - a.0) / (b.1 - a.1) { inside.toggle() }
                    nearest = Swift.min(nearest, segmentDistance(px, py, a, b))
                }
                return soft(inside ? nearest : -nearest)
            }
        case "brush":
            let radius = area.size * longEdge / 2
            let strokes = area.strokes.map { $0.map { ($0[0] * Double(width), $0[1] * Double(height)) } }
            each { px, py in
                var nearest = Double.infinity
                for stroke in strokes {
                    if stroke.count == 1 { nearest = Swift.min(nearest, hypot(px - stroke[0].0, py - stroke[0].1)) }
                    for index in stroke.indices.dropLast() { nearest = Swift.min(nearest, segmentDistance(px, py, stroke[index], stroke[index + 1])) }
                }
                return soft(radius - nearest)
            }
        default:
            values = [Float](repeating: 1, count: width * height)
        }
        return area.invert ? values.map { 1 - $0 } : values
    }

    /// A radial or linear area placed on the sensor (`MaskArea.space` "sensor"), worked out in
    /// the sensor's pixels at each output pixel's centre as it lands there.
    static func sensorArea(_ area: MaskArea, width: Int, height: Int, inputs: MaskInputs) -> [Float] {
        let sensor = inputs.sensor ?? SensorFrame(width: width, height: height) { ($0, $1) }
        let sw = Double(sensor.width), sh = Double(sensor.height)
        let alpha: (Double, Double) -> Double
        if area.type == "radial" {
            // Camera Raw's ellipse for the box (FittedModel.radialEllipse) and its falloff.
            let c = FittedModel.radialEllipse(halfWidth: area.width * sw / 2, halfHeight: area.height * sh / 2, angle: area.angle)
            let determinant = Swift.max(c.xx * c.yy - c.xy * c.xy, 1e-12)
            let feather = area.feather * 100
            alpha = { x, y in
                let dx = (x - area.x) * sw, dy = (y - area.y) * sh
                let d2 = (c.yy * dx * dx - 2 * c.xy * dx * dy + c.xx * dy * dy) / determinant
                return FittedModel.radialMask(distance: Swift.max(0, d2).squareRoot(), feather: feather)
            }
        } else {
            let fx = area.from[0] * sw, fy = area.from[1] * sh
            let dx = area.to[0] * sw - fx, dy = area.to[1] * sh - fy
            let length2 = dx * dx + dy * dy
            alpha = { x, y in FittedModel.linearMask(1 - ((x * sw - fx) * dx + (y * sh - fy) * dy) / length2) }
        }
        var values = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let (sx, sy) = sensor.place((Double(x) + 0.5) / Double(width), (Double(y) + 0.5) / Double(height))
                values[y * width + x] = Float(alpha(sx, sy))
            }
        }
        return area.invert ? values.map { 1 - $0 } : values
    }

    static func segmentDistance(_ px: Double, _ py: Double, _ a: (Double, Double), _ b: (Double, Double)) -> Double {
        let dx = b.0 - a.0
        let dy = b.1 - a.1
        let length2 = dx * dx + dy * dy
        let t = length2 == 0 ? 0 : Swift.min(1, Swift.max(0, ((px - a.0) * dx + (py - a.1) * dy) / length2))
        return hypot(px - (a.0 + t * dx), py - (a.1 + t * dy))
    }

    /// Greatest (grow) or least value within a disc of `radius` pixels (offsets with
    /// dx² + dy² ≤ radius²) around each pixel; outside the frame doesn't count.
    static func morphology(_ values: [Float], width: Int, height: Int, radius: Double, grow: Bool) -> [Float] {
        let reach = Int(radius)
        var offsets: [(Int, Int)] = []
        for dy in -reach...reach {
            for dx in -reach...reach where Double(dx * dx + dy * dy) <= radius * radius { offsets.append((dx, dy)) }
        }
        var out = values
        for y in 0..<height {
            for x in 0..<width {
                var best = values[y * width + x]
                for (dx, dy) in offsets {
                    let sx = x + dx
                    let sy = y + dy
                    guard sx >= 0, sx < width, sy >= 0, sy < height else { continue }
                    best = grow ? Swift.max(best, values[sy * width + sx]) : Swift.min(best, values[sy * width + sx])
                }
                out[y * width + x] = best
            }
        }
        return out
    }

    // MARK: Spatial primitives

    /// A Gaussian blur of σ pixels: the kernel cut at ⌈3σ⌉ and normalized, edges clamped, rows then
    /// columns; σ below a quarter pixel leaves the values as they are.
    static func blur(_ values: [Float], width: Int, height: Int, sigma: Double) -> [Float] {
        guard sigma >= 0.25 else { return values }
        let reach = Swift.max(1, Int((3 * sigma).rounded(.up)))
        var kernel = (-reach...reach).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }
        var rows = [Float](repeating: 0, count: values.count)
        for y in 0..<height {
            for x in 0..<width {
                var sum = 0.0
                for k in -reach...reach { sum += kernel[k + reach] * Double(values[y * width + Swift.min(Swift.max(x + k, 0), width - 1)]) }
                rows[y * width + x] = Float(sum)
            }
        }
        var out = rows
        for y in 0..<height {
            for x in 0..<width {
                var sum = 0.0
                for k in -reach...reach { sum += kernel[k + reach] * Double(rows[Swift.min(Swift.max(y + k, 0), height - 1) * width + x]) }
                out[y * width + x] = Float(sum)
            }
        }
        return out
    }

    /// He et al.'s guided filter, as its coefficients: box means (`EdgeSnap.boxMean`, a square of
    /// side 2r + 1 clipped to the frame) of a = cov(I, p) / (var(I) + ε) and b = mean(p) − a · mean(I).
    /// The filtered values are A · I + B.
    static func guidedCoefficients(_ p: [Float], guide: [Float], width: Int, height: Int, radius: Int, epsilon: Double) -> ([Float], [Float]) {
        func mean(_ values: [Float]) -> [Float] { EdgeSnap.boxMean(values, width: width, height: height, radius: radius) }
        let meanI = mean(guide)
        let meanP = mean(p)
        let meanII = mean(zip(guide, guide).map(*))
        let meanIP = mean(zip(guide, p).map(*))
        var a = [Float](repeating: 0, count: p.count)
        var b = [Float](repeating: 0, count: p.count)
        for index in p.indices {
            let variance = Double(meanII[index]) - Double(meanI[index]) * Double(meanI[index])
            let covariance = Double(meanIP[index]) - Double(meanI[index]) * Double(meanP[index])
            let ai = covariance / (variance + epsilon)
            a[index] = Float(ai)
            b[index] = Float(Double(meanP[index]) - ai * Double(meanI[index]))
        }
        return (mean(a), mean(b))
    }

    static func channel(_ image: ReferenceImage, _ f: (Double, Double, Double) -> Double) -> [Float] {
        (0..<(image.width * image.height)).map { index in
            let p = index * 3
            return Float(f(Double(image.pixels[p]), Double(image.pixels[p + 1]), Double(image.pixels[p + 2])))
        }
    }

    /// Linear ProPhoto (D50) luminance.
    public static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double { 0.2880402 * r + 0.7118741 * g + 0.0000857 * b }

    /// The sum of each local value times its mask's weight, at every pixel.
    static func localSum<Value>(_ locals: [RenderPlan.Local<Value>], count: Int, weight: (Int) -> [Float]?, _ value: (Value) -> Double) -> [Double] {
        var sum = [Double](repeating: 0, count: count)
        for local in locals {
            guard let w = weight(local.mask) else { continue }
            let v = value(local.value)
            for index in 0..<count { sum[index] += Double(w[index]) * v }
        }
        return sum
    }

    static func mix(_ image: inout ReferenceImage, _ other: ReferenceImage, by weight: [Float]) {
        for index in 0..<(image.width * image.height) {
            let w = weight[index]
            guard w > 0 else { continue }
            for c in 0..<3 {
                let p = index * 3 + c
                image.pixels[p] += (other.pixels[p] - image.pixels[p]) * w
            }
        }
    }

    // MARK: Per-pixel stages

    /// Every channel times the gain, and times each local gain raised to its mask's weight.
    static func exposure(_ image: inout ReferenceImage, _ exposure: RenderPlan.Exposure, weight: (Int) -> [Float]?) {
        for index in 0..<(image.width * image.height) {
            var gains = [exposure.gain, exposure.gain, exposure.gain]
            for local in exposure.local {
                guard let w = weight(local.mask)?[index], w > 0 else { continue }
                for c in 0..<3 { gains[c] *= pow(local.value[c], Double(w)) }
            }
            if let rendered = exposure.rendered {
                let rgb = rendered.apply((0..<3).map { Double(image.pixels[index * 3 + $0]) })
                for c in 0..<3 { image.pixels[index * 3 + c] = Float(rgb[c] * gains[c]) }
            } else {
                for c in 0..<3 { image.pixels[index * 3 + c] = Float(Double(image.pixels[index * 3 + c]) * gains[c]) }
            }
        }
    }

    /// Each hue/saturation map in turn (`FittedModel.hueSatMap`: bilinear over its nodes, hue
    /// wrapping); then the shadow tint: green times 1 − 0.15 · tint, fading out from black to 0.18
    /// of luminance.
    static func profile(_ image: inout ReferenceImage, _ profile: RenderPlan.Profile) {
        let maps = profile.maps.map(\.fitted)
        let scene = profile.response?.scene
        for y in 0..<image.height {
            for x in 0..<image.width {
                let value = image[x, y]
                var p = FittedModel.RGB(value[0], value[1], value[2])
                if let weight = profile.blackFloorWeight {
                    for c in 0..<3 { p[c] -= weight * Swift.min(p[c], 0) }
                }
                if let scene { p = scene.apply(p, gain: profile.sceneGain ?? 1) }
                for map in maps { p = FittedModel.hueSatMap(p, map) }
                if profile.shadowTint != 0 {
                    let w = 1 - ColorPipeline.smoothstep(0, 0.18, luminance(p.x, p.y, p.z))
                    p.y *= 1 - 0.15 * profile.shadowTint * w
                }
                image[x, y] = [p.x, p.y, p.z]
            }
        }
    }

    /// Normally the middle channel keeps its place between the two extremes.
    /// The fitted RAW look lets it follow its own response in bright colours.
    public static func rgbTone(_ p: [Double], _ curve: (Double) -> Double, shoulder: Double = 0, greenKnee: Double = 0) -> [Double] {
        let order = [0, 1, 2].sorted { p[$0] > p[$1] || (p[$0] == p[$1] && $0 < $1) }
        let (hi, mid, lo) = (order[0], order[1], order[2])
        var out = p
        out[hi] = curve(p[hi])
        out[lo] = curve(p[lo])
        out[mid] = p[hi] == p[lo] ? out[hi] : out[lo] + (out[hi] - out[lo]) * (p[mid] - p[lo]) / (p[hi] - p[lo])
        let warm = greenKnee > 0 && p[0] > p[1] && p[1] > p[2] && p[2] > 0
        if warm || (shoulder > 0 && p[hi] > 0.1) {
            let independent = curve(p[mid])
            if shoulder > 0 {
                let weight = shoulder * ColorPipeline.smoothstep(0.1, 0.5, p[hi])
                out[mid] += weight * (independent - out[mid])
            }
            // On warm RAW ramps the hue line leaves bright orange too red.
            // Ease into the remaining rise with zero slope at the join.
            if warm {
                let rise = Swift.max(0, independent - out[mid])
                // Fade out near the gamut edge, where lifting green can
                // exaggerate false colour in fine Bayer patterns.
                let weight = ColorPipeline.smoothstep(0.05, 0.20, p[2] / p[0])
                out[mid] += weight * rise * rise / (rise + greenKnee)
            }
        }
        return out
    }

    /// The curve as `rgbTone`, then each local curve the same way, blended in by its mask.
    /// `FittedModel.imageLevels` of `coarse` through `curve` (hue-preserving), from the sRGB
    /// encoding of its ProPhoto luminance, clipped to 0…1.
    /// With the frame's white (`frameWhite`) of `coarse` itself, before the curve.
    static func imageLevels(_ coarse: ReferenceImage, curve: RenderPlan.Table) -> FittedModel.ImageLevels {
        var encoded = [Double](repeating: 0, count: coarse.width * coarse.height)
        for index in encoded.indices {
            let p = rgbTone(coarse[index % coarse.width, index / coarse.width], curve.evaluate)
            encoded[index] = Swift.min(1, FittedModel.srgbEncode(Swift.max(0, prophotoLuminance(p))))
        }
        var levels = FittedModel.imageLevels(encodedLuminance: encoded, width: coarse.width, height: coarse.height)
        levels.white = frameWhite(coarse)
        return levels
    }

    /// The frame's white that raised Whites follows (`RenderPlan.SceneLevels`): ProPhoto
    /// luminance in scene light (each pixel's at least 10⁻¹²) averaged in whole square blocks,
    /// about 128 to the long edge (`whiteBlock`), and the 99th percentile of the blocks' log2
    /// (linear between ranks).
    static func frameWhite(_ picture: ReferenceImage) -> Double {
        let f = whiteBlock(width: picture.width, height: picture.height)
        let w = picture.width / f, h = picture.height / f
        var s = [Double](repeating: 0, count: w * h)
        for y in 0..<(h * f) {
            for x in 0..<(w * f) { s[(y / f) * w + x / f] += Swift.max(1e-12, prophotoLuminance(picture[x, y])) }
        }
        let n = Double(f * f)
        var l = s.map { log2(Swift.max(1e-12, $0 / n)) }
        l.sort()
        let r = 0.99 * Double(l.count - 1)
        let i = Int(r.rounded(.down)), j = Swift.min(i + 1, l.count - 1)
        return l[i] + (r - Double(i)) * (l[j] - l[i])
    }

    /// The side of `frameWhite`'s blocks: about 128 to the long edge, whole blocks only, and at
    /// least one block across and down.
    public static func whiteBlock(width: Int, height: Int) -> Int {
        let side = Swift.max(1, Int((Double(Swift.max(width, height)) / 128).rounded()))
        return Swift.min(side, Swift.min(width, height))
    }

    static func prophotoLuminance(_ p: [Double]) -> Double { 0.2880402 * p[0] + 0.7118741 * p[1] + 0.0000857 * p[2] }

    /// Lowering Blacks bends each primary independently. Raising Blacks and
    /// adjusting Whites change luminance. Contrast preserves hue.
    static func toneLevels(_ p: [Double], _ levels: RenderPlan.Levels, _ image: FittedModel.ImageLevels) -> [Double] {
        func adjust(_ value: Double, _ slider: FittedModel.ToneSlider, _ amount: Double) -> Double {
            let e = FittedModel.srgbEncode(Swift.max(0, value))
            return FittedModel.srgbDecode(FittedModel.toneLevel(e, slider, amount, levels: image))
        }
        var rgb = p
        if levels.blacks < 0 {
            rgb = rgb.map { adjust($0, .blacks, levels.blacks) }
        }
        if levels.blacks > 0 || levels.whites != 0 {
            let luminance = Swift.max(0, prophotoLuminance(rgb))
            var e = FittedModel.srgbEncode(luminance)
            if levels.blacks > 0 { e = FittedModel.toneLevel(e, .blacks, levels.blacks, levels: image) }
            e = FittedModel.toneLevel(e, .whites, levels.whites, levels: image)
            let target = FittedModel.srgbDecode(e)
            if target > luminance && luminance < 0.01 {
                // Blue contributes only 0.0000857 to ProPhoto Y. Scaling by target / Y
                // turns a faint trace of blue into a bright spot when black is lifted.
                // Apply the lift proportionally above a small neutral pedestal so the
                // output still has the requested Y and tends to grey at black.
                let pedestal = 0.0005 * (1 - ColorPipeline.smoothstep(0, 0.01, luminance))
                let lift = (target - luminance) / (luminance + pedestal)
                rgb = rgb.map { $0 + ($0 + pedestal) * lift }
            } else {
                let scale = luminance > 0 ? target / luminance : 0
                rgb = rgb.map { $0 * scale }
            }
            if levels.whites > 0 { rgb = whiteMap(rgb, luminance: target) }
        }
        guard levels.contrast != 0 else { return rgb }
        return rgbTone(rgb) { adjust($0, .contrast, levels.contrast) }
    }

    /// Raised Whites can take a colour's largest channel past 1, where an export would clip each
    /// channel on its own and shift the hue. Such a colour moves straight towards the grey of its
    /// luminance `luminance` (at most 1) until its largest channel is 1; its luminance is kept.
    /// Colours within 1 are unchanged.
    static func whiteMap(_ p: [Double], luminance: Double) -> [Double] {
        let high = Swift.max(p[0], p[1], p[2])
        guard high > 1 else { return p }
        let grey = Swift.min(luminance, 1)
        let s = Swift.min(1, Swift.max(0, (1 - grey) / (high - grey)))
        return p.map { grey + ($0 - grey) * s }
    }

    /// Raised Whites' scene gains (`RenderPlan.SceneLevels`) on scene light `p`, for the frame's
    /// white `white` (log2, `FittedModel.ImageLevels.white`): one for luminance, and each
    /// channel's own (1 for a channel at or below 0). The stretch takes the frame's white after
    /// negative Highlights, `white` + `shift` (`adaptiveTone`).
    static func raisedGains(_ p: [Double], _ range: RenderPlan.SceneLevels, white: Double, shift: Double = 0) -> (whole: Double, own: [Double]) {
        let stretch = range.whiteStretch * Swift.max(0, range.whiteCeiling - (white + shift + log2(range.whiteScale)))
        func gain(_ level: Double) -> Double {
            exp2(range.whiteGain * exp2(range.whiteFall * Swift.min(0, log2(Swift.max(1e-12, level)) - white)) + stretch)
        }
        return (gain(prophotoLuminance(p)), p.map { $0 > 0 ? gain($0) : 1 })
    }

    /// The curve's output for scene light `scene` at pixel `index`: the camera finish, the toe (`RenderPlan.Toe`
    /// at amplitude `toe`), local
    /// Temperature and Tint, local Whites, Blacks and Contrast, then `settings` (the picture's levels).
    static func toneDisplay(
        _ scene: [Double], _ tone: RenderPlan.ToneCurve, finish: CameraResponse.Finish?, toe: Double, settings: RenderPlan.Levels?,
        levels: FittedModel.ImageLevels?, index: Int, weight: (Int) -> [Float]?
    ) -> [Double] {
        var p = rgbTone(scene, tone.curve.evaluate, shoulder: tone.shoulder ?? 0, greenKnee: tone.greenKnee ?? 0)
        if let finish { p = finish.apply(p) }
        if toe > 0, let shape = tone.toe { p = shape.apply(p, amplitude: toe) }
        if let balance = tone.balance {
            for local in balance.local {
                guard let w = weight(local.mask)?[index], w > 0 else { continue }
                var scene = rgbTone(p, balance.toScene.evaluate)
                for c in 0..<3 { scene[c] = Swift.max(0, scene[c] * local.value[c]) }
                let adjusted = rgbTone(scene, balance.toDisplay.evaluate)
                for c in 0..<3 { p[c] += (adjusted[c] - p[c]) * Double(w) }
            }
        }
        for local in tone.localTones {
            guard let w = weight(local.mask)?[index], w > 0 else { continue }
            var adjusted = p
            if let channels = local.value.channels { adjusted = adjusted.map(channels.evaluate) }
            if let curve = local.value.tone { adjusted = rgbTone(adjusted, curve.evaluate) }
            for c in 0..<3 { p[c] += (adjusted[c] - p[c]) * Double(w) }
        }
        if let settings, let levels { p = toneLevels(p, settings, levels) }
        return p
    }

    /// Raised Whites on a colour mosaic (`SceneLevels.whiteBlend` > 0) blends two pictures: the
    /// ordinary one, with Whites on the display side, and the scene response's, rendered with
    /// the display controls but Whites: half the picture through the luminance gain
    /// (`raisedGains`), half each channel taken from the picture through that channel's gain.
    /// `whiteShift`: the change at the frame's white from negative Highlights (`adaptiveTone`).
    static func toneCurve(
        _ image: inout ReferenceImage, _ tone: RenderPlan.ToneCurve, levels: FittedModel.ImageLevels? = nil, whiteShift: Double = 0,
        weight: (Int) -> [Float]?
    ) {
        let finish = tone.response?.finish
        var raised: (range: RenderPlan.SceneLevels, white: Double, settings: RenderPlan.Levels?)?
        if let range = tone.scene, range.whiteBlend > 0, let white = levels?.white {
            raised = (range, white, tone.levelsWithoutWhites)
        }
        let toe = tone.toe?.amplitude(p1: levels?.p1) ?? 0
        for index in 0..<(image.width * image.height) {
            let x = index % image.width
            let y = index / image.width
            var scene = image[x, y]
            var raisedScenes: [[Double]] = []
            if let range = tone.scene {
                if range.whiteRate < 0 {
                    let y = Swift.min(256, Swift.max(0x1p-12, prophotoLuminance(scene) * range.whiteScale))
                    let z = pow(y, 1.133333)
                    let gain = exp2(range.whiteRate * z / (1 + z / range.whiteSpan))
                    scene = scene.map { $0 * gain }
                }
                if let raised {
                    let gains = raisedGains(scene, raised.range, white: raised.white, shift: whiteShift)
                    raisedScenes = ([gains.whole] + gains.own).map { g in scene.map { $0 * g } }
                }
                if range.blackLift > 0 {
                    func lift(_ p: [Double]) -> [Double] {
                        let y = Swift.max(0, prophotoLuminance(p))
                        let gain = 1 + range.blackLift / (y + range.blackKnee)
                        return p.map { $0 * gain }
                    }
                    scene = lift(scene)
                    raisedScenes = raisedScenes.map(lift)
                }
            }
            var p = toneDisplay(scene, tone, finish: finish, toe: toe, settings: tone.levels, levels: levels, index: index, weight: weight)
            if let raised, !raisedScenes.isEmpty {
                func display(_ s: [Double]) -> [Double] {
                    toneDisplay(s, tone, finish: finish, toe: toe, settings: raised.settings, levels: levels, index: index, weight: weight)
                }
                let whole = display(raisedScenes[0])
                let b = raised.range.whiteBlend
                p = (0..<3).map { c in
                    let own = display(raisedScenes[1 + c])[c]
                    return (1 - b) * p[c] + b * (0.5 * whole[c] + 0.5 * own)
                }
            }
            image[x, y] = p
        }
    }

    static func apply(_ cube: RenderPlan.Cube, to image: inout ReferenceImage) {
        for y in 0..<image.height {
            for x in 0..<image.width { image[x, y] = lookup(cube, image[x, y]) }
        }
    }

    /// Clamped to 0…1, encoded, looked up with tetrahedral interpolation (the cell split along its
    /// diagonal by the order of the three fractions), decoded.
    public static func lookup(_ cube: RenderPlan.Cube, _ linear: [Double]) -> [Double] {
        let n = cube.size
        let f = linear.map { cube.input.encode(Swift.min(1, Swift.max(0, $0))) * Double(n - 1) }
        let i = f.map { Swift.min(Int($0), n - 2) }
        let (fr, fg, fb) = (f[0] - Double(i[0]), f[1] - Double(i[1]), f[2] - Double(i[2]))
        func corner(_ r: Int, _ g: Int, _ b: Int) -> [Double] {
            let offset = (((i[2] + b) * n + i[1] + g) * n + i[0] + r) * 3
            return [Double(cube.values[offset]), Double(cube.values[offset + 1]), Double(cube.values[offset + 2])]
        }
        // The path from corner 000 to 111 along the axes in decreasing order of their fractions.
        let fractions: [(axis: Int, fraction: Double)] = [(0, fr), (1, fg), (2, fb)]
        let steps = fractions.sorted { (a: (axis: Int, fraction: Double), b: (axis: Int, fraction: Double)) -> Bool in
            a.fraction > b.fraction || (a.fraction == b.fraction && a.axis < b.axis)
        }
        var at = [0, 0, 0]
        var previous = corner(0, 0, 0)
        var out = previous
        for (axis, fraction) in steps {
            at[axis] = 1
            let next = corner(at[0], at[1], at[2])
            for c in 0..<3 { out[c] += fraction * (next[c] - previous[c]) }
            previous = next
        }
        return out.map { cube.output.decode(Swift.max(0, $0)) }
    }

    // MARK: Spatial stages

    /// Highlights follow the bright end of the picture, shadows its key. Measure both before
    /// the guided filter, on the whole coarse tier (including when rendering only a region).
    static func adaptiveMiddles(_ coarseL: [Float]) -> (highlights: Double, shadows: Double, p90: Double, p99: Double, key: Double) {
        let middle = log2(0.18)
        let key = coarseL.reduce(0.0) { $0 + Double($1) } / Double(coarseL.count)
        let sorted = coarseL.sorted()
        let p90 = Double(sorted[9 * (sorted.count - 1) / 10])
        let p99 = Double(sorted[99 * (sorted.count - 1) / 100])
        return (middle + 0.75 * (p90 - middle - 1.5), middle + 0.5 * (key - middle), p90, p99, key)
    }

    /// Suppress colour ratios near black.
    static func meanSaturation(_ coarse: ReferenceImage) -> Double {
        var sum = 0.0
        for i in stride(from: 0, to: coarse.pixels.count, by: 3) {
            let r = coarse.pixels[i], g = coarse.pixels[i + 1], b = coarse.pixels[i + 2]
            let peak = Swift.max(r, g, b)
            sum += Double(Swift.min(1, (peak - Swift.min(r, g, b)) / Swift.max(peak, 0.005)))
        }
        return sum / Double(coarse.width * coarse.height)
    }

    /// Mean saturation and headroom modulate the frame-wide part of negative Highlights.
    static func recoveryWeight(_ coarse: ReferenceImage, p90: Double, key: Double) -> Double {
        let saturation = meanSaturation(coarse)
        // Dark surroundings dilute a small bright subject's contribution to mean
        // saturation. Allow for up to two stops of separation from the scene key.
        // A neutral scene still receives no extra correction at any contrast.
        let contrast = ColorPipeline.smoothstep(1, 2, p90 - key)
        let headroom = 1 - ColorPipeline.smoothstep(-3, 0.6, p90) + contrast * ColorPipeline.smoothstep(1.75, 4.25, -p90)
        return ColorPipeline.smoothstep(0.45, 0.62, saturation + 0.25 * contrast) * headroom
    }

    /// The difference in stops between the geometric and harmonic means
    /// increases when a small, very dark area lies below a dim subject.
    /// Cap each contribution six stops below the key so a dead pixel cannot
    /// set exposure for the whole image.
    static func darkSpread(_ logLight: [Float], key: Double) -> Double {
        let sum = logLight.reduce(0.0) { $0 + exp2(Swift.min(6, key - Double($1))) }
        return log2(sum / Double(logLight.count))
    }

    static func shadowTail(_ logLight: [Float], key: Double, p90: Double) -> Double {
        let gap = Swift.max(1, p90 - key)
        // A log-normal distribution predicts ln(2)/2 × (gap/1.28155)²
        // stops. Require twice that spread before treating the tail as unusual.
        let excess = darkSpread(logLight, key: key) - 0.422 * gap * gap
        return ColorPipeline.smoothstep(1.0 / 3.0, 0.5, excess)
    }

    static func frameRecovery(_ tone: RenderPlan.AdaptiveTone, coarse: ReferenceImage, logLight: [Float],
                              key: Double, p90: Double, p99: Double) -> Double {
        var recovery = 0.0
        if let ev = tone.shadowDarkening ?? tone.recoveryEV {
            // The broad warm lift depends on both captured and edited headroom.
            // Use their midpoint in stops. Highlight recovery uses edited light.
            let shift = ev > 0 ? 0.5 * (tone.shadowExposureEV ?? 0) : 0
            let weight = recoveryWeight(coarse, p90: p90 - shift, key: key - shift)
            if ev < 0, tone.amounts.highlights < 0 {
                let isolated = ColorPipeline.smoothstep(0.65, 1.8, p99 - p90) * (1 - ColorPipeline.smoothstep(-1.5, -0.25, p90))
                recovery = ev * (1 - 0.38 * isolated) * weight
            } else {
                recovery = ev * (ev > 0 ? Swift.min(1, weight) : weight)
            }
        }
        guard let exposure = tone.shadowExposureEV else { return recovery }
        let dark = exposure - p90
        let tail = shadowTail(logLight, key: key, p90: p90)
        // A dim, flat subject can have the same dark tail as a backlit scene.
        // Require contrast before lifting the whole frame in very low light.
        let dim = ColorPipeline.smoothstep(2.5, 4, dark)
        let contrast = ColorPipeline.smoothstep(1, 2, p90 - key)
        let balance = tone.shadowBalance - Swift.max(0, tone.shadowBalance) * dim * (1 - contrast)
        let shared = balance / 3 * tail * ColorPipeline.smoothstep(1, 2.5, dark)
        // Count only the part not already supplied by the illuminant model.
        let overlap = Swift.min(Swift.max(recovery, 0), Swift.max(Swift.min(recovery, 0), shared))
        recovery += shared - overlap
        // Near black a long tail can be sensor noise alone.
        recovery *= 1 - 0.85 * tail * ColorPipeline.smoothstep(4, 5.25, dark)
        if tone.shadowDarkening != nil {
            let spread = brightSpread(logLight, key: key, exposure: exposure)
            let broad = ColorPipeline.smoothstep(0.625, 1.875, spread)
            let dim = ColorPipeline.smoothstep(4, 6, exposure - key)
            let flat = ShadowResponse.flatWeight(spread: spread, headroom: dark)
            let signal = ShadowResponse.recordedLight(p90: p90, exposure: exposure, baselineEV: tone.shadowBaselineEV)
            recovery *= signal * (1 - 0.8 * broad * (1 - dim)) * (1 - 0.875 * flat)
        }
        return recovery
    }

    /// Bright regions can be too small to move the 90th percentile. The
    /// arithmetic mean responds to them long before the geometric mean.
    /// Cap each contribution one stop above white before the Exposure edit.
    static func brightSpread(_ logLight: [Float], key: Double, exposure: Double) -> Double {
        let ceiling = exposure + 1
        let sum = logLight.reduce(0.0) { $0 + exp2(Swift.min(ceiling, Double($1))) }
        return Swift.min(5, Swift.max(0, log2(sum / Double(logLight.count)) - key))
    }

    /// The ordinary lift levels off at 1.5 stops. In a dim scene with small,
    /// bright sources, extend it smoothly into the shadows. The extra stops
    /// taper off near black and as the strongest channel approaches middle gray.
    static func extraShadowLift(depth: Double, spread: Double, logPeak: Double, ordinary: Double) -> Double {
        let x = -0.60 + 0.76 * spread + 0.58 * depth
        let toe = 0.025 + 0.085 * spread + Swift.max(0, x) + 0.175 * log1p(exp(-abs(x) / 0.175))
        let lift = Swift.min(toe, 0.625 * Swift.max(0, -2.5 - logPeak))
        return ColorPipeline.smoothstep(-14, -10, logPeak) * Swift.min(3, Swift.max(0, lift - ordinary))
    }

    /// With the brightest tenth near or above white, Lightroom lifts more
    /// of the midtones. Its lift in stops stays nearly fixed across exposures
    /// in the shadows and falls when highlights are also being recovered.
    static func backlitShadows(_ base: Double, highlights: Double) -> Double {
        2.25 * (1 + 0.33 * Swift.min(highlights, 0)) * (1 - ColorPipeline.smoothstep(-6, -0.1, base))
    }

    /// Least primary in a square, in two separable minimum passes. A small
    /// light surrounded by dark pixels cannot set the colour of the air.
    static func darkChannel(_ values: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        var rows = values
        for y in 0..<height {
            let at = y * width
            for x in 0..<width {
                var low = values[at + x]
                for i in Swift.max(0, x - radius)...Swift.min(width - 1, x + radius) {
                    low = Swift.min(low, values[at + i])
                }
                rows[at + x] = low
            }
        }
        var result = rows
        for y in 0..<height {
            for x in 0..<width {
                var low = rows[y * width + x]
                for i in Swift.max(0, y - radius)...Swift.min(height - 1, y + radius) {
                    low = Swift.min(low, rows[i * width + x])
                }
                result[y * width + x] = low
            }
        }
        return result
    }

    struct Airlight {
        let color: SIMD3<Double>
        let confidence: Double
    }

    /// The least of each channel at the four corners, clamped to the frame.
    private static func corners(_ proxy: ReferenceImage, at i: Int, radius: Int) -> SIMD3<Double> {
        let x = i % proxy.width, y = i / proxy.width
        var low = SIMD3<Double>(repeating: .infinity)
        for row in [Swift.max(0, y - radius), Swift.min(proxy.height - 1, y + radius)] {
            for col in [Swift.max(0, x - radius), Swift.min(proxy.width - 1, x + radius)] {
                let offset = 3 * (row * proxy.width + col)
                for c in 0..<3 { low[c] = Swift.min(low[c], Swift.max(0, Double(proxy.pixels[offset + c]))) }
            }
        }
        return low
    }

    /// Start with the top 0.1% by dark channel, sharing ties independently
    /// of scan order. Also sample the colour just outside bright white cores.
    static func airlight(_ proxy: ReferenceImage, dark: [Float]) -> Airlight {
        let n = RenderPlan.AdaptiveTone.airlightCount(pixels: dark.count)
        let threshold = dark.sorted()[dark.count - n]
        let radius = RenderPlan.AdaptiveTone.airlightRadius(edge: proxy.longEdge)
        let r = Int(radius)
        let fraction = Double(radius) - Double(r)
        var surround = SIMD4<Double>.zero
        var sum = SIMD4<Double>.zero, ties = SIMD4<Double>.zero
        var above = 0, equal = 0
        for i in dark.indices where dark[i] >= 0.55 * threshold {
            let rgb = SIMD3<Double>(Swift.max(0, Double(proxy.pixels[3 * i])),
                                    Swift.max(0, Double(proxy.pixels[3 * i + 1])),
                                    Swift.max(0, Double(proxy.pixels[3 * i + 2])))
            let sample = SIMD4(rgb, (rgb * rgb).sum())
            if dark[i] > threshold {
                sum += sample
                above += 1
            } else if dark[i] == threshold {
                ties += sample
                equal += 1
            }
            let d = Double(dark[i])
            let saturation = 1 - rgb.min() / Swift.max(1e-8, rgb.max())
            let weight = ColorPipeline.smoothstep(0.55, 1.30, d / Swift.max(Double(threshold), 1e-6))
                * ColorPipeline.smoothstep(3, 7, rgb.min() / Swift.max(d, 1e-6))
                * (1 - ColorPipeline.smoothstep(0.05, 0.22, saturation))
            if weight > 0 {
                let inner = corners(proxy, at: i, radius: r)
                let outer = corners(proxy, at: i, radius: r + 1)
                surround += SIMD4(inner + (outer - inner) * fraction, 1) * weight
            }
        }
        let average = (sum + ties * (Double(n - above) / Double(equal))) / Double(n)
        let color = SIMD3(average.x, average.y, average.z)
        let white = color.sum() / 3
        // A consistent tint can be subtracted from the picture. Several
        // different bright objects are weaker evidence for a cast in the air.
        let difference = color - white
        let signal = (difference * difference).sum()
        let scatter = Swift.max(0, average.w - (color * color).sum())
        let confidence = signal / Swift.max(1e-12, signal + scatter)
        let limit = Swift.min(1, color.min() / Swift.max(1e-9, color.max() - color.min()))
        let trust = confidence * limit / Swift.max(1, white)
        guard surround.w > 1 else { return Airlight(color: color, confidence: trust) }

        let rim = SIMD3(surround.x, surround.y, surround.z) / surround.w
        let count = surround.w - 1
        let support = count / (count + 0.1 * Double(n))
        let contrast = (rim.max() - rim.min()) * support / Swift.max(white, 1e-6)
        let weight = ColorPipeline.smoothstep(0.28, 0.45, contrast)
        let tint = rim - 0.5 * rim.min()
        let light = tint * ((rim.sum() / 3) / Swift.max(tint.sum() / 3, 1e-12))
        return Airlight(color: color + (light - color) * weight, confidence: trust + (1 - trust) * weight)
    }

    /// Both directions start at the incoming colour. Positive amounts remove
    /// a veil tinted by the airlight and limit the change in saturation. Negative amounts
    /// interpolate toward the measured air colour in log light.
    static func dehazed(_ pixel: SIMD3<Double>, amount: Double, dark: Double, air: Airlight, slope: Double = 0) -> SIMD3<Double> {
        guard amount != 0, dark > 0 else { return pixel }
        let white = Swift.max(1e-6, air.color.sum() / 3)
        // A whole-frame mask can remove more haze than global +100.
        // Negative amounts still end at the measured hazy colour.
        let a = Swift.min(amount > 0 ? 1.1 : 1, abs(amount))
        let c = SIMD3<Double>(Swift.max(0, pixel.x), Swift.max(0, pixel.y), Swift.max(0, pixel.z))
        if amount > 0 {
            let peak = c.max()
            let weight = ColorPipeline.smoothstep(0.207, 0.490, peak)
            let tint = white + (air.color - white) * air.confidence
            let ambient = (tint / white) * (1 - weight) + (tint + 0.208 * (peak - tint)) * weight
            let coverage = dark / Swift.max(peak, 1e-6)
            let guided = ColorPipeline.smoothstep(0.62, 0.85, slope) * (1 - ColorPipeline.smoothstep(0.85, 1, coverage))
            let removal = 0.857 + 0.143 * guided * ColorPipeline.smoothstep(0.05, 0.20, c.min())
            // Even when a mask takes the amount to 1.1, the brightest
            // channel keeps at least 1 - 1.1 × 0.9 of its incoming signal.
            let limit = 0.90 * peak / Swift.max(1e-6, peak, ambient.max())
            let fog = Swift.min(limit, removal * dark / Swift.max(1e-6, ambient.sum() / 3))
            let clear = c + (c - ambient) * (a * fog / (1 - fog))
            let top = clear.max()
            guard top > 0 else { return .zero }
            let floor = 0.392 * (c.min() / Swift.max(peak, 1e-9)) * top
            let scale = Swift.min(1, (top - floor) / Swift.max(top - clear.min(), 1e-9))
            return top - (top - clear) * scale
        }
        let hazy = air.color + (c - air.color) * exp(-4.75 * dark / white)
        var out = SIMD3<Double>.zero
        for k in 0..<3 {
            let start = log2(Swift.max(c[k], 1e-6))
            let end = log2(Swift.max(hazy[k], 1e-6))
            out[k] = exp2(start + a * (end - start))
        }
        return out
    }

    /// Changes to log₂ luminance L (of linear ProPhoto, at least 2⁻²⁰), applied by scaling every
    /// channel by 2^ΔL. With m = log₂ 0.18 and amounts the global ones plus each local one times
    /// its mask's weight:
    /// - base B = A↑ · L + B↑, A and B the guided filter's coefficients of the coarse tier's L
    ///   with itself (radius `baseRadius` of its long edge, rounded, at least 1; ε = 0.25);
    /// - highlights start at 1.5 · amount · smoothstep(midH − 2, midH + 5, B).
    ///   Negative global amounts blend toward a soft knee above the mean
    ///   as the brightest one percent approaches white and separates from the mean.
    /// - positive shadows: ΔL += 1.5 · amount · (1 − smoothstep(midS − 3, midS + 0.375, B));
    ///   midH and midS from `adaptiveMiddles`. Blend positive global Bayer Shadows
    ///   toward `backlitShadows` as the original 90th percentile approaches white.
    ///   Negative amounts darken progressively below a scene-dependent anchor.
    /// - positive clarity enhances local Laplacian detail on the coarse tier and
    ///   the difference from the full-size image within a narrow range of stops. Past
    ///   `Clarity.frameStart` it also adds the frame-scale response (`Clarity.analyse`).
    /// - negative clarity adds 0.6 · amount · (L − C↑) · (1 − smoothstep(1.5, 4, |B − m|)),
    ///   where C is the coarse log luminance blurred at `clarityRadius` of the long edge.
    /// - texture: ΔL += 0.5 · amount · (L − G(L)), G a blur of σ = `textureRadius` of the full long edge;
    /// - remove haze in incoming light, before multiplying by 2^ΔL. Positive global
    ///   Dehaze is scaled by `AdaptiveTone.dehazeStrength` of the metered 90th percentile.
    ///   Negative Dehaze adds haze after the gain.
    /// - with negative global Highlights and the frame's white `white` (log2, as
    ///   `FittedModel.ImageLevels.white`), `whiteShift` gets the global change in stops at that
    ///   level (at most 0): raised Whites' stretch follows the frame's white after this gain.
    @discardableResult
    static func adaptiveTone(
        _ image: inout ReferenceImage, _ tone: RenderPlan.AdaptiveTone, weight: (Int) -> [Float]?,
        coarse: ReferenceImage, meter: ReferenceImage? = nil, keepGain: Bool = false,
        white: Double? = nil, whiteShift: ((Double) -> Void)? = nil
    ) -> [Float]? {
        let (width, height) = (image.width, image.height)
        let count = width * height
        var gains = keepGain ? [Float](repeating: 1, count: count) : nil
        func total(_ value: (RenderPlan.AdaptiveTone.Amounts) -> Double) -> [Double] {
            let global = value(tone.amounts)
            return localSum(tone.local, count: count, weight: weight, value).map { $0 + global }
        }
        let highlights = total(\.highlights)
        let shadows = total(\.shadows)
        let clarity = total(\.clarity)
        let texture = total(\.texture)
        var dehaze = total(\.dehaze)
        func logLuminance(_ r: Double, _ g: Double, _ b: Double) -> Double { log2(Swift.max(luminance(r, g, b), 0x1p-20)) }
        let coarseEdge = Double(coarse.longEdge)
        func up(_ values: [Float]) -> [Float] { upsample(values, width: coarse.width, height: coarse.height, to: width, height) }
        let logL = channel(image, logLuminance)
        let coarseL = channel(coarse, logLuminance)
        let (a, b) = guidedCoefficients(coarseL, guide: coarseL, width: coarse.width, height: coarse.height,
                                        radius: Swift.max(1, Int((tone.baseRadius * coarseEdge).rounded())), epsilon: 0.25)
        let (fullA, fullB) = (up(a), up(b))
        let clarityBase = clarity.contains { $0 < 0 } ? up(blur(coarseL, width: coarse.width, height: coarse.height, sigma: tone.clarityRadius * coarseEdge)) : logL
        let framed = clarity.contains { $0 > Clarity.frameStart }
        let analysed = clarity.contains { $0 > 0 } ? Clarity.analyse(coarseL, width: coarse.width, height: coarse.height, frame: framed) : nil
        let detail = analysed.map { up($0.detail) } ?? []
        let frameResponse = framed ? up(analysed?.frame ?? []) : []
        let guide = detail.isEmpty ? [] : up(coarseL)
        let textureBase = texture.contains { $0 != 0 } ? blur(logL, width: width, height: height, sigma: tone.textureRadius * Double(image.longEdge)) : logL
        func atmosphere() -> (air: Airlight, a: [Float], b: [Float])? {
            guard dehaze.contains(where: { $0 != 0 }) else { return nil }
            let radii = tone.hazeRadii(edge: coarse.longEdge)
            let least = channel(coarse) { Swift.max(0, Swift.min($0, $1, $2)) }
            func dark(_ radius: Int) -> [Float] {
                darkChannel(least, width: coarse.width, height: coarse.height, radius: radius)
            }
            let light = airlight(coarse, dark: dark(radii.air))
            let coefficients = guidedCoefficients(dark(radii.veil), guide: channel(coarse, luminance),
                                                  width: coarse.width, height: coarse.height,
                                                  radius: radii.guide, epsilon: 0.0075)
            return (light, up(coefficients.0), up(coefficients.1))
        }
        let haze = atmosphere()
        let middle = log2(0.18)
        let light = meter.map { channel($0, logLuminance) } ?? coarseL
        let (midH, midS, p90, p99, key) = adaptiveMiddles(light)
        if tone.amounts.dehaze > 0 {
            // Positive global Dehaze follows the frame's brightness; masks keep their amounts.
            let global = RenderPlan.AdaptiveTone.globalDehaze(tone.amounts.dehaze, p90: p90)
            dehaze = localSum(tone.local, count: count, weight: weight, \.dehaze).map { $0 + global }
        }
        let shadowAnchor = key - 0.8108 + 0.634 * (p90 - key)
        // A broad bright area above white can inflate the measured range.
        let extent = ColorPipeline.smoothstep(2, 4, p90 - key) * (1 - ColorPipeline.smoothstep(-0.15, 0.6, p90))
        let shadowWidth = 0.691 + (0.875 - 0.691) * extent
        let spread = p99 - key
        let bright = ColorPipeline.smoothstep(0, 7.25, spread) * ColorPipeline.smoothstep(-1.75, 0, p99)
        let sparse = ColorPipeline.smoothstep(5.25, 7, -key) * ColorPipeline.smoothstep(3.25, 4.5, spread)
        let tail = Swift.max(bright, sparse)
        let metered = frameRecovery(tone, coarse: coarse, logLight: light, key: key, p90: p90, p99: p99)
        let lowering = tone.shadowDarkening == nil ? 0 : metered
        let recovery = metered - lowering
        let protection = Swift.min(tone.shadowProtection ?? 0, Swift.max(-recovery, 0)) * ColorPipeline.smoothstep(2, 3, p90 - key)
        let backlit = tone.shadowExposureEV.map { ColorPipeline.smoothstep(-1.5, 0.5, p90 - $0) } ?? 0
        var range = 0.0, dim = 0.0, narrow = 0.0, anchor = 0.0
        if let exposure = tone.shadowExposureEV, tone.amounts.shadows > 0 {
            range = brightSpread(light, key: key, exposure: exposure)
            let sparse = 1 - ColorPipeline.smoothstep(-1.75, -0.75, p90 - exposure)
            dim = ColorPipeline.smoothstep(4.25, 5.75, exposure - key) * sparse * ColorPipeline.smoothstep(1.5, 2.25, range)
            // Pulling exposure down moves a narrow band of midtones into the
            // ordinary shadow curve. Keep the knee tied to the scene instead.
            narrow = (1 - backlit) * ColorPipeline.smoothstep(0, 1.5, -exposure) * (1 - ColorPipeline.smoothstep(0.5, 1.5, range))
            anchor = p90 - 1.75 - 0.25 * (key - exposure + 3.5)
        }
        func gain(_ base: Double, peak logPeak: Double, highlights h: Double, shadows s: Double) -> Double {
            let protected = protection * (1 - ColorPipeline.smoothstep(midH - 1.5, midH + 0.75, base))
            var response = 1.5 * ColorPipeline.smoothstep(midH - 2, midH + 5, base)
            if tone.amounts.highlights < 0, h < 0 {
                let x = base - key - 1.3217
                let rise = Swift.max(x, 0) + 0.458 * log1p(exp(-abs(x) / 0.458))
                response += tail * (0.0888 + 0.8017 * rise - response)
            }
            var delta = recovery + protected + h * response
            let ordinary = 1 - ColorPipeline.smoothstep(midS - 3, midS + 0.375, base)
            if s < 0 {
                // Softplus in stops. Keep the exponent nonpositive even at a black edge.
                let x = shadowAnchor - base
                let depth = Swift.max(x, 0) + shadowWidth * log1p(exp(-abs(x) / shadowWidth))
                delta += s * (0.0277 + 0.4772 * depth)
                let amount = Swift.max(tone.amounts.shadows, s)
                delta += amount * lowering * (1 - ColorPipeline.smoothstep(key, key + 4, base))
            } else {
                delta += 1.5 * s * ordinary
            }
            if (backlit > 0 || dim > 0 || narrow > 0), let ev = tone.shadowExposureEV {
                let amount = Swift.max(0, Swift.min(tone.amounts.shadows, s))
                let balance = Swift.max(0, Swift.min(tone.amounts.highlights, 0) + amount)
                if backlit > 0 {
                    let lift = backlitShadows(base - ev, highlights: tone.amounts.highlights)
                    delta += amount * backlit * (lift - 1.5 * ordinary)
                }
                if narrow > 0 {
                    let x = anchor - base
                    let depth = Swift.max(x, 0) + 0.5 * log1p(exp(-2 * abs(x)))
                    let lift = Swift.min(2.25, 0.125 + 0.5 * depth)
                    delta += amount * narrow * (lift - 1.5 * ordinary)
                }
                if balance * dim > 0 {
                    let extra = extraShadowLift(depth: key - base, spread: range, logPeak: logPeak, ordinary: 1.5 * ordinary)
                    delta += balance * dim * extra
                }
            }
            return delta
        }

        let global = tone.amounts
        let curve = ShadowResponse(tone).map { response in
            let saturation = meanSaturation(coarse)
            let dark = darkSpread(light, key: key)
            let weights = response.coefficients(key: key, p90: p90, p99: p99, bright: range,
                                               dark: dark, saturation: saturation)
            let extra = ShadowResponse.darkResponse(coarse, key: key, p90: p90, p99: p99, spread: range,
                                                    exposure: response.exposure, balance: tone.unpairedShadows)
            return response.curve(weights, key: key, p90: p90, midH: midH, midS: midS,
                                  extra: extra, recovery: recovery, p99: p99, spread: range, dark: dark, saturation: saturation) {
                gain($0, peak: $0, highlights: global.highlights, shadows: $1)
            }
        }
        if let white, let whiteShift, global.highlights < 0 {
            let change = curve.map { $0.sample(white).x }
                ?? gain(white, peak: white, highlights: global.highlights, shadows: global.shadows)
            whiteShift(Swift.min(0, change))
        }
        let toe = Swift.max(0, tone.shadowBalance) * dim
        for index in 0..<count {
            let l = Double(logL[index])
            let base = Double(fullA[index]) * l + Double(fullB[index])
            let h = highlights[index], s = shadows[index]
            var logPeak = base
            if dim > 0 {
                let i = 3 * index
                let peak = Swift.max(image.pixels[i], image.pixels[i + 1], image.pixels[i + 2])
                logPeak = log2(Swift.max(Double(peak), 0x1p-20))
            }
            var delta: Double
            if let curve, h == global.highlights, s == global.shadows {
                delta = curve.sample(base).x
                if toe > 0 {
                    let ordinary = 1.5 * (1 - ColorPipeline.smoothstep(midS - 3, midS + 0.375, base))
                    func detail(_ peak: Double) -> Double {
                        extraShadowLift(depth: key - base, spread: range, logPeak: peak, ordinary: ordinary)
                    }
                    delta += toe * (detail(logPeak) - detail(base))
                }
            } else {
                delta = gain(base, peak: logPeak, highlights: h, shadows: s)
                // A local adjustment can cancel the correction, never amplify it.
                if let curve {
                    let lift = Swift.max(0, Swift.min(1, s / global.shadows))
                    delta += curve.sample(base).y * lift
                    if global.highlights > 0 {
                        delta += curve.shared * Swift.max(0, Swift.min(lift, h / global.highlights))
                    }
                }
            }
            if clarity[index] > 0 {
                let difference = l - Double(guide[index])
                let fine = difference * exp(-difference * difference / 4.5)
                delta += clarity[index] * (Double(detail[index]) + 1.0028 * fine)
                if !frameResponse.isEmpty {
                    delta += Swift.max(0, clarity[index] - Clarity.frameStart) * Double(frameResponse[index])
                }
            } else {
                delta += 0.6 * clarity[index] * (l - Double(clarityBase[index])) * (1 - ColorPipeline.smoothstep(1.5, 4, abs(base - middle)))
            }
            delta += 0.5 * texture[index] * (l - Double(textureBase[index]))
            let gain = exp2(delta)
            gains?[index] = Float(gain)
            let at = index * 3
            if let haze, dehaze[index] != 0 {
                let rgb = SIMD3<Double>(Double(image.pixels[at]), Double(image.pixels[at + 1]), Double(image.pixels[at + 2]))
                let slope = Double(haze.a[index])
                let d = slope * exp2(l) + Double(haze.b[index])
                let remove = dehaze[index] > 0
                var result = dehazed(remove ? rgb : rgb * gain, amount: dehaze[index], dark: d, air: haze.air, slope: slope)
                if remove { result *= gain }
                for c in 0..<3 { image.pixels[at + c] = Float(result[c]) }
            } else {
                for c in 0..<3 { image.pixels[at + c] *= Float(gain) }
            }
        }
        return gains
    }

    /// Integral of smoothstep(0, 0.35, x). Paired Lightroom exports show a
    /// dim line loses much less light than a bright one gains. Average the
    /// response along the attempted change, so darkening runs out at black.
    static func sharpeningToe(_ x: Double) -> Double {
        let t = Swift.min(1, Swift.max(0, x / 0.35))
        return 0.35 * t * t * t * (1 - 0.5 * t) + Swift.max(x - 0.35, 0)
    }

    /// Sharpen the difference from a Gaussian blur in encoded luminance. The fitted gain falls
    /// off on strong edges and masking suppresses weaker ones. Local sharpness adds separately
    /// (−1 softens to the blur). Smoothing moves Y toward the guided filter of Y with itself
    /// (radius 3 × `radius` of the long edge, rounded, at least 1; ε = 0.0025), by the smoothing
    /// amount. Sharpening scales linear RGB by the luminance ratio, as measured in paired
    /// Camera Raw exports. Adding the same change to each channel instead creates colour
    /// speckles in saturated shadows. Softening and smoothing can still lift pure black.
    static func detail(_ image: inout ReferenceImage, _ detail: RenderPlan.Detail, weight: (Int) -> [Float]?) {
        let count = image.width * image.height
        let edge = Double(image.longEdge)
        let sharpen = localSum(detail.localSharpen, count: count, weight: weight) { $0 }
        let smooth = localSum(detail.localSmooth, count: count, weight: weight) { $0 }
        let y = channel(image, luminance)
        let response = FittedModel.sharpening(detail, longEdge: edge)
        let encoded = y.map { Float(ColorPipeline.encode(Swift.max(0, Double($0)))) }
        let blurred = blur(encoded, width: image.width, height: image.height, sigma: response.sigma)
        // The same Gaussian neighbourhood gives the local contrast for the edge mask.
        let second = response.threshold > 0
            ? blur(encoded.map { $0 * $0 }, width: image.width, height: image.height, sigma: response.sigma) : []
        var smoothed = y
        if smooth.contains(where: { $0 != 0 }) {
            let (a, b) = guidedCoefficients(y, guide: y, width: image.width, height: image.height, radius: Swift.max(1, Int((3 * detail.radius * edge).rounded())), epsilon: 0.0025)
            smoothed = (0..<count).map { a[$0] * y[$0] + b[$0] }
        }
        for index in 0..<count {
            let amount = sharpen[index]
            let e = Double(encoded[index]), mean = Double(blurred[index])
            let high = e - mean
            var mask = 1.0
            if response.threshold > 0 {
                let variance = Swift.max(0, Double(second[index]) - mean * mean)
                mask = variance / (variance + Swift.max(1e-12, response.threshold * response.threshold))
            }
            let raw = response.gain * mask * high / (1 + response.rolloff * abs(high))
            let end = e + 1.5 * raw
            let native = Swift.min(e, end) < 0.35 ? (sharpeningToe(end) - sharpeningToe(e)) / 1.5 : raw
            let full = native * Swift.min(1, Swift.max(0, (1 - e) / 0.15))
            let delta = raw + response.nativeWeight * (full - raw) + (amount > 0 ? 1.5 * amount : amount) * high
            let change = Float(ColorPipeline.decode(Swift.max(0, e + delta)) - ColorPipeline.decode(e))
            let smoothing = Float(Swift.min(1, smooth[index]))
            for c in 0..<3 {
                let p = image.pixels[index * 3 + c]
                let sharpened = delta * high > 0 ? p * (1 + change / Swift.max(y[index], 1e-6)) : p + change
                image.pixels[index * 3 + c] = sharpened + smoothing * (p + (smoothed[index] - y[index]) - sharpened)
            }
        }
    }

    /// Light before the camera curve uses the preceding adaptive gain at each pixel.
    static func vignette(_ image: inout ReferenceImage, _ vignette: RenderPlan.Vignette, gains: [Float]? = nil) {
        let axes = vignette.light?.axes(width: image.width, height: image.height)
        for y in 0..<image.height {
            for x in 0..<image.width {
                let u = (Double(x) + 0.5) / Double(image.width) - 0.5
                let v = (Double(y) + 0.5) / Double(image.height) - 0.5
                if let axes, let light = vignette.light {
                    let dx = max(0, 1 - (1 - abs(2 * u)) * axes.x)
                    let dy = max(0, 1 - (1 - abs(2 * v)) * axes.y)
                    let d = axes.z * dx * dx + (1 - axes.z) * dy * dy
                    let weight = vignette.byRadius.evaluate(d)
                    let white = light.white * Double(gains?[y * image.width + x] ?? 1)
                    image[x, y] = image[x, y].map { $0 + (white - $0) * weight }
                    continue
                }
                let value = vignette.byRadius.evaluate(hypot(2 * u, 2 * v) / 2.0.squareRoot())
                if vignette.lighten {
                    image[x, y] = image[x, y].map { $0 + (1 - $0) * value }
                } else if value != 0 {
                    let scene = rgbTone(image[x, y], vignette.toScene.evaluate).map { Swift.max(0, $0 * pow(2, value)) }
                    image[x, y] = rgbTone(scene, vignette.toDisplay.evaluate)
                }
            }
        }
    }

    /// Coarse tier: light above the threshold, max(0, Y − threshold) / (1 − threshold), blurred by
    /// σ = `radius` of the coarse long edge and brought back; times the colour and strength (at
    /// most 1), screened on.
    static func halation(_ image: inout ReferenceImage, _ halation: RenderPlan.Halation, coarse: ReferenceImage) {
        let bright = channel(coarse) { Swift.max(0, luminance($0, $1, $2) - halation.threshold) / Swift.max(0.001, 1 - halation.threshold) }
        let glow = upsample(blur(bright, width: coarse.width, height: coarse.height, sigma: halation.radius * Double(coarse.longEdge)),
                            width: coarse.width, height: coarse.height, to: image.width, image.height)
        for index in 0..<(image.width * image.height) {
            for c in 0..<3 {
                let g = Swift.min(1, Double(glow[index]) * halation.color[c] * halation.strength)
                let value = Double(image.pixels[index * 3 + c])
                image.pixels[index * 3 + c] = Float(1 - (1 - value) * (1 - g))
            }
        }
    }

    /// Grain on sRGB-encoded values: a broad luminance envelope with a gentle highlight taper, e the
    /// encoded luminance (clamped to 0…1), noise from `grainNoise` at the pixel's centre with a cell
    /// of `size` of the long edge (at least half a pixel); the result decoded, clamped at 0.
    static func grain(_ image: inout ReferenceImage, _ grain: RenderPlan.Grain) {
        let (strength, cell, roughness) = grain.field(longEdge: Double(image.longEdge))
        for y in 0..<image.height {
            for x in 0..<image.width {
                let p = image[x, y]
                let e = ColorPipeline.encode(Swift.min(1, Swift.max(0, luminance(p[0], p[1], p[2]))))
                // Continue linearly at the ends. A fractional power alone would amplify the
                // last bit of the transfer function into visible grain on a clipped white.
                let w = 4 * e * (1 - e)
                let envelope = (1.10 - 0.20 * e) * w / pow(Swift.max(0.06, w), 0.83)
                let shift = strength * envelope * grainNoise(Double(x) + 0.5, Double(y) + 0.5, cell: cell, roughness: roughness, seed: grain.seed)
                image[x, y] = p.map { ColorPipeline.decode(Swift.max(0, ColorPipeline.encode(Swift.max(0, $0)) + shift)) }
            }
        }
    }

    /// Deterministic grain at pixel position (x, y): value noise on a grid of `cell` pixels (each
    /// node the sum of four `hash` uniforms, centred and scaled to unit spread), interpolated with
    /// smoothstep weights; mixed by `roughness` with the same at half the cell (at least half a
    /// pixel) and the seed xor 0xA5A5A5A5, renormalized by √((1 − r)² + r²).
    public static func grainNoise(_ x: Double, _ y: Double, cell: Double, roughness: Double, seed: UInt32) -> Double {
        func layer(_ cell: Double, _ seed: UInt32) -> Double {
            let gx = x / cell
            let gy = y / cell
            let ix = Int(floor(gx))
            let iy = Int(floor(gy))
            let tx = gx - Double(ix)
            let ty = gy - Double(iy)
            let sx = tx * tx * (3 - 2 * tx)
            let sy = ty * ty * (3 - 2 * ty)
            func node(_ i: Int, _ j: Int) -> Double {
                let ui = UInt32(bitPattern: Int32(truncatingIfNeeded: i))
                let uj = UInt32(bitPattern: Int32(truncatingIfNeeded: j))
                var sum = 0.0
                for k in UInt32(0)..<4 { sum += Double(hash(seed &+ k &* 0x9E37_79B9, ui, uj)) / 4_294_967_295 }
                return (sum - 2) * 3.0.squareRoot()
            }
            let top = node(ix, iy) * (1 - sx) + node(ix + 1, iy) * sx
            let bottom = node(ix, iy + 1) * (1 - sx) + node(ix + 1, iy + 1) * sx
            return top * (1 - sy) + bottom * sy
        }
        let r = Swift.min(1, Swift.max(0, roughness))
        let coarse = layer(cell, seed)
        guard r > 0 else { return coarse }
        let fine = layer(Swift.max(0.5, cell / 2), seed ^ 0xA5A5_A5A5)
        return ((1 - r) * coarse + r * fine) / ((1 - r) * (1 - r) + r * r).squareRoot()
    }

    /// A 32-bit integer hash (lowbias32 on a mix of the three values).
    public static func hash(_ seed: UInt32, _ x: UInt32, _ y: UInt32) -> UInt32 {
        var h = seed ^ (x &* 0x8DA6_B343) ^ (y &* 0xD816_3841)
        h ^= h >> 16
        h = h &* 0x7FEB_352D
        h ^= h >> 15
        h = h &* 0x846C_A68B
        h ^= h >> 16
        return h
    }

    // MARK: Output

    /// Paired Lightroom exports in ProPhoto, Display P3 and sRGB show that an out-of-range
    /// channel clips independently. Keep the other two intact, particularly around bright lights.
    public static func output(_ image: ReferenceImage, space: RenderPlan.Output.Space) -> ReferenceImage {
        let matrix = RenderPlan.Output.matrix(space)
        var out = image
        for y in 0..<image.height {
            for x in 0..<image.width {
                let c = ProfileTables.times(matrix, image[x, y])
                out[x, y] = c.map { ColorPipeline.encode(Swift.min(1, Swift.max(0, $0))) }
            }
        }
        return out
    }

    /// Display-light ProPhoto to encoded Display P3, clamped: how ranges are measured.
    static func toDisplayP3(_ image: ReferenceImage) -> ReferenceImage {
        output(image, space: .displayP3)
    }
}

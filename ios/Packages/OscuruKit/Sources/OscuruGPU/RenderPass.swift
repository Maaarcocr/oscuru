import Foundation
import OscuruCore

/// One render of a plan at one frame size: the plan written for the graphics processor, uploaded,
/// and the work it records for a region of the frame.
///
/// A region is rendered from the developed image's pixels its footprint covers. Each spatial
/// stage on the detail tier needs its input a little beyond what it writes (its reach), so each
/// segment of a run works on the region grown by the reach of the spatial stages after it; masks
/// cover the widest of those, as local adjustments there feed what follows. Fields from the coarse
/// tier come whole, from a first pass, and are read at frame positions.
final class RenderPass {
    let renderer: Renderer
    var gpu: GPU { renderer.gpu }
    let plan: RenderPlan
    let source: SceneSource
    let frame: (width: Int, height: Int)
    let output: Renderer.Output
    let geometryStage: RenderPlan.Geometry
    /// The developed image is averaged in blocks of k × k before it is resampled: the block image.
    let k: Int
    let sampling: ReferenceRenderer.PreviewSampling?
    /// The plan's stage 1, told whether the development is shown at about half size
    /// (`RenderPlan.RawDevelopment.shownAtHalfSize`).
    let raw: RenderPlan.RawDevelopment
    let blocks: PixelRect
    let geometry: UInt32
    let main: RenderRun
    let current: RenderRun?
    let original: RenderRun?
    let masks: [MaskEntry]
    /// Per layer of the masks texture, the word offset of its masks' offsets.
    let layers: [UInt32]
    let matteTable: UInt32
    /// The frame areas' masks: [count, mask…], or `RenderProgram.none` when the plan has none.
    let areaList: UInt32
    /// What the picture's levels are measured through (`pictureLevels`): exposure's global gain,
    /// the base curve's table and the fitted model's offset, and whether raised Whites needs the
    /// frame's white; nil when no tone curve has Whites, Blacks or Contrast or raised Whites.
    let levelsMeasure: (gain: Double, rendered: UInt32, curve: UInt32, model: UInt32, white: Bool)?
    let data: Buffer
    let mattes: Buffer
    /// The textures this render needs only for a while, shared with the frame's other pass.
    let transients: Transients
    /// Whether the coarse-tier fields it works out are kept for the frame's regions (a first pass):
    /// otherwise each is given back once the segment that reads it is recorded.
    let keepsFields: Bool

    private let cacheLock = NSLock()
    /// What the masks take from the coarse tier, the same for every region: the masks worked out
    /// there and the luminance ranks, with the measured coarse pictures they came from.
    private var coarseCache: CoarseMeasures?
    /// The picture's levels (`pictureLevels`), the same for every region.
    private var levelsCache: Texture?

    struct CoarseMeasures {
        /// The masks that grow, shrink or snap to edges, one layer each.
        var masks: Texture?
        /// The measured pictures' luminance ranks (`ranks.wgsl`), "current" in row 0, "original" in row 1.
        var ranks: Texture?
        var current: Texture?
        var original: Texture?
    }

    /// What it keeps for every region (`coarseCache`), to give back once the frame is done: what
    /// it worked out (`workedOut`), then the measured pictures that came from.
    var keptTextures: [Texture?] {
        cacheLock.withLock { [coarseCache?.masks, coarseCache?.ranks, levelsCache, coarseCache?.current, coarseCache?.original] }
    }

    /// What it worked out on the coarse tier from the measured pictures, which a first pass hands
    /// on in its record instead.
    var workedOut: [Texture?] {
        cacheLock.withLock { [coarseCache?.masks, coarseCache?.ranks, levelsCache] }
    }

    struct MaskEntry {
        let offset: UInt32
        let mask: Mask
        /// Its layer among the masks worked out on the coarse tier, or nil.
        let coarseLayer: Int?
    }

    /// A spatial stage's fields from the coarse tier, by the stage's index in its run.
    enum StageFields {
        case adaptiveTone(base: Texture?, clarity: Texture?, veil: Texture?, middles: Texture?)
        case halation(glow: Texture)

        var textures: [Texture] {
            switch self {
            case .adaptiveTone(let base, let clarity, let veil, let middles): return [base, clarity, veil, middles].compactMap { $0 }
            case .halation(let glow): return [glow]
            }
        }
    }

    /// The coarse-tier fields a pass worked out (or was given), for each run, and the measured
    /// pictures on the coarse tier: what a first pass hands to the frame's own pass.
    struct CoarseRecord {
        var main: [Int: StageFields] = [:]
        var current: [Int: StageFields] = [:]
        var original: [Int: StageFields] = [:]
        var currentMeasured: Texture?
        var originalMeasured: Texture?
        /// The framed picture on the coarse tier, which the tone levels are measured on.
        var framed: Texture?

        /// Every texture it holds.
        var textures: [Texture] {
            [main, current, original].flatMap { $0.values.flatMap(\.textures) } + [currentMeasured, originalMeasured, framed].compactMap { $0 }
        }
    }

    /// The developed image's block region in a texture.
    typealias Developed = (texture: Texture, region: PixelRect)

    var bounds: PixelRect { PixelRect(x: 0, y: 0, width: frame.width, height: frame.height) }
    var longEdge: Double { Double(Swift.max(frame.width, frame.height)) }

    init(
        renderer: Renderer, plan: RenderPlan, source: SceneSource, width: Int, height: Int, mattes given: MaskMattes, output: Renderer.Output,
        transients: Transients, keepsFields: Bool = false, developingAs framePass: RenderPass? = nil
    ) throws {
        self.renderer = renderer
        self.transients = transients
        self.keepsFields = keepsFields
        self.plan = plan
        self.source = source
        self.output = output
        frame = (width, height)
        geometryStage = plan.geometryStage ?? RenderPlan.Geometry(outputAspect: Double(width) / Double(height), homography: [1, 0, 0, 0, 1, 0, 0, 0, 1])
        k = ReferenceRenderer.blockSize(geometryStage, sourceWidth: source.width, sourceHeight: source.height, width: width, height: height)
        var raw = plan.raw
        raw.shownAtHalfSize = k == 1
            && ReferenceRenderer.span(geometryStage, sourceWidth: source.width, sourceHeight: source.height, width: width, height: height)
                >= RenderPlan.RawDevelopment.halfSizeSpan
        // A first pass at the frame's own scale reads the frame's development, so the photo is
        // developed once for both (a whole photo saved: not again with a half-size reduction).
        if let framePass, framePass.k == k { raw = framePass.raw }
        self.raw = raw
        blocks = PixelRect(x: 0, y: 0, width: (source.width + k - 1) / k, height: (source.height + k - 1) / k)
        sampling = keepsFields ? nil : ReferenceRenderer.PreviewSampling(
            plan, geometry: geometryStage, sourceWidth: source.width, sourceHeight: source.height, width: width, height: height, k: k)
        var program = RenderProgram()
        geometry = program.geometry(geometryStage, sourceWidth: source.width, sourceHeight: source.height, k: k)
        if let sampling { program.floats([sampling.radius.x, sampling.radius.y, sampling.knee]) }

        // The platform's mattes, each uploaded once.
        var matteList: [Matte] = []
        func index(of matte: Matte?) -> UInt32 {
            guard let matte else { return RenderProgram.none }
            if let found = matteList.firstIndex(where: { $0 === matte }) { return UInt32(found) }
            matteList.append(matte)
            return UInt32(matteList.count - 1)
        }
        let depth = index(of: given.depth)
        let sensor = RenderProgram.Sensor(geometry: geometry, orientation: plan.orientation, developedWidth: source.width, developedHeight: source.height)
        var entries: [MaskEntry] = []
        var coarseLayers = 0
        for maskPlan in plan.masks {
            let mask = maskPlan.mask
            var layer: Int?
            if mask.grow != 0 || mask.refine > 0 {
                layer = coarseLayers
                coarseLayers += 1
            }
            // A subject, people, object or sky matte that found nothing is as none (its area is empty).
            let at = program.mask(mask, coarseLayer: layer, depth: depth, sensor: sensor) { area in index(of: given.matte(area).flatMap { $0.found ? $0 : nil }) }
            entries.append(MaskEntry(offset: at, mask: mask, coarseLayer: layer))
        }
        masks = entries
        layers = stride(from: 0, to: entries.count, by: 4).map { first in
            let at = program.offset
            for entry in entries[first..<Swift.min(first + 4, entries.count)] { program.uint(entry.offset) }
            return at
        }
        guard plan.areas.allSatisfy({ (0..<plan.masks.count).contains($0.mask) }) else {
            throw GPUError.invalid("a frame area's mask is not among the plan's \(plan.masks.count) masks")
        }
        if plan.areas.isEmpty {
            areaList = RenderProgram.none
        } else {
            areaList = program.offset
            program.uint(plan.areas.count)
            for area in plan.areas { program.uint(area.mask) }
        }
        matteTable = program.offset
        var matteStart = 0
        for matte in matteList {
            program.uint(matteStart)
            program.uint(matte.width)
            program.uint(matte.height)
            matteStart += matte.values.count
        }

        let ending: RenderRun.Ending
        switch output {
        case .linear: ending = .linear
        case .encoded: ending = .output(plan.output.space)
        }
        main = program.run(plan.stages, frame: frame, locals: true, masks: plan.masks.count, ending: ending)
        func measures(_ mask: Mask) -> Bool { mask.luminance != nil || mask.color != nil || mask.refine > 0 }
        current = plan.masks.contains { measures($0.mask) && $0.mask.measure != "original" }
            ? program.run(ReferenceRenderer.measurementStages(plan, original: false), frame: frame, locals: false, masks: 0, ending: .output(.displayP3)) : nil
        original = plan.masks.contains { measures($0.mask) && $0.mask.measure == "original" }
            ? program.run(ReferenceRenderer.measurementStages(plan, original: true), frame: frame, locals: false, masks: 0, ending: .output(.displayP3)) : nil

        // ReferenceRenderer.pictureLevels measures through the "original" measurement's stages.
        var gain = 1.0
        var rendered = RenderProgram.none
        var baseCurve: RenderPlan.Table?
        for stage in ReferenceRenderer.measurementStages(plan, original: true) {
            switch stage {
            case .exposure(let exposure):
                gain *= exposure.gain
                rendered = program.rendered(exposure.rendered)
            case .toneCurve(let tone): baseCurve = tone.curve
            default: break
            }
        }
        if let baseCurve, plan.stages.contains(where: { if case .toneCurve(let tone) = $0 { tone.measuresLevels } else { false } }) {
            let white = plan.stages.contains { if case .toneCurve(let tone) = $0 { (tone.scene?.whiteBlend ?? 0) > 0 } else { false } }
            levelsMeasure = (gain, rendered, program.table(baseCurve), program.levelsModel(), white)
        } else {
            levelsMeasure = nil
        }

        let gpu = renderer.gpu
        let data = try gpu.buffer(bytes: program.words.count * 4, label: "plan")
        try program.words.withUnsafeBytes { try gpu.write($0, to: data) }
        self.data = data
        mattes = matteList.isEmpty ? renderer.noData : try renderer.uploadedMattes.buffer(for: matteList, gpu: gpu)
    }

    // MARK: Regions

    /// Where each piece of work on a region of the frame happens.
    struct Layout {
        /// Each segment's region, for the main run and the measurements (the last segment's is
        /// what the run leaves).
        var main: [PixelRect] = []
        var current: [PixelRect] = []
        var original: [PixelRect] = []
        /// Where the masks are worked out.
        var masks: PixelRect
        /// The frame's pixels the first segments resample from the block image (`footprint`).
        var fetched: PixelRect
    }

    /// The layout for rendering `region`.
    func layout(_ region: PixelRect) -> Layout {
        let main = segmentRegions(self.main, final: region)
        return measurementLayout(masks: main[0], main: main)
    }

    /// The layout for working out the masks over `region` (and the main run's `main` regions).
    func measurementLayout(masks region: PixelRect, main: [PixelRect] = []) -> Layout {
        let current = self.current.map { segmentRegions($0, final: region) } ?? []
        let original = self.original.map { segmentRegions($0, final: region) } ?? []
        var fetched = main.first ?? region
        if let first = current.first { fetched = fetched.union(first) }
        if let first = original.first { fetched = fetched.union(first) }
        return Layout(main: main, current: current, original: original, masks: region, fetched: fetched)
    }

    /// Each segment's region for a run that leaves `final`: wider, going back, by the reach of
    /// each spatial stage, within the frame.
    func segmentRegions(_ run: RenderRun, final: PixelRect) -> [PixelRect] {
        var regions = Array(repeating: final, count: run.segments.count)
        var margin = 0
        for index in stride(from: run.segments.count - 1, to: 0, by: -1) {
            if let spatial = run.segments[index].spatial { margin += reach(spatial) }
            regions[index - 1] = final.expanded(by: margin).intersection(bounds)
        }
        return regions
    }

    /// How far beyond a pixel a spatial stage reads its input on the detail tier.
    func reach(_ spatial: RenderRun.Spatial) -> Int {
        switch spatial {
        case .adaptiveTone(_, let tone, let fields):
            return fields.contains(.texture) ? Self.blurReach(tone.textureRadius * longEdge) : 0
        case .detail(let detail, let smoothing):
            // The guided filter's two box means each reach its radius.
            let sigma = FittedModel.sharpening(detail, longEdge: longEdge).sigma
            return Swift.max(Self.blurReach(sigma), smoothing ? 2 * guidedRadius(detail) : 0)
        case .halation:
            return 0
        }
    }

    static func blurReach(_ sigma: Double) -> Int { sigma >= 0.25 ? Swift.max(1, Int((3 * sigma).rounded(.up))) : 0 }

    func guidedRadius(_ detail: RenderPlan.Detail) -> Int { Swift.max(1, Int((3 * detail.radius * longEdge).rounded())) }

    /// `ReferenceRenderer.place` without the vignetting's gain, the geometry's numbers taken out
    /// once: the footprint places thousands of points, and the reference's own way of doing it
    /// builds arrays on every one.
    func placement() -> (Double, Double) -> (Double, Double) {
        let g = geometryStage
        let h = g.homography
        let (h0, h1, h2, h3, h4, h5, h6, h7, h8) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8])
        let width = Double(source.width)
        let height = Double(source.height)
        let (c0, c1) = (g.centre[0], g.centre[1])
        let corner = hypot(width / 2, height / 2)
        let corner2 = corner * corner
        let d = g.distortion
        let distorts = d != [1, 0, 0, 0]
        let (d0, d1, d2, d3) = (d[0], d[1], d[2], d[3])
        let lens: (cx: Double, cy: Double, m: Double, k: (Double, Double, Double, Double), t: (Double, Double))? = g.lens.map { lens in
            let cx = lens.centre[0] * width
            let cy = lens.centre[1] * height
            let m = [hypot(cx, cy), hypot(width - cx, cy), hypot(cx, height - cy), hypot(width - cx, height - cy)].max()!
            return (cx, cy, m, (lens.radial[0], lens.radial[1], lens.radial[2], lens.radial[3]), (lens.tangential[0], lens.tangential[1]))
        }
        return { u, v in
            let w = h6 * u + h7 * v + h8
            guard w > 1e-6 else { return (-1, -1) }
            var x = (h0 * u + h1 * v + h2) / w
            var y = (h3 * u + h4 * v + h5) / w
            guard (-1...2).contains(x), (-1...2).contains(y) else { return (x, y) }
            if distorts {
                let dx = (x - c0) * width
                let dy = (y - c1) * height
                let r2 = min(1, (dx * dx + dy * dy) / corner2)
                let factor = d0 + d1 * r2 + d2 * r2 * r2 + d3 * r2 * r2 * r2
                x = c0 + (x - c0) * factor
                y = c1 + (y - c1) * factor
            }
            if let lens {
                let xn = (x * width - lens.cx) / lens.m
                let yn = (y * height - lens.cy) / lens.m
                let r2 = xn * xn + yn * yn
                let radial = lens.k.0 + lens.k.1 * r2 + lens.k.2 * r2 * r2 + lens.k.3 * r2 * r2 * r2
                let xs = xn * radial + 2 * lens.t.0 * xn * yn + lens.t.1 * (r2 + 2 * xn * xn)
                let ys = yn * radial + 2 * lens.t.1 * xn * yn + lens.t.0 * (r2 + 2 * yn * yn)
                x = (lens.cx + xs * lens.m) / width
                y = (lens.cy + ys * lens.m) / height
            }
            return (x, y)
        }
    }

    /// The block image's pixels resampling `region` of the frame reads: where its pixels' centres
    /// land, with Catmull-Rom's reach. The mapping is continuous, so the box of where the region's
    /// border lands holds the rest; a grid inside catches folds of extreme distortion.
    func footprint(_ region: PixelRect) -> PixelRect {
        var low = (x: Double.infinity, y: Double.infinity)
        var high = (x: -Double.infinity, y: -Double.infinity)
        let scale = (x: Double(source.width) / Double(k), y: Double(source.height) / Double(k))
        let place = placement()
        func visit(_ x: Int, _ y: Int) {
            let (sx, sy) = place((Double(x) + 0.5) / Double(frame.width), (Double(y) + 0.5) / Double(frame.height))
            // As render.wgsl's `resample`: block coordinates, held near the image.
            let bx = Swift.min(Swift.max(sx * scale.x - 0.5, -4), Double(blocks.width + 3))
            let by = Swift.min(Swift.max(sy * scale.y - 0.5, -4), Double(blocks.height + 3))
            guard bx.isFinite, by.isFinite else {
                low = (-.infinity, -.infinity)
                high = (.infinity, .infinity)
                return
            }
            low = (Swift.min(low.x, bx), Swift.min(low.y, by))
            high = (Swift.max(high.x, bx), Swift.max(high.y, by))
        }
        for x in region.x..<region.maxX {
            visit(x, region.y)
            visit(x, region.maxY - 1)
        }
        for y in region.y..<region.maxY {
            visit(region.x, y)
            visit(region.maxX - 1, y)
        }
        for y in stride(from: region.y, to: region.maxY, by: 32) {
            for x in stride(from: region.x, to: region.maxX, by: 32) { visit(x, y) }
        }
        guard low.x.isFinite, low.y.isFinite, high.x.isFinite, high.y.isFinite else { return blocks }
        // Taps run from one before the sample's cell to two after; one more for rounding.
        // A tile beyond one edge can still need the whole strip along the other axis.
        func bound(_ i: Int, _ count: Int) -> Int { Swift.min(Swift.max(i, 0), count - 1) }
        let x0 = bound(Int(floor(low.x)) - 2, blocks.width)
        let y0 = bound(Int(floor(low.y)) - 2, blocks.height)
        let x1 = bound(Int(floor(high.x)) + 3, blocks.width)
        let y1 = bound(Int(floor(high.y)) + 3, blocks.height)
        return PixelRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    // MARK: Running

    /// What a region's render leaves: the picture, the coarse-tier fields it used, and every mask
    /// over `masks.region` of the frame (four to a layer; a placeholder when the plan has none).
    struct Result {
        let picture: Texture
        let record: CoarseRecord
        let masks: (texture: Texture, region: PixelRect)
    }

    /// Records the render of `region` of the frame. Without `coarse` (from a first pass), the region
    /// must be the whole frame, whose own pictures give the coarse tier.
    func execute(region: PixelRect, coarse: CoarseRecord?, commands: inout Commands) throws -> Result {
        guard coarse != nil || region == bounds else { throw GPUError.invalid("a part of a frame needs its coarse tier from a first pass") }
        let layout = self.layout(region)
        var record = CoarseRecord()
        let developed = try develop(layout.fetched, commands: &commands)
        let areas = try developAreas(developed.region, commands: &commands)
        let framed = try sharedFramed(layout, coarse: coarse, levels: true, developed: developed, commands: &commands)
        try pictureLevels(region, developed: developed, framed: framed, coarse: coarse, record: &record, commands: &commands)
        let maskTexture = try maskWeights(layout, developed: developed, framed: framed, coarse: coarse, record: &record, commands: &commands)
        let final: PixelFormat
        switch output {
        case .linear: final = .rgba32Float
        case .encoded(let format): final = format
        }
        // A first pass is run for its fields alone: its picture is never drawn.
        let image = try run(
            main, regions: layout.main, developed: developed, framed: areas == nil ? framed : nil, areas: areas, masks: (maskTexture, layout.masks),
            coarse: coarse?.main, record: &record.main, final: final, picture: !keepsFields, commands: &commands)
        transients.release(developed.texture, areas, framed?.texture)
        return Result(picture: image, record: record, masks: (maskTexture, layout.masks))
    }

    /// The masks over `region` alone.
    func masks(_ region: PixelRect, coarse: CoarseRecord?, commands: inout Commands) throws -> Texture {
        let layout = measurementLayout(masks: region)
        var record = CoarseRecord()
        let developed = try develop(layout.fetched, commands: &commands)
        let framed = try sharedFramed(layout, coarse: coarse, levels: current != nil, developed: developed, commands: &commands)
        if current != nil { try pictureLevels(region, developed: developed, framed: framed, coarse: coarse, record: &record, commands: &commands) }
        let weights = try maskWeights(layout, developed: developed, framed: framed, coarse: coarse, record: &record, commands: &commands)
        transients.release(developed.texture, framed?.texture)
        return weights
    }

    /// Every mask over the layout's mask region, four to a layer (mask m in layer m / 4, channel
    /// m % 4); a placeholder when the plan has none.
    func maskWeights(
        _ layout: Layout, developed: Developed, framed: (texture: Texture, region: PixelRect)?, coarse: CoarseRecord?, record: inout CoarseRecord,
        commands: inout Commands
    ) throws -> Texture {
        guard !masks.isEmpty else { return renderer.noMasks }
        let none = (renderer.noMasks, PixelRect(x: 0, y: 0, width: 1, height: 1))
        let currentMeasured = try current.map {
            try run(
                $0, regions: layout.current, developed: developed, framed: framed, masks: none, coarse: coarse?.current, record: &record.current,
                final: .rgba32Float, commands: &commands)
        }
        let originalMeasured = try original.map {
            try run(
                $0, regions: layout.original, developed: developed, framed: framed, masks: none, coarse: coarse?.original, record: &record.original,
                final: .rgba32Float, commands: &commands)
        }
        let measures = try coarseMeasures(current: currentMeasured, original: originalMeasured, coarse: coarse, record: &record, commands: &commands)
        let composed = try compose(layout.masks, current: currentMeasured, original: originalMeasured, coarse: measures, commands: &commands)
        // A measured picture already at proxy size can be the cached picture itself.
        // The pass gives those back with keptTextures after the last region.
        if currentMeasured !== measures?.current { transients.release(currentMeasured) }
        if originalMeasured !== measures?.original { transients.release(originalMeasured) }
        return composed
    }

    /// The block image's pixels that resampling `fetched` of the frame reads: the source's whole
    /// development read in place where it keeps one (unless frame areas are laid in, which are
    /// developed over the same region), otherwise their `footprint` developed into a texture of its
    /// own (a source may upload into it, ahead of the recorded work).
    func develop(_ fetched: PixelRect, commands: inout Commands) throws -> Developed {
        if plan.areas.isEmpty, let whole = try source.whole(scale: 1 / Double(k), settings: raw, gpu: gpu, commands: &commands) {
            guard whole.width == blocks.width, whole.height == blocks.height else {
                throw GPUError.invalid("a development of \(whole.width) × \(whole.height), not \(blocks.width) × \(blocks.height)")
            }
            return (whole, blocks)
        }
        let region = footprint(fetched)
        let texture = try transients.fresh(width: region.width, height: region.height, format: .rgba16Float, label: "developed")
        try source.develop(region, scale: 1 / Double(k), settings: raw, gpu: gpu, into: texture, at: (0, 0), commands: &commands)
        return (texture, region)
    }

    /// Each frame area's developed image over the same `region` of the block image, one to a layer:
    /// developed like the photo, from the area's own merge of the frames. Nil when the plan has none.
    func developAreas(_ region: PixelRect, commands: inout Commands) throws -> Texture? {
        guard !plan.areas.isEmpty else { return nil }
        let array = try transients.textureArray(
            width: region.width, height: region.height, layers: plan.areas.count, format: .rgba16Float, label: "frame areas")
        for (layer, area) in plan.areas.enumerated() {
            var settings = raw
            settings.frames = FrameMerge(way: area.way)
            let texture = try transients.fresh(width: region.width, height: region.height, format: .rgba16Float, label: "frame area")
            try source.develop(region, scale: 1 / Double(k), settings: settings, gpu: gpu, into: texture, at: (0, 0), commands: &commands)
            commands.copy(texture, to: array, layer: layer)
            transients.release(texture)
        }
        return array
    }

    /// Records a run's segments over their regions: each spatial stage's fields, then the fused
    /// kernel. The first reads the framed picture from `framed` (the caller's, holding its region)
    /// when given, else resamples the developed image itself. With `areas` (the main run's), the
    /// frame areas are laid over the resampled picture. Without `picture`, the last segment works
    /// out its fields alone, and the picture returned is the one before it.
    func run(
        _ run: RenderRun, regions: [PixelRect], developed: Developed, framed: (texture: Texture, region: PixelRect)? = nil, areas: Texture? = nil,
        masks: (texture: Texture, region: PixelRect), coarse: [Int: StageFields]?, record: inout [Int: StageFields], final: PixelFormat,
        picture: Bool = true, commands: inout Commands
    ) throws -> Texture {
        precondition(framed == nil || areas == nil, "frame areas are laid over the picture as it is resampled")
        var input = framed
        let levels = cacheLock.withLock { levelsCache }
        for (index, segment) in run.segments.enumerated() {
            let region = regions[index]
            // Whether this segment's kernel runs.
            let drawn = picture || index < run.segments.count - 1
            let nothing = renderer.nothing
            var (coarse0, coarse1, coarse2, fine0, fine1) = (nothing, nothing, nothing, nothing, nothing)
            // What this segment's kernel is the last to read, given back once it is recorded.
            var spent: [Texture] = []
            if let spatial = segment.spatial {
                guard let input else { throw GPUError.invalid("a spatial stage without a picture before it") }
                func wholeInput() throws -> Texture {
                    guard input.region == bounds else { throw GPUError.invalid("a part of a frame needs its coarse tier from a first pass") }
                    return input.texture
                }
                switch spatial {
                case .adaptiveTone(let stage, let tone, let needs):
                    if needs.needsProxy {
                        let fields: StageFields
                        if let given = coarse?[stage] {
                            fields = given
                        } else {
                            let proxy = try proxy(try wholeInput(), commands: &commands)
                            fields = try adaptiveToneFields(proxy, tone, needs: needs, commands: &commands)
                            if proxy !== input.texture { transients.release(proxy) }
                            if keepsFields { record[stage] = fields } else { spent += fields.textures }
                        }
                        guard case .adaptiveTone(let base, let blurred, let veil, let middles) = fields else { throw GPUError.invalid("the adaptive tone's fields are missing") }
                        coarse0 = base ?? nothing
                        coarse1 = blurred ?? nothing
                        coarse2 = veil ?? nothing
                        fine1 = middles ?? nothing
                    }
                    if needs.contains(.texture), drawn {
                        fine0 = try blur(input.texture, sigma: tone.textureRadius * longEdge, format: .r32Float, field: .logLuminance, commands: &commands)
                        spent.append(fine0)
                    }
                case .detail(let detail, let smoothing):
                    guard drawn else { break }
                    let response = FittedModel.sharpening(detail, longEdge: longEdge)
                    let format: PixelFormat = response.threshold > 0 ? .rg32Float : .r32Float
                    fine0 = try blur(input.texture, sigma: response.sigma, format: format, field: .encodedLuminance, commands: &commands)
                    spent.append(fine0)
                    if smoothing {
                        fine1 = try guided(
                            input.texture, valuesField: .luminance, guide: input.texture, guideField: .luminance, radius: guidedRadius(detail), epsilon: 0.0025,
                            sliding: false, commands: &commands)
                        spent.append(fine1)
                    }
                case .halation(let stage, let halation):
                    let glow: Texture
                    if case .halation(let given)? = coarse?[stage] {
                        glow = given
                    } else {
                        let proxy = try self.proxy(try wholeInput(), commands: &commands)
                        glow = try blur(
                            proxy, sigma: halation.radius * Double(Swift.max(proxy.width, proxy.height)), format: .r32Float, field: .bright,
                            threshold: halation.threshold, commands: &commands)
                        if proxy !== input.texture { transients.release(proxy) }
                        if keepsFields { record[stage] = .halation(glow: glow) } else { spent.append(glow) }
                    }
                    coarse0 = glow
                }
            }
            guard drawn else {
                transients.release(spent)
                break
            }
            let last = index == run.segments.count - 1
            // Full floats between segments: the reference keeps floats, and half floats near a
            // hard edge, dehazed and then put through a log curve, land well off it.
            let out = try transients.texture(width: region.width, height: region.height, format: last ? final : .rgba32Float, label: "picture")
            var params = Params()
            params.rect(out.bounds)
            params.ivec2(region.x, region.y)
            params.ivec2(frame.width, frame.height)
            params.ivec2(developed.region.x, developed.region.y)
            params.ivec2(input?.region.x ?? 0, input?.region.y ?? 0)
            params.ivec2(masks.region.x, masks.region.y)
            params.uint(Int(segment.opStart))
            params.uint(segment.opCount)
            // Only a transient before an adaptive stage uses its fourth channel for meter light.
            var fetch = input == nil ? 1 : 0
            if let sampling, index == 0 {
                if input == nil { fetch = 2 }
                if sampling.meter, run.segments.count > 1, case .adaptiveTone = run.segments[1].spatial {
                    fetch = input == nil ? 3 : 5
                }
            }
            params.uint(fetch)
            params.uint(Int(geometry))
            let laid = input == nil ? areas : nil
            params.uint(Int(laid != nil ? areaList : RenderProgram.none))
            commands.dispatch(
                try renderer.kernel("render", "run", format: out.format), over: out.bounds,
                [
                    .params(params), .buffer(data), .texture(input?.texture ?? developed.texture), .texture(masks.texture), .texture(coarse0),
                    .texture(coarse1), .texture(coarse2), .texture(fine0), .texture(fine1), .storage(out), .texture(laid ?? renderer.noMasks),
                    .texture(levels ?? nothing),
                ])
            // The picture this segment read, unless it is the caller's (the development or the
            // framed picture).
            if let before = input, before.texture !== framed?.texture { spent.append(before.texture) }
            transients.release(spent)
            input = (out, region)
        }
        if !picture { return input?.texture ?? framed?.texture ?? developed.texture }
        guard let input else { throw GPUError.invalid("a run without segments") }
        return input.texture
    }

    /// Evaluate only two frequencies at a time. The frame keeps just the
    /// packed field, so the pyramid is shared across all export tiles.
    private func clarityField(_ source: Texture, blur: Texture?, frame: Bool, commands: inout Commands) throws -> Texture {
        enum Step: Int { case guide, phase, reduce, accumulate, expand, pack, lift, frame, difference }
        let kernel = try renderer.kernel("clarity", "clarity")
        func apply(_ step: Step, _ image: Texture, low: Texture? = nil, guide: Texture? = nil,
                   previous: Texture? = nil, level: Int = 0, first: Int = 0, fractions: [Float] = []) throws -> Texture {
            let w = step == .reduce ? (image.width + 1) / 2 : image.width
            let h = step == .reduce ? (image.height + 1) / 2 : image.height
            let out = try transients.texture(width: w, height: h, format: .rgba32Float, label: "clarity")
            var params = Params()
            params.int(step.rawValue)
            params.int(level)
            params.int(first)
            params.int(step == .pack && previous != nil ? 1 : 0)
            if step == .frame {
                for f in fractions { params.float(Double(f)) }
                params.float(0.0)
            } else {
                for i in first...first + 1 { params.float(Clarity.frequency(i)) }
                for i in first...first + 1 { params.float(Clarity.coefficient(Clarity.frequency(i))) }
            }
            commands.dispatch(kernel, over: out.bounds, [
                .params(params), .texture(image), .texture(low ?? image), .texture(guide ?? image),
                .texture(previous ?? image), .storage(out),
            ])
            return out
        }

        let count = Clarity.levels(source.width, source.height)
        // Clarity.analyse: with the frame response, two more levels.
        let total = frame ? count + 2 : count
        var guide = [try apply(.guide, source)]
        for level in 0..<total { guide.append(try apply(.reduce, guide[level])) }
        var bands = [Texture]()
        for first in stride(from: 1, through: Clarity.harmonics, by: 2) {
            var signal = try apply(.phase, guide[0], first: first)
            for level in 0..<total {
                let next = try apply(.reduce, signal)
                let prior = first == 1 ? guide[level + 1] : bands[level]
                let detail = try apply(.accumulate, signal, low: next, guide: guide[level],
                                       previous: prior, level: level, first: first)
                if first == 1 {
                    bands.append(detail)
                } else {
                    transients.release(prior)
                    bands[level] = detail
                }
                transients.release(signal)
                signal = next
            }
            transients.release(signal)
        }
        var response: Texture?
        if frame {
            // Expanded from `level` to the full size, each level's band taken as zero.
            func lifted(_ texture: Texture, from level: Int) throws -> Texture {
                var result = texture
                for target in stride(from: level - 1, through: 0, by: -1) {
                    let next = try apply(.lift, guide[target], low: result)
                    if result !== texture { transients.release(result) }
                    result = next
                }
                return result
            }
            let top = bands.removeLast(), next = bands.removeLast()
            let pair = try apply(.expand, next, low: top)
            transients.release([top, next])
            let extra = try lifted(pair, from: count)
            transients.release(pair)
            let fine = try lifted(guide[2], from: 2), broad = try lifted(guide[count + 2], from: count + 2)
            let ordinary = try apply(.difference, fine, low: broad)
            transients.release([fine, broad])
            // The frame's 1st, 50th and 99th percentiles (Clarity.percentiles) with levels_rank.
            let values = guide[Clarity.statisticLevel(source.width, source.height)]
            let n = values.width * values.height
            var wanted: [Int] = []
            var fractions: [Float] = []
            for q in [0.01, 0.5, 0.99] {
                let r = q * Double(n - 1)
                let i = Int(r.rounded(.down))
                wanted += [i, Swift.min(i + 1, n - 1)]
                fractions.append(Float(r - Double(i)))
            }
            let kept = try transients.texture(width: 6, height: 1, format: .r32Float, label: "clarity percentiles")
            var rank = Params()
            rank.int(values.width)
            rank.int(n)
            rank.ivec4(wanted[0], wanted[1], wanted[2], wanted[3])
            rank.ivec4(wanted[4], wanted[5], -1, -1)
            commands.dispatch(try renderer.kernel("levels_rank", "levels_rank"), width: n, [.params(rank), .texture(values), .storage(kept)])
            response = try apply(.frame, extra, low: ordinary, previous: kept, fractions: fractions)
            transients.release([extra, ordinary, kept])
        }
        let light = guide.removeFirst()
        transients.release(guide)
        var result = bands.removeLast()
        while let band = bands.popLast() {
            let combined = try apply(.expand, band, low: result)
            transients.release([result, band])
            result = combined
        }
        let packed = try apply(.pack, result, low: light, guide: blur, previous: response)
        transients.release([result, light])
        if let blur { transients.release(blur) }
        if let response { transients.release(response) }
        return packed
    }

    /// The adaptive tone's coarse-tier fields: the guided filter's A and B of log luminance with
    /// itself, contrast fields for clarity and the guided dark channel for dehaze.
    func adaptiveToneFields(_ proxy: Texture, _ tone: RenderPlan.AdaptiveTone, needs: RenderRun.ToneFields, commands: inout Commands) throws -> StageFields {
        let edge = Double(Swift.max(proxy.width, proxy.height))
        let base = needs.needsBase ? try guided(
            proxy, valuesField: .logLuminance, guide: proxy, guideField: .logLuminance, radius: Swift.max(1, Int((tone.baseRadius * edge).rounded())),
            epsilon: 0.25, commands: &commands) : nil
        let soften = needs.contains(.soften) ? try blur(
            proxy, sigma: tone.clarityRadius * edge, format: .r32Float, field: .logLuminance, commands: &commands) : nil
        let contrast = needs.contains(.clarity) ? try clarityField(proxy, blur: soften, frame: needs.contains(.clarityFrame), commands: &commands) : soften
        var middles = needs.needsMiddles ? try adaptiveMiddles(proxy, tone: tone, commands: &commands) : nil
        var veil: Texture?
        if needs.contains(.dehaze) {
            (veil, middles) = try atmosphere(proxy, tone: tone, middles: middles, commands: &commands)
        }
        if let source = middles, let response = ShadowResponse(tone) {
            // The first three texels carry the original meter and optional airlight.
            let table = try transients.texture(width: 3 + 256, height: 1, format: .rgba32Float, label: "shadow gain")
            var params = Params()
            params.vec4([tone.shadowExposureEV ?? 0, tone.amounts.highlights, tone.amounts.shadows, tone.shadowProtection ?? 0])
            params.vec4([response.taper, response.sharedScale, response.amplification, 0])
            for row in response.rows {
                for j in 0..<8 { params.float(row[j]) }
            }
            commands.dispatch(try renderer.kernel("shadow", "fit"), width: 256, [
                .params(params), .texture(source), .storage(table),
            ])
            transients.release(source)
            middles = table
        }
        return .adaptiveTone(base: base, clarity: contrast, veil: veil, middles: middles)
    }

    /// One airlight colour for every tile. Reduce the top 0.1% of the dark
    /// channel and the colour around bright white cores in the same pass.
    func atmosphere(_ proxy: Texture, tone: RenderPlan.AdaptiveTone, middles: Texture?, commands: inout Commands) throws -> (Texture, Texture) {
        let w = proxy.width, h = proxy.height
        let radii = tone.hazeRadii(edge: Swift.max(w, h))
        func minimum(_ source: Texture, vertical: Bool) throws -> Texture {
            let out = try transients.texture(width: w, height: h, format: .rg32Float, label: "dark channel")
            var params = Params()
            params.int(radii.veil)
            params.int(radii.air)
            params.uint(vertical ? 1 : 0)
            commands.dispatch(try renderer.kernel("dark", "minimum"), over: out.bounds,
                              [.params(params), .texture(source), .storage(out)])
            return out
        }
        let rows = try minimum(proxy, vertical: false)
        let dark = try minimum(rows, vertical: true)
        transients.release(rows)
        let veil = try guided(dark, guide: proxy, guideField: .luminance,
                              radius: radii.guide, epsilon: 0.0075, commands: &commands)
        let cutoff = try adaptiveMiddles(dark, tone: nil, commands: &commands)
        let bands = (w * h + 4095) / 4096
        let sums = try transients.texture(width: bands, height: 2, format: .rgba32Float, label: "airlight sums")
        let state = try transients.texture(width: 3, height: 1, format: .rgba32Float, label: "tone and airlight")
        var params = Params()
        params.uint(w * h)
        params.uint(bands)
        params.uint(0)
        params.float(RenderPlan.AdaptiveTone.airlightRadius(edge: Swift.max(w, h)))
        let kernel = try renderer.kernel("airlight", "airlight")
        commands.dispatch(kernel, width: 256 * bands, [.params(params), .texture(proxy), .texture(dark), .texture(cutoff), .storage(sums)])
        var finish = Params()
        finish.uint(w * h)
        finish.uint(bands)
        finish.uint(RenderPlan.AdaptiveTone.airlightCount(pixels: w * h))
        finish.float(Float.zero)
        commands.dispatch(kernel, width: 256, [.params(finish), .texture(sums), .texture(dark), .texture(middles ?? renderer.nothing), .storage(state)])
        transients.release([dark, cutoff, sums])
        if let middles { transients.release(middles) }
        return (veil, state)
    }

    /// Select a percentile one byte at a time. For tone, return the frame's
    /// statistics around p90 and optionally p99 in the same four passes.
    /// With no tone, return the airlight cutoff and its tie weight.
    func adaptiveMiddles(_ proxy: Texture, tone: RenderPlan.AdaptiveTone?, commands: inout Commands) throws -> Texture {
        let darkChannel = tone == nil
        let highlights = (tone?.amounts.highlights ?? 0) < 0
        let brightTail = highlights || tone?.shadowLevels != nil
        let pixels = proxy.width * proxy.height
        let bands = (pixels + 8191) / 8192
        let counts = try transients.texture(width: 256, height: bands, format: .rgba32Float, label: "tone histogram")
        var state = renderer.nothing
        for shift in [24, 16, 8, 0] {
            // The intermediate second texel holds the p99 search. On
            // the final pass it carries the spread of light for Shadows.
            let second = shift == 0 ? tone?.shadowExposureEV != nil : brightTail
            let next = try transients.texture(width: second ? 2 : 1, height: 1, format: .rgba32Float, label: "tone middles")
            var params = Params()
            params.uint(pixels)
            params.uint(bands)
            params.uint(shift)
            params.uint(darkChannel ? pixels - RenderPlan.AdaptiveTone.airlightCount(pixels: pixels) : 9 * (pixels - 1) / 10)
            params.uint(darkChannel ? 1 : 0)
            params.uint(brightTail ? 99 * (pixels - 1) / 100 : 0)
            params.float(tone?.shadowDarkening ?? tone?.recoveryEV ?? 0)
            params.float(tone?.shadowExposureEV ?? 0)
            params.float(tone?.shadowBalance ?? 0)
            params.uint(!darkChannel && sampling?.meter == true ? 1 : 0)
            params.uint(tone?.shadowExposureEV == nil ? 0 : (tone?.shadowDarkening == nil ? 1 : 2))
            params.uint(highlights ? 1 : 0)
            params.float(tone?.shadowBaselineEV ?? 0)
            params.float(tone?.unpairedShadows ?? 0)
            commands.dispatch(try renderer.kernel("middles", "histogram"), width: 256 * bands,
                              [.params(params), .texture(proxy), .texture(state), .storage(counts)])
            commands.dispatch(try renderer.kernel("middles", "select_byte"), width: 256,
                              [.params(params), .texture(counts), .texture(state), .storage(next)])
            if shift != 24 { transients.release(state) }
            state = next
        }
        transients.release(counts)
        return state
    }

    // MARK: Masks

    /// What the masks take from the coarse tier, the same for every region of the frame, so worked
    /// out once: the masks that grow, shrink or snap to edges, one layer each, holding the guided
    /// filter's A and B (A = 0 when the mask only grows or shrinks); and the luminance ranks of the
    /// measured pictures, for ranked tone bands. Nil when no mask needs either.
    func coarseMeasures(current: Texture?, original: Texture?, coarse: CoarseRecord?, record: inout CoarseRecord, commands: inout Commands) throws -> CoarseMeasures? {
        let entries = masks.filter { $0.coarseLayer != nil }
        let ranked = masks.filter { $0.mask.luminance?.rank == true }
        guard !entries.isEmpty || !ranked.isEmpty else { return nil }
        if let cached = cacheLock.withLock({ coarseCache }) {
            record.currentMeasured = cached.current
            record.originalMeasured = cached.original
            return cached
        }
        let (pw, ph) = ReferenceRenderer.proxySize(width: frame.width, height: frame.height, edge: plan.proxyEdge)
        let currentProxy = try coarse?.currentMeasured ?? current.map { try areaResample($0, width: pw, height: ph, commands: &commands) }
        let originalProxy = try coarse?.originalMeasured ?? original.map { try areaResample($0, width: pw, height: ph, commands: &commands) }
        record.currentMeasured = currentProxy
        record.originalMeasured = originalProxy
        var measures = CoarseMeasures(current: currentProxy, original: originalProxy)
        if !ranked.isEmpty {
            let ranks = try transients.texture(width: 257, height: 2, format: .r32Float, label: "luminance ranks")
            for (row, proxy) in [currentProxy, originalProxy].enumerated() {
                guard let proxy, ranked.contains(where: { ($0.mask.measure == "original") == (row == 1) }) else { continue }
                try luminanceRanks(proxy, into: ranks, row: row, commands: &commands)
            }
            measures.ranks = ranks
        }
        if !entries.isEmpty {
            measures.masks = try coarseMasks(entries, current: currentProxy, original: originalProxy, ranks: measures.ranks, commands: &commands)
        }
        cacheLock.withLock { coarseCache = measures }
        return measures
    }

    /// `ReferenceRenderer.luminanceRanks` of a measured picture on the coarse tier, into `row` of
    /// `ranks`: each band of rows counted by a workgroup, then the counts added up in order. A band
    /// holds at most 65535 pixels, so its counts in 1/65536ths of a pixel fit 32 bits.
    func luminanceRanks(_ picture: Texture, into ranks: Texture, row: Int, commands: inout Commands) throws {
        let rows = Swift.max(1, Swift.min(16, 65535 / picture.width))
        let bands = (picture.height + rows - 1) / rows
        let counts = try transients.texture(width: 256, height: bands, format: .r32Float, label: "luma counts")
        var histogram = Params()
        histogram.ivec2(picture.width, picture.height)
        histogram.int(rows)
        histogram.int(0)
        commands.dispatch(try renderer.kernel("ranks", "rank_histogram"), width: 256 * bands, [.params(histogram), .texture(picture), .storage(counts)])
        var table = Params()
        table.ivec2(picture.width, picture.height)
        table.int(bands)
        table.int(row)
        commands.dispatch(try renderer.kernel("ranks", "rank_table"), width: 256, [.params(table), .texture(counts), .storage(ranks)])
        transients.release(counts)
    }

    /// The masks that grow, shrink or snap to edges, worked out on the coarse tier from its measured
    /// pictures, into one layer each.
    func coarseMasks(_ entries: [MaskEntry], current: Texture?, original: Texture?, ranks: Texture?, commands: inout Commands) throws -> Texture {
        let (pw, ph) = ReferenceRenderer.proxySize(width: frame.width, height: frame.height, edge: plan.proxyEdge)
        let measured = (current != nil ? 1 : 0) | (original != nil ? 2 : 0)
        let array = try transients.textureArray(width: pw, height: ph, layers: entries.count, format: .rg32Float, label: "coarse masks")
        for entry in entries {
            let mask = entry.mask
            let weights = try transients.texture(width: pw, height: ph, format: .r32Float, label: "coarse mask")
            var params = Params()
            params.rect(weights.bounds)
            params.ivec2(pw, ph)
            params.uint(Int(entry.offset))
            params.uint(Int(matteTable))
            params.uint(measured)
            commands.dispatch(
                try renderer.kernel("mask_evaluate", "mask_evaluate"), over: weights.bounds,
                [
                    .params(params), .buffer(data), .buffer(mattes), .texture(current ?? renderer.nothing), .texture(original ?? renderer.nothing),
                    .storage(weights), .texture(ranks ?? renderer.nothing),
                ])
            var values = weights
            if mask.grow != 0 {
                values = try morphology(values, radius: abs(mask.grow) * Double(Swift.max(pw, ph)), grow: mask.grow > 0, commands: &commands)
                if values !== weights { transients.release(weights) }
            }
            let coefficients: Texture
            if mask.refine > 0, let measuredProxy = mask.measure == "original" ? original : current {
                // EdgeSnap's guided filter on the coarse tier, guided by the measured luma.
                let strength = Swift.min(1, mask.refine)
                let radius = Swift.max(1, Int(((0.006 + 0.03 * strength) * Double(Swift.max(pw, ph))).rounded()))
                coefficients = try guided(values, guide: measuredProxy, guideField: .luma, radius: radius, epsilon: 0.001, commands: &commands)
            } else {
                coefficients = try extract(values, .coefficients, format: .rg32Float, commands: &commands)
            }
            commands.copy(coefficients, to: array, layer: entry.coarseLayer!)
            transients.release(coefficients, values)
        }
        return array
    }

    /// Every mask over `region`, four to a layer; the measured pictures cover the same region.
    func compose(_ region: PixelRect, current: Texture?, original: Texture?, coarse: CoarseMeasures?, commands: inout Commands) throws -> Texture {
        let texture = try transients.textureArray(width: region.width, height: region.height, layers: layers.count, format: .rgba16Float, label: "masks")
        for (layer, list) in layers.enumerated() {
            var params = Params()
            params.rect(PixelRect(x: 0, y: 0, width: region.width, height: region.height))
            params.ivec2(region.x, region.y)
            params.ivec2(frame.width, frame.height)
            params.uint(Int(list))
            params.uint(Swift.min(4, masks.count - 4 * layer))
            params.uint(layer)
            params.uint(Int(matteTable))
            params.uint((current != nil ? 1 : 0) | (original != nil ? 2 : 0))
            commands.dispatch(
                try renderer.kernel("mask_compose", "mask_compose"), width: region.width, height: region.height,
                [
                    .params(params), .buffer(data), .buffer(mattes), .texture(current ?? renderer.nothing), .texture(original ?? renderer.nothing),
                    .texture(coarse?.masks ?? renderer.noMasks), .storage(texture), .texture(coarse?.ranks ?? renderer.nothing),
                ])
        }
        return texture
    }

    /// `ReferenceRenderer.pictureLevels`, worked out once for the whole frame before anything that
    /// reads it: the levels Whites, Blacks and Contrast follow, of the framed picture on the coarse
    /// tier (a first pass's, `coarse.framed`, or the frame's own: the developed image resampled
    /// through the geometry alone, area-averaged), through exposure's global gain and the base
    /// curve. A first pass hands its coarse picture on in its record.
    func pictureLevels(
        _ region: PixelRect, developed: Developed, framed shared: (texture: Texture, region: PixelRect)?, coarse: CoarseRecord?, record: inout CoarseRecord,
        commands: inout Commands
    ) throws {
        guard let measure = levelsMeasure, cacheLock.withLock({ levelsCache }) == nil else { return }
        let proxy: Texture
        if let given = coarse?.framed {
            proxy = given
        } else {
            guard region == bounds else { throw GPUError.invalid("a part of a frame needs its coarse tier from a first pass") }
            let framed = try shared.flatMap { $0.region == bounds ? $0.texture : nil } ?? self.framed(developed, over: bounds, commands: &commands)
            proxy = try self.proxy(framed, commands: &commands)
            if framed !== shared?.texture && framed !== proxy { transients.release(framed) }
        }
        let found = try levels(proxy, gain: measure.gain, rendered: measure.rendered,
                               curve: measure.curve, model: measure.model, white: measure.white, commands: &commands)
        if coarse?.framed == nil {
            if keepsFields { record.framed = proxy } else if proxy !== shared?.texture { transients.release(proxy) }
        }
        cacheLock.withLock { levelsCache = found }
    }

    /// The framed picture made once, where more than one thing reads it in rendering: the levels
    /// (of the whole frame, when they are still to be worked out from it), each measured picture's
    /// run, and the main run (unless it lays frame areas in, as it resamples). Over the region
    /// holding what each reads; nil where one thing at most reads it, which then resamples the
    /// developed image itself.
    func sharedFramed(_ layout: Layout, coarse: CoarseRecord?, levels: Bool, developed: Developed, commands: inout Commands) throws -> (texture: Texture, region: PixelRect)? {
        var regions: [PixelRect] = []
        if levels, levelsMeasure != nil, coarse?.framed == nil, cacheLock.withLock({ levelsCache }) == nil { regions.append(bounds) }
        if !masks.isEmpty {
            if let first = layout.current.first { regions.append(first) }
            if let first = layout.original.first { regions.append(first) }
        }
        if plan.areas.isEmpty, let first = layout.main.first { regions.append(first) }
        guard regions.count > 1 else { return nil }
        let region = regions.dropFirst().reduce(regions[0]) { $0.union($1) }
        return (try framed(developed, over: region, commands: &commands), region)
    }

    /// The framed picture over `region` of the frame: the developed image resampled through the
    /// geometry, before the frame areas and every stage.
    func framed(_ developed: Developed, over region: PixelRect, commands: inout Commands) throws -> Texture {
        let out = try transients.texture(width: region.width, height: region.height, format: .rgba32Float, label: "framed")
        var params = Params()
        params.rect(out.bounds)
        params.ivec2(region.x, region.y)
        params.ivec2(frame.width, frame.height)
        params.ivec2(developed.region.x, developed.region.y)
        params.ivec2(0, 0)
        params.ivec2(0, 0)
        // A shared framed picture has no exposure or profile in its RGB. Its optional
        // meter sample still passes through those operations, just as in an unshared run.
        let meter = sampling?.meter == true
        params.uint(meter ? Int(main.segments[0].opStart) : 0)
        params.uint(meter ? main.segments[0].opCount : 0)
        params.uint(meter ? 4 : (sampling == nil ? 1 : 2))
        params.uint(Int(geometry))
        params.uint(Int(RenderProgram.none))
        let nothing = renderer.nothing
        commands.dispatch(
            try renderer.kernel("render", "run", format: out.format), over: out.bounds,
            [
                .params(params), .buffer(data), .texture(developed.texture), .texture(renderer.noMasks), .texture(nothing), .texture(nothing),
                .texture(nothing), .texture(nothing), .texture(nothing), .storage(out), .texture(renderer.noMasks), .texture(nothing),
            ])
        return out
    }

    /// `ReferenceRenderer.imageLevels` of a coarse picture through `gain` and the `curve` table, and
    /// the terms of each row of the fitted `model` for them, then with `white` the frame's white
    /// (`ReferenceRenderer.frameWhite`): a 14 × 1 texture (`levels_finish.wgsl`).
    func levels(_ proxy: Texture, gain: Double, rendered: UInt32 = RenderProgram.none,
                curve: UInt32, model: UInt32, white: Bool = false, commands: inout Commands) throws -> Texture {
        let side = Self.levelsBlock(width: proxy.width, height: proxy.height)
        let (across, down) = (proxy.width / side, proxy.height / side)
        let values = try transients.texture(width: across, height: down, format: .r32Float, label: "level blocks")
        var blocks = Params()
        blocks.ivec2(across, down)
        blocks.int(side)
        blocks.uint(Int(curve))
        blocks.float(gain)
        blocks.uint(Int(rendered))
        blocks.uint(0)
        commands.dispatch(
            try renderer.kernel("levels_blocks", "levels_blocks"), width: across, height: down, [.params(blocks), .buffer(data), .texture(proxy), .storage(values)])
        // The ranks each percentile lies between (linear between them, as FittedModel.imageLevels).
        let count = across * down
        var wanted: [Int] = []
        var fractions: [Double] = []
        for q in [1.0, 50, 99.9] {
            let r = q / 100 * Double(count - 1)
            let i = Int(r.rounded(.down))
            wanted += [i, Swift.min(i + 1, count - 1)]
            fractions.append(r - Double(i))
        }
        let kept = try transients.texture(width: 8, height: 1, format: .r32Float, label: "level ranks")
        var rank = Params()
        rank.int(across)
        rank.int(count)
        rank.ivec4(wanted[0], wanted[1], wanted[2], wanted[3])
        rank.ivec4(wanted[4], wanted[5], -1, -1)
        commands.dispatch(try renderer.kernel("levels_rank", "levels_rank"), width: count, [.params(rank), .texture(values), .storage(kept)])
        // The frame's white: its own blocks, their 99th percentile into `kept` texels 6 and 7.
        var whiteFraction = 0.0
        var whiteValues: Texture?
        if white {
            let side = ReferenceRenderer.whiteBlock(width: proxy.width, height: proxy.height)
            let (across, down) = (proxy.width / side, proxy.height / side)
            let logs = try transients.texture(width: across, height: down, format: .r32Float, label: "white blocks")
            var blocks = Params()
            blocks.ivec2(across, down)
            blocks.int(side)
            blocks.uint(Int(curve))
            blocks.float(gain)
            blocks.uint(Int(rendered))
            blocks.uint(1)
            commands.dispatch(
                try renderer.kernel("levels_blocks", "levels_blocks"), width: across, height: down, [.params(blocks), .buffer(data), .texture(proxy), .storage(logs)])
            let count = across * down
            let r = 0.99 * Double(count - 1)
            let i = Int(r.rounded(.down))
            whiteFraction = r - Double(i)
            var rank = Params()
            rank.int(across)
            rank.int(count)
            rank.ivec4(-1, -1, -1, -1)
            rank.ivec4(-1, -1, i, Swift.min(i + 1, count - 1))
            commands.dispatch(try renderer.kernel("levels_rank", "levels_rank"), width: count, [.params(rank), .texture(logs), .storage(kept)])
            whiteValues = logs
        }
        let levels = try transients.texture(width: 14, height: 1, format: .rgba32Float, label: "levels")
        var finish = Params()
        finish.int(across)
        finish.int(count)
        finish.uint(Int(model))
        finish.vec4(fractions + [whiteFraction])
        finish.uint(white ? 1 : 0)
        commands.dispatch(
            try renderer.kernel("levels_finish", "levels_finish"), width: 256,
            [.params(finish), .buffer(data), .texture(values), .texture(kept), .storage(levels)])
        transients.release(values, kept, whiteValues)
        return levels
    }

    /// The side of `FittedModel.imageLevels`' blocks over a coarse picture: about 64 to its long
    /// edge, whole blocks only, and at least one block across and down.
    static func levelsBlock(width: Int, height: Int) -> Int {
        let side = Swift.max(1, Int((Double(Swift.max(width, height)) / 64).rounded()))
        return Swift.min(side, Swift.min(width, height))
    }

    // MARK: Spatial primitives

    /// The whole frame's picture area-averaged to the coarse tier.
    func proxy(_ picture: Texture, commands: inout Commands) throws -> Texture {
        let (pw, ph) = ReferenceRenderer.proxySize(width: picture.width, height: picture.height, edge: plan.proxyEdge)
        return try areaResample(picture, width: pw, height: ph, commands: &commands)
    }

    /// `ReferenceRenderer.areaResample`, in full floats: rows, then columns, in one pass.
    /// A preview can use its own pixels directly. A first pass hands pictures to a later
    /// pass, so its coarse record must own them beyond the source's last use.
    func areaResample(_ source: Texture, width: Int, height: Int, commands: inout Commands) throws -> Texture {
        let same = source.width == width && source.height == height && source.format == .rgba32Float
        if same && !keepsFields { return source }
        let out = try transients.texture(width: width, height: height, format: .rgba32Float, label: "area")
        if same {
            commands.copy(source, to: out)
            return out
        }
        var params = Params()
        params.rect(out.bounds)
        commands.dispatch(try renderer.kernel("area", "area_resample"), over: out.bounds, [.params(params), .texture(source), .storage(out)])
        return out
    }

    /// `ReferenceRenderer.blur`: σ below a quarter pixel leaves the picture as it is. With `field`,
    /// of that field of the picture `source` (`extract`), taken from it as it is read: the field
    /// then needs no texture of its own, and what comes back is never `source`.
    func blur(_ source: Texture, sigma: Double, format: PixelFormat, field: Field? = nil, threshold: Double = 0, commands: inout Commands) throws -> Texture {
        guard sigma >= 0.25 else {
            guard let field else { return source }
            return try extract(source, field, threshold: threshold, format: format, commands: &commands)
        }
        let reach = Self.blurReach(sigma)
        let kernel = (-reach...reach).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let total = kernel.reduce(0, +)
        let weights = kernel.map { Float($0 / total) }
        let buffer = try gpu.buffer(bytes: weights.count * 4, label: "blur weights")
        try weights.withUnsafeBytes { try gpu.write($0, to: buffer) }
        var params = Params()
        params.rect(source.bounds)
        params.int(reach)
        // The columns read the rows' sums as they are.
        var across = params
        across.uint(field?.rawValue ?? Field.asIs.rawValue)
        across.float(threshold)
        params.uint(Field.asIs.rawValue)
        params.float(0.0)
        let out = try transients.texture(width: source.width, height: source.height, format: format, label: "blur")
        if reach <= 4 && (format == .r32Float || format == .rg32Float) {
            commands.dispatch(
                try renderer.kernel("blur", "blur_short", format: format), over: out.bounds,
                [.params(across), .texture(source), .buffer(buffer), .storage(out)])
            return out
        }
        let rows = try transients.texture(width: source.width, height: source.height, format: format, label: "blur rows")
        if reach <= Self.mostTiledReach {
            let spans = (x: (source.width + Self.blurSpan - 1) / Self.blurSpan, y: (source.height + Self.blurSpan - 1) / Self.blurSpan)
            // One or two channels sum only those, not four.
            let (rowsKernel, columnsKernel) =
                switch format {
                case .r32Float: ("blur_rows_single", "blur_columns_single")
                case .rg32Float: ("blur_rows_pair", "blur_columns_pair")
                default: ("blur_rows_tiled", "blur_columns_tiled")
                }
            commands.dispatch(
                try renderer.kernel("blur", rowsKernel, format: format), width: spans.x * Self.blurInvocations, height: source.height,
                [.params(across), .texture(source), .buffer(buffer), .storage(rows)])
            commands.dispatch(
                try renderer.kernel("blur", columnsKernel, format: format), width: source.width, height: spans.y * Self.blurInvocations,
                [.params(params), .texture(rows), .buffer(buffer), .storage(out)])
        } else {
            commands.dispatch(
                try renderer.kernel("blur", "blur_rows", format: format), over: rows.bounds, [.params(across), .texture(source), .buffer(buffer), .storage(rows)])
            commands.dispatch(
                try renderer.kernel("blur", "blur_columns", format: format), over: out.bounds, [.params(params), .texture(rows), .buffer(buffer), .storage(out)])
        }
        transients.release(rows)
        return out
    }

    /// The pixels a workgroup of `box.wgsl`'s tiled kernels writes, and the widest reach they and
    /// `blur.wgsl`'s take (a tile holds its span and twice that reach).
    static let tiledSpan = 128
    static let mostTiledReach = 128

    /// A workgroup of `blur.wgsl`'s tiled kernels: its invocations, each working out
    /// `blurOutputs` neighbouring pixels, so it writes `blurSpan` pixels of a row or column.
    static let blurInvocations = 128
    static let blurOutputs = 4
    static let blurSpan = blurInvocations * blurOutputs

    /// How many pixels of a row or column one invocation of `box.wgsl` slides its window along.
    static let boxRun = 16

    /// `EdgeSnap.boxMean` of every channel, in full floats. `sliding` slides each window along a
    /// run of pixels, two loads a pixel whatever the radius, but its sums are rounded in an order
    /// that depends on where the picture starts: only for a picture every region of the frame
    /// shares (the coarse tier). Otherwise each window is summed whole, so a region's pixels are
    /// the whole frame's, bit for bit.
    func boxMean(_ source: Texture, radius: Int, sliding: Bool = true, commands: inout Commands) throws -> Texture {
        try boxMean("box", reading: [source], width: source.width, height: source.height, radius: radius, sliding: sliding, commands: &commands)
    }

    /// `boxMean` of what `file`'s row kernels box (box_core.wgsl) from `inputs`, with `extra`
    /// parameters after the radius and the run; the columns are box.wgsl's.
    func boxMean(
        _ file: String, reading inputs: [Texture], format: PixelFormat = .rgba32Float, extra: (inout Params) -> Void = { _ in }, width: Int, height: Int, radius: Int, sliding: Bool,
        commands: inout Commands
    ) throws -> Texture {
        var params = Params()
        params.rect(PixelRect(x: 0, y: 0, width: width, height: height))
        params.int(radius)
        params.int(sliding ? Self.boxRun : 1)
        var along = params
        extra(&along)
        let read = inputs.map { Binding.texture($0) }
        let rows = try transients.texture(width: width, height: height, format: format, label: "box rows")
        let out = try transients.texture(width: width, height: height, format: format, label: "box")
        if !sliding && radius <= Self.mostTiledReach {
            // Whole windows from workgroup memory: the same sums, each pixel read about once.
            let spans = (x: (width + Self.tiledSpan - 1) / Self.tiledSpan, y: (height + Self.tiledSpan - 1) / Self.tiledSpan)
            commands.dispatch(try renderer.kernel(file, "box_rows_tiled", format: format), width: spans.x * Self.tiledSpan, height: height, [.params(along)] + read + [.storage(rows)])
            commands.dispatch(try renderer.kernel("box", "box_columns_tiled", format: format), width: width, height: spans.y * Self.tiledSpan, [.params(params), .texture(rows), .storage(out)])
        } else {
            let run = sliding ? Self.boxRun : 1
            let runs = (x: (width + run - 1) / run, y: (height + run - 1) / run)
            let rowKernel = sliding && radius <= Self.mostTiledReach ? "box_rows_shared" : "box_rows"
            commands.dispatch(try renderer.kernel(file, rowKernel, format: format), width: runs.x, height: height, [.params(along)] + read + [.storage(rows)])
            commands.dispatch(try renderer.kernel("box", "box_columns", format: format), width: width, height: runs.y, [.params(params), .texture(rows), .storage(out)])
        }
        transients.release(rows)
        return out
    }

    /// `ReferenceRenderer.guidedCoefficients`: the box means of a and b, as x and y. The values and
    /// the guide are each a picture's field (`valuesField`, `guideField`, taken from it as it is
    /// read) or, without one, the first channel of a texture; the terms, their means and a and b
    /// are each worked out as the next pass reads them.
    func guided(
        _ values: Texture, valuesField: Field? = nil, guide: Texture, guideField: Field? = nil, radius: Int, epsilon: Double, sliding: Bool = true,
        commands: inout Commands
    ) throws -> Texture {
        let (width, height) = (values.width, values.height)
        // When the values are their own guide, I and I² are sufficient. In both
        // cases only A and B have to travel through the second box filter.
        let same = guide === values && guideField == valuesField
        let means = try boxMean(
            "box_terms", reading: [guide, values], format: same ? .rg32Float : .rgba32Float,
            extra: {
                $0.uint(guideField?.rawValue ?? Field.asIs.rawValue)
                $0.uint(valuesField?.rawValue ?? Field.asIs.rawValue)
                $0.uint(same ? 1 : 0)
            }, width: width, height: height, radius: radius, sliding: sliding, commands: &commands)
        let smoothed = try boxMean(
            "box_coefficients", reading: [means], format: .rg32Float,
            extra: {
                $0.float(epsilon)
                $0.uint(same ? 1 : 0)
            }, width: width, height: height, radius: radius, sliding: sliding, commands: &commands)
        transients.release(means)
        return smoothed
    }

    /// The fields `fields.wgsl` works out from a picture.
    enum Field: Int {
        case logLuminance = 0
        case bright = 2
        case luminance = 3
        case luma = 4
        case coefficients = 5
        /// The picture as it is.
        case asIs = 6
        case encodedLuminance = 7
    }

    func extract(_ source: Texture, _ field: Field, threshold: Double = 0, format: PixelFormat, commands: inout Commands) throws -> Texture {
        var params = Params()
        params.rect(source.bounds)
        params.uint(field.rawValue)
        params.float(threshold)
        let out = try transients.texture(width: source.width, height: source.height, format: format, label: "field")
        commands.dispatch(try renderer.kernel("extract", "extract", format: format), over: out.bounds, [.params(params), .texture(source), .storage(out)])
        return out
    }

    /// `ReferenceRenderer.morphology`: the greatest (grow) or least value within a disc of `radius`
    /// pixels, through a sparse table of each row's windows.
    func morphology(_ values: Texture, radius: Double, grow: Bool, commands: inout Commands) throws -> Texture {
        let reach = Int(radius)
        guard reach > 0 else { return values }
        let (width, height) = (values.width, values.height)
        var widths: [Int32] = []
        for dy in -reach...reach {
            var half = -1
            for dx in 0...reach where Double(dx * dx + dy * dy) <= radius * radius { half = dx }
            widths.append(Int32(half))
        }
        var levels = 1
        while 1 << levels <= Swift.min(width, 2 * reach + 1) { levels += 1 }
        let table = try gpu.buffer(bytes: levels * width * height * 4, label: "sparse table")
        let widthBuffer = try gpu.buffer(bytes: widths.count * 4, label: "disc rows")
        try widths.withUnsafeBytes { try gpu.write($0, to: widthBuffer) }
        var initial = Params()
        initial.rect(values.bounds)
        commands.dispatch(try renderer.kernel("morph_init", "morph_init"), over: values.bounds, [.params(initial), .texture(values), .buffer(table)])
        for level in 1..<levels {
            var params = Params()
            params.rect(values.bounds)
            params.int(level)
            params.uint(grow ? 1 : 0)
            commands.dispatch(try renderer.kernel("morph_level", "morph_level"), over: values.bounds, [.params(params), .buffer(table)])
        }
        var query = Params()
        query.rect(values.bounds)
        query.int(reach)
        query.uint(grow ? 1 : 0)
        let out = try transients.texture(width: width, height: height, format: .r32Float, label: "morphology")
        commands.dispatch(
            try renderer.kernel("morph_query", "morph_query"), over: out.bounds, [.params(query), .buffer(table), .buffer(widthBuffer), .storage(out)])
        return out
    }
}

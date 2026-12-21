import Foundation

#if canImport(Android)
    import Android
#endif
import OscuruCore
import OscuruGPU

/// One development of a raw file on the graphics processor, recorded work area by work area: each
/// work area is the part of the active area that a part of the development (a core) needs, with a
/// margin wide enough that every step inside it sees what it would see in the whole picture, so
/// the cores join without seams. The steps, as `RawDeveloper.develop` does them: white balance and
/// highlight reconstruction, demosaic, noise reduction, list 3's gains (and with lens corrections
/// on, each colour's own warp), camera colours to ProPhoto, the profile's gain table map, the crop,
/// upright, k × k blocks averaged. With k even the noise reduction works on the picture averaged
/// over blocks of 2 × 2 or 4 × 4 nested in k's (`workingScale`), and work areas are made of whole
/// blocks.
///
/// The textures a work area needs are made once, at the largest work area's size, and kept by the
/// upload for later developments; the work areas of one development, and developments recorded one
/// after another, take turns with them (the graphics processor runs recorded work in order).
final class RawWork {
    /// What list 3 asks of a development, in the form the last step takes it; nil when the file's
    /// list asks for something only the CPU reference does.
    struct Plan {
        /// Four `vec4i` per gain: (kind 1 gain map or 2 radial vignette, first plane, planes, where its
        /// numbers start), its area, (row pitch, column pitch, points across, points down), (the map's
        /// planes, 0, 0, 0).
        var ops: [Int32] = []
        /// Per colour 20 numbers of the file's warp (kr0…kr14, kt0, kt1, the valid radius), then each
        /// gain's numbers.
        var numbers: [Float] = Array(repeating: 0, count: 60)
        var count = 0
        /// How many of the gains come before the warp.
        var before = 0
        /// The file's warp, when it is split here (lens corrections on, and some colour's own warp or
        /// a gain after the warp to apply).
        var lens: LensCorrection?
        var warpKind = 0
        var reciprocal = false
        var terms = 4
        /// How far the colours' own warps read beyond the pixels they write, in pixels.
        var reach = 0
        /// The profile's gain table map, and where its gains start in `numbers`.
        var map: GainTableMap?
        var mapFirst = 0

        init?(developer: RawDeveloper, values: RawDeveloper.Values) {
            let n = developer.negative
            let list = developer.lensOpcodes
            let bounds = (width: n.activeArea.width, height: n.activeArea.height)
            let pixelAspect = n.defaultScale.h / n.defaultScale.v
            /// Whether the kernels apply list 3's opcode `i` (nil: they can't).
            func gain(_ i: Int) -> Bool? {
                switch list[i].operation {
                case .gainMap, .fixVignetteRadial: return true
                case .warpRectilinear, .warpFisheye, .trimBounds, .unknown: return false
                default: return nil
                }
            }
            var chosen: [Int] = []
            if let correction = developer.lens, let w = values.warpIndex {
                for i in 0..<w {
                    guard let g = gain(i) else { return nil }
                    if g { chosen.append(i) }
                }
                before = chosen.count
                for i in (w + 1)..<list.count {
                    guard let g = gain(i) else { return nil }
                    if g { chosen.append(i) }
                }
                if correction.residual.contains(true) || chosen.count > before { lens = correction }
            } else {
                for i in list.indices {
                    guard let g = gain(i) else { return nil }
                    if g { chosen.append(i) }
                }
                before = chosen.count
            }
            count = chosen.count
            for i in chosen {
                let base = Int32(numbers.count)
                switch list[i].operation {
                case .gainMap(let area, let map):
                    ops += [1, Int32(area.plane), Int32(area.planes), base]
                    ops += [Int32(area.rect.x), Int32(area.rect.y), Int32(area.rect.width), Int32(area.rect.height)]
                    ops += [Int32(area.rowPitch), Int32(area.columnPitch), Int32(map.pointsH), Int32(map.pointsV)]
                    ops += [Int32(map.planes), 0, 0, 0]
                    numbers += [Float(map.spacingH), Float(map.spacingV), Float(map.originH), Float(map.originV), Float(bounds.width), Float(bounds.height)]
                    numbers += map.gains
                case .fixVignetteRadial(let k, let centre):
                    let frame = RawOpcode.vignetteFrame(centre: centre, bounds: bounds, pixelAspect: pixelAspect)
                    ops += [2, 0, 3, base, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0]
                    numbers += [Float(frame.cx), Float(frame.cy), Float(frame.radius), Float(frame.scaleV), Float(k.count)]
                    numbers += k.map(Float.init)
                default:
                    break
                }
            }
            if let table = n.profile.gainTableMap {
                map = table
                mapFirst = numbers.count
                numbers += table.gains
            }
            guard let lens else { return }
            let warp = lens.warp
            switch warp.kind {
            case .rectilinear: warpKind = 0
            case .rectilinear2(let r):
                warpKind = 1
                reciprocal = r
            case .fisheye: warpKind = 2
            }
            terms = max(1, warp.planes.map(\.radial.count).max() ?? 4)
            for c in 0..<3 {
                let p = warp.plane(c)
                for (i, k) in p.radial.prefix(15).enumerated() { numbers[c * 20 + i] = Float(k) }
                numbers[c * 20 + 15] = Float(p.tangential.count > 0 ? p.tangential[0] : 0)
                numbers[c * 20 + 16] = Float(p.tangential.count > 1 ? p.tangential[1] : 0)
                numbers[c * 20 + 17] = Float(p.validRadius.0)
                numbers[c * 20 + 18] = Float(p.validRadius.1)
            }
            reach = Int((lens.reach(crop: developer.crop) * 1.1).rounded(.up)) + 4
        }
    }

    /// A part of a development and the work area it is made from.
    struct Core {
        /// The texels written, in the development at scale 1 / k.
        var region: PixelRect
        /// The active-area pixels the developed pixels of `region` come from.
        var active: RawRect
        /// `active` with the margin the steps need, inside the active area: whole blocks of the
        /// noise reduction's working scale (cut at the active area's edges).
        var work: RawRect
        /// The work area in those blocks (`work` itself at scale 1).
        var blocks: RawRect
        /// The blocks the last step reads (`blocks` without the margin the steps before it need).
        var needed: RawRect
    }

    /// The noise reduction's states (what its result is made of) and its local levels (what the
    /// noise and the colour levels' guide are read from). States in half floats leave colour
    /// differences 1 % off in the dark channels of saturated colours; levels in half floats, 0.2 %.
    static let noiseStates = PixelFormat.rgba32Float
    static let noiseLevels = PixelFormat.rgba16Float

    let gpu: GPU
    let upload: RawUpload
    let developer: RawDeveloper
    let values: RawDeveloper.Values
    let plan: Plan
    let bayer: Bool
    let reducesLuma: Bool
    let reducesChroma: Bool
    /// Whether the colour's noise reduction is made inside the demosaic, on its cells picture at
    /// half size (NoiseReduction.DemosaicColour): a Bayer picture reduced on its own pixels
    /// (working scale 1). The levels after the demosaic are then the luminance's alone.
    let colourInDemosaic: Bool
    /// The colour's levels made on the picture's own pixels or blocks (not inside the demosaic).
    var fineChroma: Bool { reducesChroma && !colourInDemosaic }
    /// How much farther the demosaic reaches with the colour's fine levels inside it, in
    /// photosites: the levels' reach on the cells picture (two photosites a cell, and one more for
    /// a cell's own two), and the two steps that spread the reduced differences.
    static let colourReach = 2 * NoiseReduction.fineReach(2) + 4
    /// The demosaic's cells picture: one cell per 2 × 2 photosites of the active area, the last of
    /// an odd size past its edge.
    let colourCells: (width: Int, height: Int)
    /// The development's scale, 1 / k.
    let k: Int
    /// The scale the noise reduction works at (developer.noiseScale(k); 1 without one), where
    /// its first block starts on the active area (RawDeveloper.blockOrigin), and the active area in
    /// those blocks (the active area itself at 1).
    let workingScale: Int
    let blockOrigin: (x: Int, y: Int)
    let working: (width: Int, height: Int)
    /// How far the steps before the last reach around the pixels it reads, in working blocks, and
    /// how far the last one reads around the pixels it writes (the colours' own warps), in pixels.
    let blockMargin: Int
    let lensReach: Int
    /// The most a work area holds beyond the pixels it writes, in pixels.
    let halo: Int
    let area: (width: Int, height: Int)
    let cells: (width: Int, height: Int)
    let pattern: [Int]
    let sites: [Int]
    let field: RawField
    private let ops: Buffer
    private let numbers: Buffer
    private let fineWeights: Buffer
    private let fineReach: Int
    /// The values the noise reduction's small picture is made with when not `values`
    /// (RawDeveloper.smallSettings): carried from there to `values`' balance.
    private let small: RawDeveloper.Values?
    private var textures: RawTextures?
    /// What the noise reduction's coarse levels take away from the whole picture, at a quarter of
    /// its size (NoiseReduction.Correction); nil when there is no noise reduction.
    private var correction: Texture?
    /// The noise reduction's first state for the whole picture at the working scale, when the
    /// coarse levels were made from the cores' own development (`prepare`): each core starts from
    /// it rather than demosaicing its work area again.
    private var wholeStart: Texture?
    /// When `prepare` began and had its textures (for the trace).
    private var preparing: UInt64 = 0, texturesMade: UInt64 = 0

    init(gpu: GPU, upload: RawUpload, developer: RawDeveloper, values: RawDeveloper.Values, plan: Plan, k: Int, small: RawDeveloper.Values? = nil) throws {
        self.gpu = gpu
        self.small = small
        self.upload = upload
        self.developer = developer
        self.values = values
        self.plan = plan
        let n = developer.negative
        bayer = n.cfa != nil
        reducesLuma = values.reduction.lumaAmount > 0
        reducesChroma = values.reduction.chromaAmount > 0
        area = (n.activeArea.width, n.activeArea.height)
        cells = bayer ? (area.width / 2, area.height / 2) : area
        if let cfa = n.cfa {
            pattern = (0..<4).map { cfa.color($0 & 1, $0 >> 1) }
            sites = NoiseReduction.siteKinds(cfa).map(Int.init)
        } else {
            pattern = [0, 1, 1, 2]
            sites = [0, 0, 0, 0]
        }
        field = RawField(developer: developer, values: values)
        self.k = k
        let reduces = reducesLuma || reducesChroma
        let w = reduces ? developer.noiseScale(k, shownAtHalfSize: values.shownAtHalfSize) : 1
        workingScale = w
        colourInDemosaic = bayer && reducesChroma && w == 1
        colourCells = ((area.width + 1) / 2, (area.height + 1) / 2)
        blockOrigin = w > 1 ? developer.blockOrigin(k, scale: w) : (0, 0)
        working = ((area.width - blockOrigin.x + w - 1) / w, (area.height - blockOrigin.y + w - 1) / w)
        blockMargin = (reduces ? NoiseReduction.fineReach(w) : 0) + ((bayer ? Demosaic.reach : 0) + (colourInDemosaic ? RawWork.colourReach : 0) + w - 1) / w
        lensReach = plan.lens != nil ? plan.reach : 0
        halo = lensReach + blockMargin * w + w - 1
        let opWords = plan.ops.isEmpty ? [Int32](repeating: 0, count: 16) : plan.ops
        let opBuffer = try gpu.buffer(bytes: opWords.count * 4, label: "raw list 3")
        try opWords.withUnsafeBytes { try gpu.write($0, to: opBuffer) }
        ops = opBuffer
        let numberBuffer = try gpu.buffer(bytes: plan.numbers.count * 4, label: "raw list 3 numbers")
        try plan.numbers.withUnsafeBytes { try gpu.write($0, to: numberBuffer) }
        numbers = numberBuffer
        let weights = RawWork.gaussian(Highlights.fineSigma)
        fineReach = (weights.count - 1) / 2
        let weightBuffer = try gpu.buffer(bytes: weights.count * 4, label: "raw field weights")
        try weights.withUnsafeBytes { try gpu.write($0, to: weightBuffer) }
        fineWeights = weightBuffer
    }

    /// ReferenceRenderer.blur's taps for `sigma`: max(1, ⌈3σ⌉) each side, normalized.
    static func gaussian(_ sigma: Double) -> [Float] {
        let reach = max(1, Int((3 * sigma).rounded(.up)))
        let kernel = (-reach...reach).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let total = kernel.reduce(0, +)
        return kernel.map { Float($0 / total) }
    }

    // MARK: Cores

    /// The active-area pixels upright pixels [x0, x1) × [y0, y1) come from.
    func active(x0: Int, y0: Int, x1: Int, y1: Int) -> RawRect {
        let crop = developer.crop
        let o = developer.facts.orientation
        let a = RawDeveloper.stored(x0, y0, orientation: o, width: crop.width, height: crop.height)
        let b = RawDeveloper.stored(x1 - 1, y1 - 1, orientation: o, width: crop.width, height: crop.height)
        let left = min(a.x, b.x), top = min(a.y, b.y)
        return RawRect(x: left + crop.x, y: top + crop.y, width: max(a.x, b.x) - left + 1, height: max(a.y, b.y) - top + 1)
    }

    /// `region` (in the development at 1 / k) cut into cores whose work areas hold at most about
    /// `mostPixels` pixels each.
    /// `whole`: the region is the whole development. With the colour inside the demosaic its cores
    /// then start from the whole picture's first state, made by work areas of their own
    /// (`developAreas`), and hold only the luminance's reach (`coresFromWhole`): the colour's would
    /// make them smaller and more.
    func cores(_ region: PixelRect, mostPixels: Int, whole: Bool = false) -> [Core] {
        let facts = developer.facts
        coresFromWhole = whole && colourInDemosaic
        let blockMargin = coresFromWhole ? NoiseReduction.fineReach(workingScale) : self.blockMargin
        let halo = lensReach + blockMargin * workingScale + workingScale - 1
        let side = max(Int(Double(mostPixels).squareRoot()) - 2 * halo, 256)
        let texels = max(1, side / k)
        let across = (region.width + texels - 1) / texels, down = (region.height + texels - 1) / texels
        let tw = (region.width + across - 1) / across, th = (region.height + down - 1) / down
        var out: [Core] = []
        for j in 0..<down {
            for i in 0..<across {
                let x = region.x + i * tw, y = region.y + j * th
                let part = PixelRect(x: x, y: y, width: min(tw, region.maxX - x), height: min(th, region.maxY - y))
                guard part.width > 0, part.height > 0 else { continue }
                let active = active(x0: part.x * k, y0: part.y * k, x1: min(part.maxX * k, facts.width), y1: min(part.maxY * k, facts.height))
                // The blocks covering what the last step reads, and the margin the steps before
                // it need.
                let x0 = max(0, active.x - lensReach), y0 = max(0, active.y - lensReach)
                let x1 = min(area.width, active.maxX + lensReach), y1 = min(area.height, active.maxY + lensReach)
                let w = workingScale, o = blockOrigin
                // On a multiple of the fine levels' widest lattice step, so that the area's
                // lattices are the whole picture's.
                let step = reducesLuma || reducesChroma ? 1 << max(0, NoiseReduction.fineLevels - NoiseReduction.firstLevel(w) - 1) : 1
                let bx0 = max(0, (x0 - o.x) / w - blockMargin) / step * step, by0 = max(0, (y0 - o.y) / w - blockMargin) / step * step
                let bx1 = min(working.width, (x1 - o.x + w - 1) / w + blockMargin), by1 = min(working.height, (y1 - o.y + w - 1) / w + blockMargin)
                let blocks = RawRect(x: bx0, y: by0, width: bx1 - bx0, height: by1 - by0)
                let nx0 = max(0, (x0 - o.x) / w), ny0 = max(0, (y0 - o.y) / w)
                let nx1 = min(working.width, (x1 - o.x + w - 1) / w), ny1 = min(working.height, (y1 - o.y + w - 1) / w)
                let needed = RawRect(x: nx0, y: ny0, width: nx1 - nx0, height: ny1 - ny0)
                out.append(Core(region: part, active: active, work: pixels(of: blocks), blocks: blocks, needed: needed))
            }
        }
        return out
    }

    /// The active-area pixels of working blocks `blocks` (cut at the active area's edges).
    func pixels(of blocks: RawRect) -> RawRect {
        let w = workingScale, o = blockOrigin
        let left = max(0, o.x + blocks.x * w), top = max(0, o.y + blocks.y * w)
        let right = min(area.width, o.x + blocks.maxX * w), bottom = min(area.height, o.y + blocks.maxY * w)
        return RawRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// The field's cells a work area's highlights read, and the cells their fine sums need.
    func fieldRects(_ area: RawRect) -> (cells: RawRect, votes: RawRect)? {
        guard let work = upload.clipped?.covering(area) else { return nil }
        let cellRect: RawRect
        if bayer {
            let x0 = max(0, work.x / 2 - 1), y0 = max(0, work.y / 2 - 1)
            let x1 = min(cells.width, (work.maxX + 1) / 2 + 1), y1 = min(cells.height, (work.maxY + 1) / 2 + 1)
            cellRect = RawRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        } else {
            cellRect = work
        }
        let r = fineReach
        let vx0 = max(0, cellRect.x - r), vy0 = max(0, cellRect.y - r)
        let votes = RawRect(x: vx0, y: vy0, width: min(cells.width, cellRect.maxX + r) - vx0, height: min(cells.height, cellRect.maxY + r) - vy0)
        return (cellRect, votes)
    }

    // MARK: Textures

    /// Makes (or takes from the upload) the textures the largest of `works` needs, and pictures of
    /// `covering` (the coarse levels').
    func makeTextures(for works: [RawRect], covering: (width: Int, height: Int) = (1, 1)) throws {
        var need = RawTextures.Need()
        need.width = max(works.map(\.width).max() ?? 1, covering.width)
        need.height = max(works.map(\.height).max() ?? 1, covering.height)
        if upload.clipped != nil {
            let rects = works.compactMap { fieldRects($0) }
            need.cells = (rects.map(\.cells.width).max() ?? 1, rects.map(\.cells.height).max() ?? 1)
            need.votes = (rects.map(\.votes.width).max() ?? 1, rects.map(\.votes.height).max() ?? 1)
        }
        need.bayer = bayer
        need.clipped = upload.clipped != nil
        need.reduces = reducesLuma || reducesChroma
        need.reducedColours = colourInDemosaic
        if need.reduces {
            // Only the input needs every photosite. At most two blocks along each axis can be cut
            // short by the edges of the active area.
            func blocks(_ length: Int) -> Int { (length + 2 * (workingScale - 1)) / workingScale }
            need.noise = (max(covering.width, blocks(need.width)), max(covering.height, blocks(need.height)))
        }
        textures = try RawTextures.shared(gpu: gpu, need)
    }

    // MARK: Recording

    /// Whether the last `cores` start from the whole picture's first state made apart.
    private(set) var coresFromWhole = false

    /// The whole picture's noise reduction made by another development (`RawWork.keepReduction`)
    /// and the factors that carry it to this one's balance, per camera colour.
    struct CarriedReduction {
        var change: Texture
        var ratio: SIMD3<Float>
    }

    func record(
        _ core: Core, region: PixelRect, into target: Texture, at origin: (x: Int, y: Int), carried: CarriedReduction? = nil, keeping whole: Texture? = nil,
        commands: inout Commands
    ) throws {
        guard let t = textures else { throw GPUError.invalid("a raw development recorded before its textures were made") }
        let work = core.work
        let w = work.width, h = work.height
        let reduces = carried == nil && (reducesLuma || reducesChroma)
        // With a reduction the demosaic's pixels are read only by its first step: at a working scale
        // the last step reads the blocks, and at scale 1 the reduction writes the pixels again.
        // On blocks larger than the development's own, the pixels keep their detail.
        let keepsDetail = workingScale > k
        let started =
            try (reduces && !keepsDetail && startFromWhole(core, t, commands: &commands))
            || recordDevelop(work, t, start: reduces ? core.blocks : nil, keep: !reduces || keepsDetail, commands: &commands)

        // Noise reduction: the picture itself at scale 1; at a working scale each block's mean as
        // the reduction leaves it, which `finish` reads for each of the block's pixels (made here,
        // and also kept for the whole picture into `whole`). A carried reduction is the as-shot
        // development's change to each block, which `finish` adds to the block's pixels.
        var reduced: Texture?
        if reduces {
            reduced = try recordNoise(core, t, started: started, commands: &commands)
            if let whole, let reduced { try recordGather(core, reduced, t, into: whole, commands: &commands) }
        }

        // List 3, colours, crop, upright, blocks.
        var f = Params()
        f.rect(core.region)
        f.ivec2(origin.x + core.region.x - region.x, origin.y + core.region.y - region.y)
        f.ivec2(developer.facts.width, developer.facts.height)
        let crop = developer.crop
        f.ivec4(crop.x, crop.y, crop.width, crop.height)
        f.ivec4(work.x, work.y, w, h)
        f.int(k)
        f.int(developer.facts.orientation)
        f.int(plan.count)
        f.int(plan.before)
        f.int(plan.lens != nil ? 1 : 0)
        f.int(plan.warpKind)
        f.int(plan.reciprocal ? 1 : 0)
        f.int(plan.terms)
        let residual = plan.lens?.residual ?? [false, false, false]
        f.ivec4(residual[0] ? 1 : 0, residual[1] ? 1 : 0, residual[2] ? 1 : 0, 0)
        f.mat3(values.output.map(Double.init))
        // The shared warp whenever the file has one: the gain table map lies on the picture it
        // corrects, whether or not lens corrections split it here.
        if let lens = plan.lens ?? developer.lens {
            let shared = lens.shared
            f.vec4([shared.centre.x, shared.centre.y, shared.radius, 0])
            f.vec4(shared.radial)
            f.vec4(shared.tangential)
            let frame = lens.warp.frame(width: area.width, height: area.height, pixelAspect: lens.pixelAspect)
            f.vec4([frame.cx, frame.cy, frame.m, frame.scaleV])
        } else {
            f.vec4([0, 0, 1, 0])
            f.vec4([1, 0, 0, 0])
            f.vec4([0, 0, 0, 0])
            f.vec4([0, 0, 1, 1])
        }
        if let map = plan.map {
            f.ivec4(1, map.pointsV, map.pointsH, map.pointsN)
            f.ivec2(plan.mapFirst, developer.lens != nil ? 1 : 0)
            f.vec4([map.spacingV, map.spacingH, map.originV, map.originH])
            f.vec4(map.inputWeights[0], map.inputWeights[1], map.inputWeights[2], map.inputWeights[3])
            f.vec4(map.inputWeights[4], map.gamma, Float(area.width), Float(area.height))
        } else {
            f.ivec4(0, 1, 1, 1)
            f.ivec2(0, 0)
            f.vec4([1, 1, 0, 0])
            f.vec4([0, 0, 0, 0])
            f.vec4([0, 1, 1, 1])
        }
        let s = workingScale
        let first = (x: blockOrigin.x + core.blocks.x * s - work.x, y: blockOrigin.y + core.blocks.y * s - work.y)
        if let carried {
            f.ivec4(2, s, 0, 0)
            f.ivec4(blockOrigin.x - work.x, blockOrigin.y - work.y, 0, 0)
            f.vec4(carried.ratio.x, carried.ratio.y, carried.ratio.z, 0)
        } else if reduced != nil {
            f.ivec4(keepsDetail ? 3 : 1, s, first.x, first.y)
            f.ivec4(0, 0, 0, 0)
            f.vec4(1, 1, 1, 0)
        } else {
            f.ivec4(0, 1, 0, 0)
            f.ivec4(0, 0, 0, 0)
            f.vec4(1, 1, 1, 0)
        }
        let blocks = reduced ?? t.dummy
        let change = carried?.change ?? (reduced != nil && keepsDetail ? t.start! : t.dummy)
        commands.dispatch(
            try RawKernels.kernel(gpu, "finish"), width: core.region.width, height: core.region.height,
            [.params(f), .texture(t.picture), .buffer(ops), .buffer(numbers), .storage(target), .texture(blocks), .texture(change)])
    }

    /// The work area's picture as it reaches the noise reduction, into `t.picture`: white balanced,
    /// its clipped photosites reconstructed, demosaiced (RawDeveloper.demosaiced).
    /// With `start` (a Bayer picture whose noise reduction runs), the reduction's first step is made
    /// with the demosaic's last (noise_start.wgsl): the work area's blocks `blocks` (in working
    /// blocks) into `t.start`, the pixels stored only when `keep` (a later step reads them). Returns
    /// whether it was. When the colour is reduced inside the demosaic (`colourInDemosaic`), its
    /// red and blue come from the whole picture's reduced cells too (RawDeveloper.reduced); with
    /// `whole` the first state's trusted blocks and the trusted cells go straight into the whole
    /// picture's (only then).
    @discardableResult
    private func recordDevelop(
        _ work: RawRect, _ t: RawTextures, start blocks: RawRect? = nil, keep: Bool = true, into whole: WholeInto? = nil,
        commands: inout Commands
    ) throws -> Bool {
        guard let m = try recordGreen(work, t, commands: &commands) else { return false }
        let w = work.width, h = work.height
        let d = m.params, mw = m.width, mh = m.height
        let mosaic = t.mosaic!, green = t.green!, sums = t.sums!, colours = t.colours!
        if colourInDemosaic, let blocks, let start = t.start, let reduced = t.reducedColours {
            // The colour's fine levels inside the demosaic (NoiseReduction.DemosaicColour.reduced),
            // on the work area's cells picture, in `start` until the demosaic's last step: the cells
            // from the area's first photosite (even) to its last whole cell, or the picture's last.
            let first = (work.x / 2, work.y / 2)
            let last = (work.maxX == area.width ? colourCells.width : work.maxX / 2, work.maxY == area.height ? colourCells.height : work.maxY / 2)
            let size = (last.0 - first.0, last.1 - first.1)
            let red = pattern.firstIndex(of: 0) ?? 0, blue = pattern.firstIndex(of: 2) ?? 3
            var c = Params()
            c.ivec2(first.0, first.1)
            c.ivec2(size.0, size.1)
            c.ivec2(first.0, first.1)
            c.ivec2(red & 1, red >> 1)
            c.ivec2(blue & 1, blue >> 1)
            if let kept = whole?.cells {
                // The cells this area makes as the whole picture's would be, for the colour's
                // coarse levels, written into the whole cells picture too.
                c.ivec2(kept.rect.x, kept.rect.y)
                c.ivec2(kept.rect.maxX, kept.rect.maxY)
                commands.dispatch(
                    try RawKernels.kernel(gpu, "demosaic_cells", entry: "kept"), width: size.0, height: size.1,
                    [.params(d), .texture(mosaic), .texture(green), .storage(start), .params(c), .storage(kept.texture)])
            } else {
                c.ivec2(0, 0)
                c.ivec2(0, 0)
                commands.dispatch(
                    try RawKernels.kernel(gpu, "demosaic_cells"), width: size.0, height: size.1,
                    [.params(d), .texture(mosaic), .texture(green), .storage(start), .params(c)])
            }
            let (_, chroma, chromaSums) = try recordLevels(
                cellsFineScale, start: start, t, size: size, origin: first, luma: false, chroma: true, whole: (colourCells.width, colourCells.height),
                commands: &commands)
            // Both sets of differences, then the pixels' luminance from the plain ones and their
            // colour from the reduced (at scale 1).
            c = Params()
            c.ivec2(area.width, area.height)
            c.ivec2(first.0, first.1)
            commands.dispatch(
                try RawKernels.kernel(gpu, "demosaic_colour", entry: "reduced"), width: mw, height: mh,
                [.params(d), .texture(mosaic), .texture(green), .storage(colours), .texture(chroma), .texture(chromaSums), .storage(reduced), .params(c)])
            let k = keptParams(blocks, whole)
            commands.dispatch(
                try RawKernels.kernel(gpu, "demosaic_rgb", entry: "reduced", format: RawWork.noiseStates), width: blocks.width, height: blocks.height,
                [.params(d), .texture(mosaic), .texture(green), .texture(colours), .texture(sums), .storage(t.picture), .storage(whole?.start ?? start),
                 .params(blockParams(blocks, work: work, keep: keep)), .params(k), .texture(reduced)])
            return true
        }
        commands.dispatch(try RawKernels.kernel(gpu, "demosaic_colour"), width: mw, height: mh, [.params(d), .texture(mosaic), .texture(green), .storage(colours)])
        if let blocks, let start = t.start {
            commands.dispatch(
                try RawKernels.kernel(gpu, "demosaic_rgb", entry: "blocked", format: RawWork.noiseStates), width: blocks.width * workingScale,
                height: blocks.height * workingScale,
                [.params(d), .texture(mosaic), .texture(green), .texture(colours), .texture(sums), .storage(t.picture), .storage(whole?.start ?? start),
                 .params(blockParams(blocks, work: work, keep: keep)), .params(keptParams(blocks, whole))])
            return true
        }
        precondition(whole == nil, "Only a demosaic that makes the first state writes into the whole picture's")
        commands.dispatch(
            try RawKernels.kernel(gpu, "demosaic_rgb", format: RawWork.noiseStates), width: w, height: h,
            [.params(d), .texture(mosaic), .texture(green), .texture(colours), .texture(sums), .storage(t.picture)])
        return false
    }

    /// demosaic_rgb.wgsl's `Kept`: the first state into the work area's own `start` (all of it), or
    /// only its trusted blocks into the whole picture's (no copy after).
    private func keptParams(_ blocks: RawRect, _ whole: WholeInto?) -> Params {
        var k = Params()
        if let whole {
            k.ivec2(whole.trusted.x - blocks.x, whole.trusted.y - blocks.y)
            k.ivec2(whole.trusted.maxX - blocks.x, whole.trusted.maxY - blocks.y)
            k.ivec2(blocks.x, blocks.y)
        } else {
            k.ivec2(0, 0)
            k.ivec2(blocks.width, blocks.height)
            k.ivec2(0, 0)
        }
        return k
    }

    /// demosaic_rgb.wgsl's `Blocks`: the work area's blocks `blocks` (in working blocks).
    private func blockParams(_ blocks: RawRect, work: RawRect, keep: Bool) -> Params {
        var b = Params()
        b.ivec4(workingScale, blockOrigin.x + blocks.x * workingScale - work.x, blockOrigin.y + blocks.y * workingScale - work.y, keep ? 1 : 0)
        b.ivec2(blocks.width, blocks.height)
        b.ivec2(work.width, work.height)
        b.float(values.reduction.blueDetailWeight)
        return b
    }

    /// A Bayer work area's mosaic as the demosaic works on it: the demosaic's numbers
    /// (demosaic_params.wgsl), and its size with the margins it has at the sensor's edges.
    private struct Mosaic {
        var params: Params
        var width: Int
        var height: Int
    }

    /// The work area white balanced and its clipped photosites reconstructed (a Bayer mosaic into
    /// `t.mosaic`, three planes into `t.picture`), and a mosaic's demosaic as far as green at every
    /// photosite (`t.green`, on the demosaic's curve). Returns the mosaic's numbers; nil for three
    /// planes.
    private func recordGreen(_ work: RawRect, _ t: RawTextures, commands: inout Commands) throws -> Mosaic? {
        let w = work.width, h = work.height
        let balance = values.balance

        // The highlight field's fine sums over the cells this work area reads.
        var fine = t.dummy
        var fineOrigin = (x: 0, y: 0)
        if let rects = fieldRects(work), let votes = t.votes, let rows = t.rows, let fineTexture = t.fine {
            var p = field.params(origin: (rects.votes.x, rects.votes.y), extent: (rects.votes.width, rects.votes.height))
            commands.dispatch(try RawKernels.kernel(gpu, "field", entry: "votes"), width: rects.votes.width, height: rects.votes.height, [
                .params(p), .texture(upload.sensor), .buffer(upload.clips), .storage(votes),
            ])
            p = Params()
            p.ivec2(cells.width, cells.height)
            p.ivec2(rects.votes.x, rects.votes.y)
            p.ivec2(rects.cells.x, rects.votes.y)
            p.ivec2(rects.cells.width, rects.votes.height)
            p.int(fineReach)
            commands.dispatch(try RawKernels.kernel(gpu, "field_blur", entry: "rows"), width: rects.cells.width, height: rects.votes.height, [
                .params(p), .texture(votes), .buffer(fineWeights), .storage(rows),
            ])
            p = Params()
            p.ivec2(cells.width, cells.height)
            p.ivec2(rects.cells.x, rects.votes.y)
            p.ivec2(rects.cells.x, rects.cells.y)
            p.ivec2(rects.cells.width, rects.cells.height)
            p.int(fineReach)
            commands.dispatch(try RawKernels.kernel(gpu, "field_blur", entry: "columns"), width: rects.cells.width, height: rects.cells.height, [
                .params(p), .texture(rows), .buffer(fineWeights), .storage(fineTexture),
            ])
            fine = fineTexture
            fineOrigin = (rects.cells.x, rects.cells.y)
        }

        // Interior tiles already have real neighbours. At a sensor edge
        // repeat the outer Bayer pair before any of the interpolation steps.
        let pad = bayer ? Demosaic.reach : 0
        let left = work.x == 0 ? pad : 0, top = work.y == 0 ? pad : 0
        let mw = w + left + (work.maxX == area.width ? pad : 0)
        let mh = h + top + (work.maxY == area.height ? pad : 0)

        // White balance and highlights.
        var p = Params()
        p.ivec4(work.x - left, work.y - top, mw, mh)
        p.ivec2(area.width, area.height)
        p.ivec2(cells.width, cells.height)
        let coarse = upload.coarse
        p.ivec2(coarse?.width ?? 1, coarse?.height ?? 1)
        p.ivec2(fineOrigin.x, fineOrigin.y)
        p.int(bayer ? 1 : 3)
        p.int(fine === t.dummy ? 0 : 1)
        p.ivec4(pattern[0], pattern[1], pattern[2], pattern[3])
        p.vec4(balance[0], balance[1], balance[2], 0)
        p.vec4(log(1 / balance[0]), log(1 / balance[2]), Highlights.neutralWeight, Float(Highlights.coarseBlock))
        p.float(Highlights.tintCost)
        let highlighted = bayer ? t.mosaic! : t.picture
        commands.dispatch(
            try RawKernels.kernel(gpu, "highlights", entry: bayer ? "mosaic" : "pixels", format: bayer ? .r32Float : .rgba32Float), width: mw, height: mh,
            [.params(p), .texture(upload.sensor), .buffer(upload.clips), .texture(fine), .texture(coarse ?? t.dummy), .storage(highlighted)])

        // Demosaic, steps 1 to 3.
        guard bayer else { return nil }
        var d = Params()
        d.ivec2(mw, mh)
        d.ivec2(work.x - left, work.y - top)
        d.ivec4(pattern[0], pattern[1], pattern[2], pattern[3])
        d.vec2(values.knee, values.knee.squareRoot())
        d.vec2(values.greenBlend.x, values.greenBlend.y)
        d.vec4(values.noise.scale.x, values.noise.offset.x, values.noise.scale.z, values.noise.offset.z)
        d.ivec4(left, top, w, h)
        let mosaic = t.mosaic!, differences = t.differences!, sums = t.sums!, green = t.green!
        commands.dispatch(try RawKernels.kernel(gpu, "demosaic_differences"), width: mw, height: mh, [.params(d), .texture(mosaic), .storage(differences)])
        commands.dispatch(try RawKernels.kernel(gpu, "demosaic_sums"), width: mw, height: mh, [.params(d), .texture(differences), .storage(sums)])
        commands.dispatch(
            try RawKernels.kernel(gpu, "demosaic_green"), width: mw, height: mh, [.params(d), .texture(mosaic), .texture(differences), .texture(sums), .storage(green)])
        return Mosaic(params: d, width: mw, height: mh)
    }

    // MARK: Noise reduction

    /// A part of the noise reduction's small picture (NoiseReductionPicture.small): whole blocks of
    /// it, the work area they are made from, and that in working blocks.
    struct SmallPart {
        var blocks: RawRect
        var work: RawRect
        var working: RawRect
    }

    /// The small picture's blocks, in working blocks: 4 / w, so 4 × 4 pixels of the active area.
    var smallFactor: Int { NoiseReduction.coarseFactor / workingScale }

    /// The small picture's size: the working picture in blocks of `smallFactor`.
    var smallSize: (width: Int, height: Int) {
        let f = smallFactor
        return ((working.width + f - 1) / f, (working.height + f - 1) / f)
    }

    /// The small picture cut into parts whose work areas hold at most about `mostPixels` pixels each.
    func smallParts(mostPixels: Int) -> [SmallPart] {
        let f = smallFactor, w = workingScale
        // A whole number of blocks, so that each part's pyramid halves on the whole picture's blocks.
        let reach = NoiseReduction.smallReach(w) + ((bayer ? Demosaic.reach : 0) + (colourInDemosaic ? RawWork.colourReach : 0) + w - 1) / w
        let margin = (reach + f - 1) / f * f
        let side = max(Int(Double(mostPixels).squareRoot()) - 2 * margin * w, 256)
        let small = smallSize
        let blocks = max(1, side / NoiseReduction.coarseFactor)
        let across = (small.width + blocks - 1) / blocks, down = (small.height + blocks - 1) / blocks
        let bw = (small.width + across - 1) / across, bh = (small.height + down - 1) / down
        var out: [SmallPart] = []
        for j in 0..<down {
            for i in 0..<across {
                let x = i * bw, y = j * bh
                let part = RawRect(x: x, y: y, width: min(bw, small.width - x), height: min(bh, small.height - y))
                guard part.width > 0, part.height > 0 else { continue }
                let left = max(0, x * f - margin), top = max(0, y * f - margin)
                let right = min(working.width, part.maxX * f + margin), bottom = min(working.height, part.maxY * f + margin)
                let used = RawRect(x: left, y: top, width: right - left, height: bottom - top)
                out.append(SmallPart(blocks: part, work: pixels(of: used), working: used))
            }
        }
        return out
    }

    // MARK: The colour inside the demosaic

    /// Work areas whose green makes the whole cells picture when the cores don't
    /// (`recordWholeCells`): each writes the cells `cells`, from their photosites and the demosaic's
    /// reach around them.
    func cellAreas(mostPixels: Int) -> [(work: RawRect, cells: RawRect)] {
        let size = colourCells, side = Int(Double(mostPixels).squareRoot())
        // Green at a photosite is the same in any work area that holds the demosaic's reach around it.
        let reach = Demosaic.reach
        var areas: [(work: RawRect, cells: RawRect)] = []
        let cellSide = max((side - 2 * reach) / 2, 128)
        func pieces(_ length: Int) -> [Range<Int>] {
            let count = max(1, (length + cellSide - 1) / cellSide), each = (length + count - 1) / count
            return stride(from: 0, to: length, by: each).map { $0..<min(length, $0 + each) }
        }
        for ys in pieces(size.height) {
            for xs in pieces(size.width) {
                let x0 = max(0, 2 * xs.lowerBound - reach), y0 = max(0, 2 * ys.lowerBound - reach)
                let x1 = min(area.width, 2 * xs.upperBound + reach), y1 = min(area.height, 2 * ys.upperBound + reach)
                areas.append((RawRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), RawRect(x: xs.lowerBound, y: ys.lowerBound, width: xs.count, height: ys.count)))
            }
        }
        return areas
    }

    /// The cells a core's development makes as the whole picture's are (its trusted photosites
    /// `rect`, even at its first and, but at the picture's edge, its last): the cells whose
    /// photosites all lie there.
    private func cells(of rect: RawRect) -> RawRect {
        let x0 = (rect.x + 1) / 2, y0 = (rect.y + 1) / 2
        let x1 = rect.maxX >= area.width ? colourCells.width : rect.maxX / 2, y1 = rect.maxY >= area.height ? colourCells.height : rect.maxY / 2
        return RawRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    /// The whole cells picture (scratch), for the colour's coarse levels.
    private func wholeCells() throws -> Texture {
        try RawTextures.scratch("noise cells", gpu: gpu, width: colourCells.width, height: colourCells.height, format: RawWork.noiseStates)
    }

    /// The whole cells picture from `areas` (`cellAreas`), each area's green made for it alone.
    private func recordWholeCells(_ areas: [(work: RawRect, cells: RawRect)], _ t: RawTextures, into whole: Texture, commands: inout Commands) throws {
        let red = pattern.firstIndex(of: 0) ?? 0, blue = pattern.firstIndex(of: 2) ?? 3
        for area in areas {
            guard let m = try recordGreen(area.work, t, commands: &commands) else { throw GPUError.invalid("a three-plane picture has no cells") }
            var c = Params()
            c.ivec2(area.cells.x, area.cells.y)
            c.ivec2(area.cells.width, area.cells.height)
            c.ivec2(0, 0)
            c.ivec2(red & 1, red >> 1)
            c.ivec2(blue & 1, blue >> 1)
            c.ivec2(0, 0)
            c.ivec2(0, 0)
            commands.dispatch(
                try RawKernels.kernel(gpu, "demosaic_cells"), width: area.cells.width, height: area.cells.height,
                [.params(m.params), .texture(t.mosaic!), .texture(t.green!), .storage(whole), .params(c)])
        }
    }

    /// The colour's coarse levels on the whole (unreduced) cells picture
    /// (NoiseReduction.DemosaicColour.correction): its small picture, in blocks of four photosites as
    /// the luminance's is, and what the levels take from it, into a scratch texture of the
    /// correction's size.
    private func recordCellsCorrection(_ whole: Texture, _ t: RawTextures, commands: inout Commands) throws -> Texture {
        let size = colourCells, states = RawWork.noiseStates
        let half = ((size.width + 1) / 2, (size.height + 1) / 2)
        let halved = try RawTextures.scratch("noise cells pyramid", gpu: gpu, width: half.0, height: half.1, format: states)
        var p = Params()
        p.ivec2(size.width, size.height)
        p.ivec2(half.0, half.1)
        commands.dispatch(
            try RawKernels.kernel(gpu, "noise_halve", format: states), width: (half.0 + 1) / 2, height: (half.1 + 1) / 2,
            [.params(p), .texture(whole), .storage(halved)])
        let smallSize = self.smallSize
        precondition(smallSize.width == half.0 && smallSize.height == half.1, "the cells' small picture is the luminance's size")
        let small = try RawTextures.scratch("noise cells small picture", gpu: gpu, width: smallSize.width, height: smallSize.height, format: states)
        p = Params()
        p.ivec2(0, 0)
        p.ivec2(half.0, half.1)
        p.ivec2(0, 0)
        p.ivec2(smallSize.width, smallSize.height)
        commands.dispatch(
            try RawKernels.kernel(gpu, "noise_small"), width: smallSize.width, height: smallSize.height, [.params(p), .texture(halved), .storage(small)])
        let correction = try RawTextures.scratch("noise cells correction", gpu: gpu, width: smallSize.width, height: smallSize.height, format: states)
        try recordCoarse(small, into: correction, cellsCoarseScale, size: smallSize, luma: false, chroma: true, t, commands: &commands)
        return correction
    }

    /// The colour's levels on the cells picture (NoiseReduction.DemosaicColour): the fine levels of
    /// taps 2 and 4 pixels apart, at taps 1 and 2 cells apart, the second on its lattice, with the
    /// cells' own noise factors (Tables.sites).
    private var cellsFineScale: NoiseScale {
        let r = values.reduction, tables = NoiseReduction.Tables.sites, n = NoiseReduction.fineLevels
        return NoiseScale(
            levels: n - 1, detail: tables.detail, difference: tables.difference, lumaBars: Array(r.lumaBars[1..<n]), lumaRange: r.lumaRange,
            lumaPower: r.lumaPower, chromaBars: Array(r.chromaBars[1..<n]), chromaRangeLuma: r.chromaRangeLuma, chromaRangeColour: r.chromaRangeColour,
            chromaPower: r.chromaPower, finest: false, lattices: true)
    }

    /// Its coarse levels, on the cells' small picture.
    private var cellsCoarseScale: NoiseScale {
        let r = values.reduction, tables = NoiseReduction.Tables.sites, n = NoiseReduction.fineLevels
        return NoiseScale(
            levels: NoiseReduction.coarseLevels, detail: tables.coarseDetail, difference: tables.coarseDifference, lumaBars: Array(r.lumaBars[n...]),
            lumaRange: r.lumaCoarseRange, lumaPower: r.lumaCoarsePower, chromaBars: Array(r.chromaBars[n...]), chromaRangeLuma: r.chromaCoarseRangeLuma,
            chromaRangeColour: r.chromaCoarseRangeColour, chromaPower: r.chromaCoarsePower, finest: false, lattices: false)
    }

    /// Where a cell's R − G and B − G were sampled from its middle, in photosites
    /// (NoiseReduction.DemosaicColour.shifts): noise_join moves their coarse correction there.
    private var colourShifts: SIMD4<Float> {
        let red = pattern.firstIndex(of: 0) ?? 0, blue = pattern.firstIndex(of: 2) ?? 3
        func at(_ k: Int) -> SIMD2<Float> { SIMD2(Float(k & 1) - 0.5, Float(k >> 1) - 0.5) }
        return SIMD4(at(red).x, at(red).y, at(blue).x, at(blue).y)
    }

    /// Makes the textures `cores` need and, when the noise reduction runs, finds its coarse levels'
    /// correction: the one the upload keeps for these settings, or one made now into `commands`
    /// (from the small picture kept for this demosaic, or one made now too).
    func prepare(for cores: [Core], mostPixels: Int, commands: inout Commands) throws {
        preparing = DispatchTime.now().uptimeNanoseconds
        let works = cores.map(\.work)
        guard reducesLuma || reducesChroma else { return try self.makeTextures(for: works) }
        func key(_ v: RawDeveloper.Values, _ reduction: NoiseReduction.Parameters?, carried: Bool = false) -> RawUpload.NoiseKey {
            RawUpload.NoiseKey(
                balance: v.balance, knee: v.knee, greenBlend: v.greenBlend, reduction: reduction, scale: workingScale,
                origin: [blockOrigin.x, blockOrigin.y], carried: carried, colour: colourInDemosaic ? v.reduction : nil)
        }
        // The coarse levels are made with the values they are made at (`small`, else the
        // development's own) and kept for them; carried to this balance, kept for it too.
        let made = self.small ?? values
        let madeKey = key(made, made.reduction), ownKey = key(values, values.reduction, carried: self.small != nil)
        // Cores holding only the luminance's reach start from the whole picture's first state,
        // made apart whether or not the correction is kept.
        let starts = coresFromWhole ? developAreas(mostPixels: mostPixels) : []
        if let found = upload.kept(ownKey) {
            correction = found
            try makeTextures(for: works + starts.map(\.work))
            if !starts.isEmpty, let t = textures { try recordWholeStart(starts, t, commands: &commands) }
            return
        }
        var base = self.small == nil ? nil : upload.kept(madeKey)
        let smallKey = key(made, nil)
        // With the colour inside the demosaic its coarse levels need the whole cells picture, made
        // with the small picture.
        let kept = base == nil && !colourInDemosaic ? upload.kept(smallKey) : nil
        // Made from the cores' own development when they cover the whole picture and develop it
        // with these values (each work area demosaiced once); else from parts of its own.
        let fromCores = base == nil && kept == nil && self.small == nil ? (coresFromWhole ? starts : trusted(cores)) : nil
        let parts = base == nil && kept == nil && fromCores == nil ? smallParts(mostPixels: mostPixels) : []
        let cellAreas = colourInDemosaic && base == nil && fromCores == nil ? cellAreas(mostPixels: mostPixels) : []
        try makeTextures(for: works + parts.map(\.work) + cellAreas.map(\.work) + starts.map(\.work), covering: smallSize)
        texturesMade = DispatchTime.now().uptimeNanoseconds
        guard let t = textures else { throw GPUError.invalid("a raw development recorded before its textures were made") }
        if base == nil {
            // Made with the values they are made at: their balance, demosaic, highlight field and noise.
            let maker = self.small == nil ? self : try RawWork(gpu: gpu, upload: upload, developer: developer, values: made, plan: plan, k: k)
            maker.textures = t
            let small: Texture
            let cells = colourInDemosaic ? try wholeCells() : nil
            if let kept {
                small = kept
            } else {
                small = try gpu.texture(width: smallSize.width, height: smallSize.height, format: RawWork.noiseStates, label: "raw noise small picture")
                if let fromCores {
                    try recordWholeStart(fromCores, t, cells: cells, commands: &commands)
                    try recordSmallFromWhole(into: small, commands: &commands)
                } else {
                    for part in parts { try maker.recordSmall(part, into: small, t, commands: &commands) }
                    if let cells { try recordWholeCells(cellAreas, t, into: cells, commands: &commands) }
                }
                upload.keep(small, for: smallKey)
            }
            let c = try gpu.texture(width: smallSize.width, height: smallSize.height, format: RawWork.noiseStates, label: "raw noise correction")
            if let cells {
                // The luminance's coarse correction from the demosaiced picture, the colour's from
                // the cells (NoiseReduction.demosaiced).
                let colour = try recordCellsCorrection(cells, t, commands: &commands)
                var luma = colour
                if reducesLuma {
                    luma = try RawTextures.scratch("noise luminance correction", gpu: gpu, width: smallSize.width, height: smallSize.height, format: RawWork.noiseStates)
                    try recordCoarse(small, into: luma, t, commands: &commands)
                }
                var p = Params()
                p.ivec2(smallSize.width, smallSize.height)
                let shifts = colourShifts
                p.vec4(shifts.x, shifts.y, shifts.z, shifts.w)
                commands.dispatch(
                    try RawKernels.kernel(gpu, "noise_join"), width: smallSize.width, height: smallSize.height, [.params(p), .texture(luma), .texture(colour), .storage(c)])
            } else {
                try maker.recordCoarse(small, into: c, t, commands: &commands)
            }
            upload.keep(c, for: madeKey)
            base = c
        }
        guard let base else { return }
        guard self.small != nil else {
            correction = base
            return
        }
        let carried = try gpu.texture(width: smallSize.width, height: smallSize.height, format: RawWork.noiseStates, label: "raw noise carried correction")
        var p = Params()
        p.ivec2(smallSize.width, smallSize.height)
        p.vec4(values.balance[0] / made.balance[0], values.balance[1] / made.balance[1], values.balance[2] / made.balance[2], 0)
        commands.dispatch(
            try RawKernels.kernel(gpu, "noise_carry"), width: smallSize.width, height: smallSize.height, [.params(p), .texture(base), .storage(carried)])
        upload.keep(carried, for: ownKey)
        correction = carried
    }

    /// The noise reduction's numbers for one step (noise_params.wgsl).
    private struct NoiseStep {
        var spacing = 1
        var flags = 0
        var range: Float = 0
        var colourRange: Float = 0
        var bar: Float = 0
        var amount: Float = 0
        var power: Float = 1
        var a = SIMD4<Float>.zero
        var b = SIMD4<Float>.zero
        var c = SIMD4<Float>.zero
        var d = SIMD4<Float>.zero
        var e = SIMD4<Float>.zero
        var f = SIMD4<Float>.zero
        /// The lattice steps' places (noise_params.wgsl's `lattice`).
        var lattice = SIMD4<Int32>.zero
    }

    /// One scale of the noise reduction: its levels and their numbers.
    private struct NoiseScale {
        var levels: Int
        var detail: [[SIMD3<Float>]]
        var difference: [[SIMD3<Float>]]
        var lumaBars: [Float]
        var lumaRange: Float
        var lumaPower: Float
        var chromaBars: [Float]
        var chromaRangeLuma: Float
        var chromaRangeColour: Float
        var chromaPower: Float
        /// Whether the finest luminance level weighs each pixel by its own noise (a Bayer picture's
        /// fine levels).
        var finest: Bool
        /// Whether the levels after the first are made on their lattices, every 2^j-th pixel and
        /// the last (the fine levels: NoiseReductionPicture.Lattice), and brought to every pixel.
        var lattices: Bool
    }

    /// NoiseReductionPicture.reduceFine's numbers at the working scale: the fine levels from
    /// NoiseReduction.firstLevel on.
    private var fineScale: NoiseScale {
        let r = values.reduction, tables = NoiseReduction.Tables.for(bayer: bayer, scale: workingScale), n = NoiseReduction.fineLevels
        let first = NoiseReduction.firstLevel(workingScale)
        return NoiseScale(
            levels: n - first, detail: tables.detail, difference: tables.difference, lumaBars: Array(r.lumaBars[first..<n]), lumaRange: r.lumaRange,
            lumaPower: r.lumaPower, chromaBars: Array(r.chromaBars[first..<n]), chromaRangeLuma: r.chromaRangeLuma, chromaRangeColour: r.chromaRangeColour,
            chromaPower: r.chromaPower, finest: bayer && first == 0, lattices: true)
    }

    /// NoiseReductionPicture.coarse's numbers.
    private var coarseScale: NoiseScale {
        let r = values.reduction, tables = NoiseReduction.Tables.for(bayer: bayer, scale: workingScale), n = NoiseReduction.fineLevels
        return NoiseScale(
            levels: NoiseReduction.coarseLevels, detail: tables.coarseDetail, difference: tables.coarseDifference, lumaBars: Array(r.lumaBars[n...]),
            lumaRange: r.lumaCoarseRange, lumaPower: r.lumaCoarsePower, chromaBars: Array(r.chromaBars[n...]), chromaRangeLuma: r.chromaCoarseRangeLuma,
            chromaRangeColour: r.chromaCoarseRangeColour, chromaPower: r.chromaCoarsePower, finest: false, lattices: false)
    }

    /// `work`: the work area the step's picture comes from (pixels), for the steps that read or
    /// write its pixels; `origin` is then its first working block.
    private func noiseParams(size: (Int, Int), origin: (Int, Int), _ s: NoiseStep, work: RawRect? = nil) -> Params {
        var p = Params()
        p.ivec2(size.0, size.1)
        p.ivec2(origin.0, origin.1)
        p.ivec4(sites[0], sites[1], sites[2], sites[3])
        p.int(s.spacing)
        p.int(s.flags)
        p.float(s.range)
        p.float(s.colourRange)
        p.float(s.bar)
        p.float(s.amount)
        p.float(s.power)
        let model = values.noise
        p.vec4(model.scale.x, model.scale.y, model.scale.z, 0)
        p.vec4(model.offset.x, model.offset.y, model.offset.z, 0)
        for v in [s.a, s.b, s.c, s.d, s.e, s.f] { p.vec4(v.x, v.y, v.z, v.w) }
        let w = workingScale
        if let work {
            p.ivec4(w, blockOrigin.x + origin.0 * w - work.x, blockOrigin.y + origin.1 * w - work.y, 0)
            p.ivec2(work.width, work.height)
        } else {
            p.ivec4(w, 0, 0, 0)
            p.ivec2(size.0, size.1)
        }
        p.ivec4(Int(s.lattice.x), Int(s.lattice.y), Int(s.lattice.z), Int(s.lattice.w))
        return p
    }

    /// The fine levels' lattices (NoiseReductionPicture.Lattice) on a work area of `size` blocks
    /// from `origin` of a picture of `whole` blocks, in places along each axis: every second block of the area and every fourth
    /// (its first is on both: `cores` starts areas on multiples of 4), and the whole picture's
    /// last, which a lattice has a place for past the last of its step when the area reaches the
    /// picture's edge.
    private func latticePlaces(size: (Int, Int), origin: (Int, Int), whole: (width: Int, height: Int)) -> (one: (Int, Int), two: (Int, Int)) {
        func next(_ n: Int, edge: Bool) -> Int { edge ? n / 2 + 1 : (n - 1) / 2 + 1 }
        let ex = origin.0 + size.0 >= whole.width, ey = origin.1 + size.1 >= whole.height
        let one = (next(size.0, edge: ex), next(size.1, edge: ey))
        return (one, (next(one.0, edge: ex), next(one.1, edge: ey)))
    }

    private static func vector(_ v: SIMD3<Float>) -> SIMD4<Float> { SIMD4(v.x, v.y, v.z, 0) }

    /// The noise reduction's steps that read their taps from lattice tiles in workgroup memory
    /// (noise_params.wgsl); the others read them straight from the textures.
    static let tiled: Set<String> = ["noise_luma_finest"]

    /// The invocations a tiled step runs over a picture of `size` at `spacing` with: one 16 × 16
    /// workgroup for each phase of the spacing's lattice in each square of 16 · spacing pixels.
    static func lattice(_ size: (Int, Int), spacing: Int) -> (Int, Int) {
        let square = 16 * spacing
        return ((size.0 + square - 1) / square * square, (size.1 + square - 1) / square * square)
    }

    /// The fine levels of NoiseReduction.apply on the work area's picture (in `t.picture`) at the
    /// working scale, and the coarse levels' correction added: written back into `t.picture` at
    /// scale 1 (returns nil); at a working scale, what changes in each block, which each of its
    /// pixels receives, into the colour level's texture (free once the levels are done), returned.
    private func recordNoise(_ core: Core, _ t: RawTextures, started: Bool, commands: inout Commands) throws -> Texture? {
        let work = core.work
        let size = (core.blocks.width, core.blocks.height), origin = (core.blocks.x, core.blocks.y)
        let start = t.start!
        if !started {
            commands.dispatch(
                try RawKernels.kernel(gpu, "noise_start", format: RawWork.noiseStates), width: size.0, height: size.1,
                [.params(noiseParams(size: size, origin: origin, NoiseStep(), work: work)), .texture(t.picture), .storage(start)])
        }
        let (luma, colours, sums) = try recordLevels(
            fineScale, start: start, t, size: size, origin: origin, luma: reducesLuma, chroma: fineChroma, commands: &commands)
        let flags = (reducesLuma ? 1 : 0) | (correction != nil ? 2 : 0) | (fineChroma ? 4 : 0)
        var finish = NoiseStep(flags: flags, amount: values.reduction.jointAmount)
        // A Bayer picture's own pixels (NoiseReduction.demosaiced): the luminance's detail couples
        // with the blue's excess noise.
        if bayer && workingScale == 1 { finish.a.x = values.noise.excessBlueNoise }
        finish.a.y = values.reduction.shadowWeights.x
        finish.a.z = values.reduction.shadowWeights.y
        finish.a.w = values.reduction.blueDetailWeight
        let end = noiseParams(size: size, origin: origin, finish, work: work)
        if workingScale == 1 {
            commands.dispatch(
                try RawKernels.kernel(gpu, "noise_end"), width: size.0, height: size.1,
                [.params(end), .texture(luma), .texture(colours), .texture(correction ?? t.dummy), .storage(t.picture), .texture(start), .texture(sums)])
            return nil
        }
        let change = t.chromaLevel!
        commands.dispatch(
            try RawKernels.kernel(gpu, "noise_end", entry: "spread"), width: size.0, height: size.1,
            [.params(end), .texture(luma), .texture(colours), .texture(correction ?? t.dummy), .storage(change), .texture(start), .texture(sums)])
        return change
    }

    /// The core's change in each block it needs (`Core.needed`) into the whole picture's, where it
    /// is the same as the whole picture's own reduction would make (cores join without seams).
    private func recordGather(_ core: Core, _ reduced: Texture, _ t: RawTextures, into whole: Texture, commands: inout Commands) throws {
        let n = core.needed
        var p = Params()
        p.ivec2(n.width, n.height)
        p.ivec2(n.x - core.blocks.x, n.y - core.blocks.y)
        p.ivec2(n.x, n.y)
        commands.dispatch(
            try RawKernels.kernel(gpu, "noise_gather"), width: n.width, height: n.height, [.params(p), .texture(reduced), .texture(t.start!), .storage(whole)])
    }

    /// A texture for the whole picture's change at the working scale (`record`'s `keeping`).
    func wholeChange() throws -> Texture {
        try gpu.texture(width: working.width, height: working.height, format: RawWork.noiseStates, label: "raw noise whole change")
    }

    /// The key the whole picture's change is kept for.
    var reductionKey: RawUpload.NoiseKey {
        RawUpload.NoiseKey(
            balance: values.balance, knee: values.knee, greenBlend: values.greenBlend, reduction: values.reduction, scale: workingScale,
            origin: [blockOrigin.x, blockOrigin.y])
    }

    /// The core's picture and noise reduction, its change kept into `whole` (no last step: the
    /// development that carries it makes its own).
    func recordReduction(_ core: Core, keeping whole: Texture, commands: inout Commands) throws {
        guard let t = textures else { throw GPUError.invalid("a raw development recorded before its textures were made") }
        let started = try startFromWhole(core, t, commands: &commands) || recordDevelop(core.work, t, start: core.blocks, keep: false, commands: &commands)
        if let reduced = try recordNoise(core, t, started: started, commands: &commands) { try recordGather(core, reduced, t, into: whole, commands: &commands) }
    }

    /// Makes the textures cores need when their noise reduction is carried (none of its own).
    func prepareCarried(for cores: [Core]) throws { try makeTextures(for: cores.map(\.work)) }

    /// A work area developed for the whole picture's first state (`recordWholeStart`): its pixels,
    /// its working blocks, and those of them it makes exactly, which it copies.
    struct StartArea {
        var work: RawRect
        var blocks: RawRect
        var trusted: RawRect
    }

    /// Where a work area developed for the whole picture's first state writes what it makes
    /// exactly (`recordDevelop`): the whole first state and its trusted blocks, and the whole cells
    /// picture and its trusted cells.
    private struct WholeInto {
        var start: Texture
        var trusted: RawRect
        var cells: (texture: Texture, rect: RawRect)?
    }

    /// Work areas of their own for the whole picture's first state, for cores that hold only the
    /// luminance's reach (`coresFromWhole`): the active area cut into pieces of at most about
    /// `mostPixels` with the demosaic's and the colour's reach, each piece's first photosite a
    /// multiple of 4 (its cells' lattice; at working scale 1).
    func developAreas(mostPixels: Int) -> [StartArea] {
        let reach = (Demosaic.reach + RawWork.colourReach + 3) / 4 * 4
        let side = max(Int(Double(mostPixels).squareRoot()) - 2 * reach, 256) / 4 * 4
        func pieces(_ length: Int) -> [Range<Int>] {
            let count = max(1, (length + side - 1) / side), each = ((length + count - 1) / count + 3) / 4 * 4
            return stride(from: 0, to: length, by: each).map { $0..<min(length, $0 + each) }
        }
        var out: [StartArea] = []
        for ys in pieces(area.height) {
            for xs in pieces(area.width) {
                let x0 = max(0, xs.lowerBound - reach), y0 = max(0, ys.lowerBound - reach)
                let work = RawRect(x: x0, y: y0, width: min(area.width, xs.upperBound + reach) - x0, height: min(area.height, ys.upperBound + reach) - y0)
                out.append(StartArea(work: work, blocks: work, trusted: RawRect(x: xs.lowerBound, y: ys.lowerBound, width: xs.count, height: ys.count)))
            }
        }
        return out
    }

    /// Each core's blocks whose first state its own development makes exactly (its blocks less the
    /// demosaic's reach, except at the picture's edges), when together they cover the whole
    /// picture at the working scale; nil when they don't (a region of it, a crop).
    private func trusted(_ cores: [Core]) -> [StartArea]? {
        let reach = ((bayer ? Demosaic.reach : 0) + (colourInDemosaic ? RawWork.colourReach : 0) + workingScale - 1) / workingScale
        // Even with the colour inside the demosaic, so that the cells the cores copy into the whole
        // cells picture tile it (`recordDevelop`).
        let inset = colourInDemosaic ? (reach + 1) & ~1 : reach
        let rects = cores.map { core -> RawRect in
            let b = core.blocks
            let x0 = b.x == 0 ? 0 : b.x + inset, y0 = b.y == 0 ? 0 : b.y + inset
            let x1 = b.maxX >= working.width ? working.width : b.maxX - inset, y1 = b.maxY >= working.height ? working.height : b.maxY - inset
            return RawRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
        }
        // Every cell between the rectangles' edges lies in one of them.
        let xs = Set([0, working.width] + rects.flatMap { [$0.x, $0.maxX] }).filter { $0 <= working.width }.sorted()
        let ys = Set([0, working.height] + rects.flatMap { [$0.y, $0.maxY] }).filter { $0 <= working.height }.sorted()
        for (y0, y1) in zip(ys, ys.dropFirst()) where y1 > y0 {
            for (x0, x1) in zip(xs, xs.dropFirst()) where x1 > x0 {
                guard rects.contains(where: { $0.x <= x0 && x1 <= $0.maxX && $0.y <= y0 && y1 <= $0.maxY }) else { return nil }
            }
        }
        return zip(cores, rects).map { StartArea(work: $0.work, blocks: $0.blocks, trusted: $1) }
    }

    /// Each core's development as far as the noise reduction's first state, its trusted blocks
    /// copied into `wholeStart`.
    private func recordWholeStart(_ areas: [StartArea], _ t: RawTextures, cells: Texture? = nil, commands: inout Commands) throws {
        let whole = try RawTextures.scratch("noise whole start", gpu: gpu, width: working.width, height: working.height, format: RawWork.noiseStates)
        let wholeMade = DispatchTime.now().uptimeNanoseconds
        let states = RawWork.noiseStates
        for area in areas where area.trusted.width > 0 && area.trusted.height > 0 {
            let rect = area.trusted
            // A Bayer demosaic's last step writes the trusted blocks (and with the colour reduced
            // inside it, the trusted cells) into the whole picture's itself.
            let into = bayer ? WholeInto(start: whole, trusted: rect, cells: cells.map { ($0, self.cells(of: pixels(of: rect))) }) : nil
            let started = try recordDevelop(area.work, t, start: area.blocks, keep: false, into: into, commands: &commands)
            if started { continue }
            let size = (area.blocks.width, area.blocks.height)
            commands.dispatch(
                try RawKernels.kernel(gpu, "noise_start", format: states), width: size.0, height: size.1,
                [.params(noiseParams(size: size, origin: (area.blocks.x, area.blocks.y), NoiseStep(), work: area.work)), .texture(t.picture), .storage(t.start!)])
            var p = Params()
            p.ivec2(rect.width, rect.height)
            p.ivec2(rect.x - area.blocks.x, rect.y - area.blocks.y)
            p.ivec2(rect.x, rect.y)
            commands.dispatch(try RawKernels.kernel(gpu, "noise_copy", format: states), width: rect.width, height: rect.height, [.params(p), .texture(t.start!), .storage(whole)])
        }
        wholeStart = whole
        if let trace = GPU.trace {
            let now = DispatchTime.now().uptimeNanoseconds
            func ms(_ a: UInt64, _ b: UInt64) -> UInt64 { b > a ? (b - a) / 1_000_000 : 0 }
            trace(
                "Raw: the coarse levels' picture from \(areas.count) work areas developed once (textures \(ms(preparing, texturesMade)) ms, whole start texture \(ms(texturesMade, wholeMade)) ms, recorded in \(ms(wholeMade, now)) ms)")
        }
    }

    /// The small picture's pyramid (NoiseReductionPicture.small) on the whole picture's first state.
    private func recordSmallFromWhole(into small: Texture, commands: inout Commands) throws {
        guard let whole = wholeStart else { return }
        let states = RawWork.noiseStates
        var source = whole, size = (working.width, working.height)
        for level in 1..<(NoiseReduction.fineLevels - NoiseReduction.firstLevel(workingScale)) {
            let half = ((size.0 + 1) / 2, (size.1 + 1) / 2)
            let output = try RawTextures.scratch("noise pyramid \(level)", gpu: gpu, width: half.0, height: half.1, format: states)
            var p = Params()
            p.ivec2(size.0, size.1)
            p.ivec2(half.0, half.1)
            commands.dispatch(try RawKernels.kernel(gpu, "noise_halve", format: states), width: (half.0 + 1) / 2, height: (half.1 + 1) / 2, [.params(p), .texture(source), .storage(output)])
            source = output
            size = half
        }
        var p = Params()
        p.ivec2(0, 0)
        p.ivec2(size.0, size.1)
        p.ivec2(0, 0)
        p.ivec2(smallSize.width, smallSize.height)
        commands.dispatch(
            try RawKernels.kernel(gpu, "noise_small"), width: smallSize.width, height: smallSize.height, [.params(p), .texture(source), .storage(small)])
    }

    /// The core's first state from `wholeStart` into `t.start`, when there is one and the core's
    /// pixels are not read after the reduction (it writes them at scale 1, and at a working scale
    /// the last step reads only the blocks). Returns whether it was.
    private func startFromWhole(_ core: Core, _ t: RawTextures, commands: inout Commands) throws -> Bool {
        guard let whole = wholeStart, let start = t.start else { return false }
        var p = Params()
        p.ivec2(core.blocks.width, core.blocks.height)
        p.ivec2(core.blocks.x, core.blocks.y)
        p.ivec2(0, 0)
        commands.dispatch(
            try RawKernels.kernel(gpu, "noise_copy", format: RawWork.noiseStates), width: core.blocks.width, height: core.blocks.height,
            [.params(p), .texture(whole), .storage(start)])
        return true
    }

    /// A part of the small picture: the plain à trous after the fine levels of its work area's
    /// picture at the working scale, averaged over its blocks.
    private func recordSmall(_ part: SmallPart, into small: Texture, _ t: RawTextures, commands: inout Commands) throws {
        let work = part.work
        let started = try recordDevelop(work, t, start: part.working, keep: false, commands: &commands)
        let size = (part.working.width, part.working.height), origin = (part.working.x, part.working.y)
        let states = RawWork.noiseStates
        // The pyramid's states go where the levels' will: free until the part's done.
        let start = t.start!, a = t.chromaLevel!, b = t.picture
        if !started {
            commands.dispatch(
                try RawKernels.kernel(gpu, "noise_start", format: states), width: size.0, height: size.1,
                [.params(noiseParams(size: size, origin: origin, NoiseStep(), work: work)), .texture(t.picture), .storage(start)])
        }
        // The pyramid (NoiseReductionPicture.small): halved n − 1 times, alternately into a and b,
        // then the last smoothing into the part's blocks.
        var source = start, sourceSize = size
        for j in 1..<(NoiseReduction.fineLevels - NoiseReduction.firstLevel(workingScale)) {
            let output = j % 2 == 1 ? a : b
            let half = ((sourceSize.0 + 1) / 2, (sourceSize.1 + 1) / 2)
            var p = Params()
            p.ivec2(sourceSize.0, sourceSize.1)
            p.ivec2(half.0, half.1)
            commands.dispatch(try RawKernels.kernel(gpu, "noise_halve", format: states), width: (half.0 + 1) / 2, height: (half.1 + 1) / 2, [.params(p), .texture(source), .storage(output)])
            source = output
            sourceSize = half
        }
        var p = Params()
        p.ivec2(origin.0 / smallFactor, origin.1 / smallFactor)
        p.ivec2(sourceSize.0, sourceSize.1)
        p.ivec2(part.blocks.x, part.blocks.y)
        p.ivec2(part.blocks.width, part.blocks.height)
        commands.dispatch(
            try RawKernels.kernel(gpu, "noise_small"), width: part.blocks.width, height: part.blocks.height, [.params(p), .texture(source), .storage(small)])
    }

    /// The coarse levels on the whole small picture, and what they take away from it into
    /// `correction`.
    private func recordCoarse(_ small: Texture, into correction: Texture, _ t: RawTextures, commands: inout Commands) throws {
        try recordCoarse(small, into: correction, coarseScale, size: smallSize, luma: reducesLuma, chroma: fineChroma, t, commands: &commands)
    }

    /// The coarse levels of `scale` on a small picture of `size`, the luminance's or the colour's or
    /// both.
    private func recordCoarse(
        _ small: Texture, into correction: Texture, _ scale: NoiseScale, size: (width: Int, height: Int), luma: Bool, chroma: Bool, _ t: RawTextures,
        commands: inout Commands
    ) throws {
        let size = (size.width, size.height), origin = (0, 0)
        let (levels, colours, sums) = try recordLevels(scale, start: small, t, size: size, origin: origin, luma: luma, chroma: chroma, commands: &commands)
        commands.dispatch(
            try RawKernels.kernel(gpu, "noise_correction"), width: size.0, height: size.1,
            [.params(noiseParams(size: size, origin: origin, NoiseStep(flags: (luma ? 1 : 0) | (chroma ? 4 : 0)))), .texture(small), .texture(levels),
             .texture(colours), .storage(correction), .texture(sums)])
    }

    /// One scale's levels on a picture as luminance and colour differences (`start`), `size` pixels
    /// from `origin` of the active area: the luminance's levels, then the colour's. Returns the last
    /// luminance state (its level and the details kept; `start` when the luminance is not reduced)
    /// and the last colour state (the differences' level and the details kept, or `start`).
    private func recordLevels(
        _ scale: NoiseScale, start: Texture, _ t: RawTextures, size: (Int, Int), origin: (Int, Int), luma reducesLuma: Bool, chroma reducesChroma: Bool,
        whole: (Int, Int)? = nil, commands: inout Commands
    ) throws -> (luma: Texture, colours: Texture, colourSums: Texture) {
        let r = values.reduction
        let tables = NoiseReduction.Tables.for(bayer: bayer)
        let states = RawWork.noiseStates, levels = RawWork.noiseLevels
        let meansA = t.meansA!, meansB = t.meansB!
        let lumaA = t.lumaA!, lumaB = t.lumaB!, lumaLevel = t.lumaLevel!
        let chromaA = t.chromaA!, chromaB = t.chromaB!, chromaLevel = t.chromaLevel!, energy = t.energy!
        let sumsA = t.chromaSumsA!, sumsB = t.chromaSumsB!
        func dispatch(_ name: String, format: PixelFormat? = nil, second: PixelFormat? = nil, on places: (Int, Int)? = nil, _ step: NoiseStep, _ bindings: [Binding]) throws {
            let grid = places ?? (RawWork.tiled.contains(name) ? RawWork.lattice(size, spacing: step.spacing) : size)
            commands.dispatch(
                try RawKernels.kernel(gpu, name, format: format, second: second), width: grid.0, height: grid.1,
                [.params(noiseParams(size: places ?? size, origin: origin, step))] + bindings)
        }
        // The levels after the first on their lattices (every second block and every fourth):
        // made there, then brought to every pixel by one step for both.
        let lattice = scale.lattices && scale.levels > 1
        let full = lattice ? 1 : scale.levels
        let places = latticePlaces(size: size, origin: origin, whole: whole ?? working)
        let latticeLevels = scale.levels - 1
        func step(_ places: (Int, Int)) -> SIMD4<Int32> { SIMD4(Int32(places.0), Int32(places.1), 0, 0) }
        let (one, two) = places
        let returnPlaces = SIMD4<Int32>(Int32(one.0), Int32(one.1), Int32(two.0), Int32(two.1))
        /// A local level on lattice j (1 or 2) from the level before (the picture's next local
        /// level, or lattice 1's).
        func latticeMeans(_ j: Int, from source: Texture, into output: Texture) throws {
            var means = NoiseStep()
            means.lattice = step(j == 1 ? size : one)
            try dispatch("noise_lattice_means", format: levels, on: j == 1 ? one : two, means, [.texture(source), .storage(output)])
        }
        func gain(_ j: Int, bar: Float, power: Float, amount: Float, into output: Texture) throws {
            var keep = NoiseStep()
            keep.bar = pow(bar * bar, power)
            keep.power = power
            keep.amount = amount
            try dispatch("noise_lattice_gain", on: j == 1 ? one : two, keep, [.texture(t.latticeEnergy!), .storage(output)])
        }

        // Luminance. The local levels K₁, K₂, … are the start smoothed again and again (spacings 1,
        // 2, 4, …), K_i in meansA for odd i and meansB for even (K₀ is the start). Level j reads its
        // noise from K_{j+1}, which its step works out from K_j's taps and writes on when the next
        // level needs it; the finest level's guide needs K₂ first. On lattices K₂ and K₃ are made
        // on lattices 1 and 2 from K₁.
        var luma = start
        if reducesLuma {
            var made = 0
            func texture(_ i: Int) -> Texture { i == 0 ? start : (i % 2 == 1 ? meansA : meansB) }
            func means(_ i: Int) throws -> Texture {
                while made < i {
                    try dispatch("noise_smooth", format: levels, NoiseStep(spacing: 1 << made), [.texture(texture(made)), .storage(texture(made + 1))])
                    made += 1
                }
                return texture(i)
            }
            var state = start
            let range = -1 / (2 * scale.lumaRange * scale.lumaRange)
            for j in 0..<full {
                let spacing = 1 << j
                if j == 0, scale.finest {
                    var guide = NoiseStep()
                    let local: Texture
                    if lattice {
                        // K₁ is read only by lattice 1's local level here (the colour's guide is
                        // the luminance), so it is made only at that lattice's places, into meansA.
                        var k1 = NoiseStep(spacing: 1)
                        k1.lattice = step(one)
                        commands.dispatch(
                            try RawKernels.kernel(gpu, "noise_smooth", entry: "places", format: levels), width: one.0, height: one.1,
                            [.params(noiseParams(size: size, origin: origin, k1)), .texture(start), .storage(meansA)])
                        var placed = NoiseStep()
                        placed.lattice = SIMD4(Int32(one.0), Int32(one.1), 1, 0)
                        try dispatch("noise_lattice_means", format: levels, on: one, placed, [.texture(meansA), .storage(t.latticeMeans1!)])
                        local = t.latticeMeans1!
                        guide.lattice = step(one)
                    } else {
                        local = try means(2)
                    }
                    guide.a = RawWork.vector(tables.site[0])
                    guide.b = RawWork.vector(tables.site[1])
                    guide.c = RawWork.vector(tables.site[2])
                    guide.d = RawWork.vector(tables.site[3])
                    guide.e = SIMD4(NoiseReduction.guideCorrelation, 0, 0, 0)
                    try dispatch("noise_luma_guide", guide, [.texture(state), .texture(local), .storage(t.picture)])
                    var finest = NoiseStep()
                    finest.range = range
                    finest.a = SIMD4(tables.finest[0], tables.finest[1], tables.finest[2], tables.finest[3])
                    try dispatch("noise_luma_finest", format: .rg32Float, finest, [.texture(state), .texture(t.picture), .storage(lumaLevel), .storage(energy)])
                } else {
                    let writes = made == j && j + 1 < scale.levels
                    var edge = NoiseStep(spacing: spacing, flags: writes ? 1 : 0)
                    edge.range = range
                    edge.a = RawWork.vector(scale.difference[j][0])
                    edge.b = RawWork.vector(scale.detail[j][0])
                    try dispatch(
                        "noise_luma_edge", format: .rg32Float, second: levels, edge,
                        [.texture(state), .texture(try means(j)), .storage(lumaLevel), .storage(texture(j + 1)), .storage(energy)])
                    if writes {
                        made = j + 1
                        if lattice { try latticeMeans(1, from: texture(1), into: t.latticeMeans1!) }
                    }
                }
                let bar = scale.lumaBars[j]
                var keep = NoiseStep(spacing: spacing, flags: j == 0 ? 1 : 0)
                keep.bar = pow(bar * bar, scale.lumaPower)
                keep.power = scale.lumaPower
                keep.amount = r.lumaAmount
                if j == 0, scale.finest { keep.a = values.noise.siteSuppression(amount: r.lumaAmount) }
                let next = j % 2 == 0 ? lumaA : lumaB
                try dispatch("noise_luma_keep", format: .rg32Float, keep, [.texture(state), .texture(lumaLevel), .storage(next), .texture(energy)])
                state = next
            }
            if lattice {
                let pairs = [t.lumaPair1!, t.lumaPair2!], means = [t.latticeMeans1!, t.latticeMeans2!], gains = [t.gain1!, t.gain2!]
                for l in 0..<latticeLevels {
                    let j = l + 1
                    if j == 2 { try latticeMeans(2, from: means[0], into: means[1]) }
                    var edge = NoiseStep(flags: j == 1 ? 1 : 0)
                    edge.range = range
                    edge.a = RawWork.vector(scale.difference[j][0])
                    edge.b = RawWork.vector(scale.detail[j][0])
                    edge.lattice = step(j == 1 ? size : one)
                    try dispatch(
                        "noise_lattice_luma", format: .rg32Float, on: j == 1 ? one : two, edge,
                        [.texture(j == 1 ? state : pairs[0]), .texture(means[l]), .storage(pairs[l]), .storage(t.latticeEnergy!)])
                    try gain(j, bar: scale.lumaBars[j], power: scale.lumaPower, amount: r.lumaAmount, into: gains[l])
                }
                let last = latticeLevels - 1
                var back = NoiseStep(flags: latticeLevels > 1 ? 1 : 0)
                back.range = range
                back.a = RawWork.vector(scale.difference[1][0])
                back.b = RawWork.vector(scale.difference[last + 1][0])
                back.lattice = returnPlaces
                let next = state === lumaA ? lumaB : lumaA
                try dispatch(
                    "noise_luma_return", format: .rg32Float, back,
                    [.texture(state), .storage(next), .texture(pairs[0]), .texture(means[0]), .texture(gains[0]), .texture(pairs[last]), .texture(means[last]),
                     .texture(gains[last])])
                state = next
            }
            luma = state
        }
        // The first colour step reads the differences from the start and the luminance from
        // its last state. This saves writing and reading two whole pictures between the chains.
        var colours = start, sums = t.dummy
        if reducesChroma {
            // The chain K′₀, K′₁, …: K′_j guides level j, K′_{j+1} is its local level,
            // which its step works out from K′_j's taps and writes on to guide the next level.
            let chromaRange = -1 / (2 * scale.chromaRangeLuma * scale.chromaRangeLuma)
            let colourRange = -1 / (4 * scale.chromaRangeColour * scale.chromaRangeColour)
            for j in 0..<full {
                let spacing = 1 << j
                let guide = j == 0 ? luma : (j % 2 == 0 ? meansA : meansB)
                let local = j % 2 == 0 ? meansB : meansA
                var edge = NoiseStep(spacing: spacing, flags: j + 1 < scale.levels ? 1 : 0)
                if j == 0 { edge.flags |= 2 | (reducesLuma ? 4 : 0) }
                edge.range = chromaRange
                edge.colourRange = colourRange
                edge.a = RawWork.vector(scale.difference[j][0])
                edge.b = RawWork.vector(scale.difference[j][1])
                edge.c = RawWork.vector(scale.difference[j][2])
                edge.d = RawWork.vector(scale.detail[j][1])
                edge.e = RawWork.vector(scale.detail[j][2])
                try dispatch("noise_chroma_edge", format: states, second: levels, edge, [.texture(colours), .texture(guide), .storage(chromaLevel), .storage(local), .storage(energy)])
                let bar = scale.chromaBars[j]
                var keep = NoiseStep(spacing: spacing, flags: j == 0 ? 1 : 0)
                keep.bar = pow(bar * bar, scale.chromaPower)
                keep.power = scale.chromaPower
                keep.amount = r.chromaAmount
                let next = colours === chromaA ? chromaB : chromaA, nextSums = sums === sumsA ? sumsB : sumsA
                try dispatch(
                    "noise_chroma_keep", format: .rg32Float, keep,
                    [.texture(colours), .texture(chromaLevel), .storage(next), .texture(energy), .texture(sums), .storage(nextSums)])
                colours = next
                sums = nextSums
            }
            if lattice {
                // K′₁ (meansB, written by the first level) guides the first lattice level; its
                // local level and the second's are made on their lattices.
                let first = meansB
                let pairs = [t.colourPair1!, t.colourPair2!], means = [t.latticeMeans1!, t.latticeMeans2!], gains = [t.gain1!, t.gain2!]
                let guides = [t.guide1!, t.guide2!]
                try latticeMeans(1, from: first, into: means[0])
                for l in 0..<latticeLevels {
                    let j = l + 1
                    if j == 2 { try latticeMeans(2, from: means[0], into: means[1]) }
                    var edge = NoiseStep(flags: j == 1 ? 1 : 0)
                    edge.range = chromaRange
                    edge.colourRange = colourRange
                    edge.a = RawWork.vector(scale.difference[j][0])
                    edge.b = RawWork.vector(scale.difference[j][1])
                    edge.c = RawWork.vector(scale.difference[j][2])
                    edge.d = RawWork.vector(scale.detail[j][1])
                    edge.e = RawWork.vector(scale.detail[j][2])
                    edge.lattice = step(j == 1 ? size : one)
                    try dispatch(
                        "noise_lattice_chroma", format: states, on: j == 1 ? one : two, edge,
                        [.texture(j == 1 ? colours : pairs[0]), .texture(j == 1 ? first : means[0]), .texture(means[l]), .storage(pairs[l]),
                         .storage(t.latticeEnergy!), .storage(guides[l])])
                    try gain(j, bar: scale.chromaBars[j], power: scale.chromaPower, amount: r.chromaAmount, into: gains[l])
                }
                let last = latticeLevels - 1
                var back = NoiseStep(flags: latticeLevels > 1 ? 1 : 0)
                back.range = chromaRange
                back.colourRange = colourRange
                back.a = RawWork.vector(scale.difference[1][0])
                back.b = RawWork.vector(scale.difference[1][1])
                back.c = RawWork.vector(scale.difference[1][2])
                back.d = RawWork.vector(scale.difference[last + 1][0])
                back.e = RawWork.vector(scale.difference[last + 1][1])
                back.f = RawWork.vector(scale.difference[last + 1][2])
                back.lattice = returnPlaces
                let next = colours === chromaA ? chromaB : chromaA, nextSums = sums === sumsA ? sumsB : sumsA
                try dispatch(
                    "noise_chroma_return", format: .rg32Float, back,
                    [.texture(colours), .texture(sums), .storage(next), .storage(nextSums), .texture(first), .texture(pairs[0]), .texture(means[0]),
                     .texture(gains[0]), .texture(guides[0]), .texture(pairs[last]), .texture(means[last]), .texture(gains[last]), .texture(guides[last])])
                colours = next
                sums = nextSums
            }
        }
        return (luma, colours, sums)
    }
}

/// The textures a development's work areas take turns with: scratch, written before they are read
/// within each run, so every photo on a graphics processor shares one set (`shared`), made again
/// only when a development needs larger ones. (Each photo had its own: a new shot's
/// full-size set took the Pixel 10 Pro 120 ms to make, while the photos kept open held theirs.)
final class RawTextures: @unchecked Sendable {
    struct Need: Equatable {
        var width = 1
        var height = 1
        var cells = (width: 1, height: 1)
        var votes = (width: 1, height: 1)
        var noise = (width: 1, height: 1)
        var bayer = true
        var reduces = false
        /// Whether the highlight field's textures are needed (something clipped).
        var clipped = false
        /// Whether the demosaic makes reduced differences too (RawWork.colourInDemosaic).
        var reducedColours = false

        static func == (a: Need, b: Need) -> Bool {
            a.width == b.width && a.height == b.height && a.cells == b.cells && a.votes == b.votes && a.noise == b.noise
                && a.bayer == b.bayer && a.reduces == b.reduces && a.clipped == b.clipped && a.reducedColours == b.reducedColours
        }

        /// Whether textures made for `self` serve `other`.
        func covers(_ other: Need) -> Bool {
            width >= other.width && height >= other.height && cells.width >= other.cells.width && cells.height >= other.cells.height
                && votes.width >= other.votes.width && votes.height >= other.votes.height
                && noise.width >= other.noise.width && noise.height >= other.noise.height && bayer == other.bayer && (reduces || !other.reduces)
                && (clipped || !other.clipped) && (reducedColours || !other.reducedColours)
        }

        /// The larger of both.
        func union(_ other: Need) -> Need {
            Need(
                width: max(width, other.width), height: max(height, other.height), cells: (max(cells.width, other.cells.width), max(cells.height, other.cells.height)),
                votes: (max(votes.width, other.votes.width), max(votes.height, other.votes.height)),
                noise: (max(noise.width, other.noise.width), max(noise.height, other.noise.height)), bayer: bayer, reduces: reduces || other.reduces,
                clipped: clipped || other.clipped, reducedColours: reducedColours || other.reducedColours)
        }
    }

    private static let lock = NSLock()
    /// The set shared on the graphics processor that made it.
    nonisolated(unsafe) private static var kept: (gpu: ObjectIdentifier, textures: RawTextures)?

    /// Textures for a development that needs `need`: the shared ones, or larger ones made (and
    /// shared from then on). A development already recorded keeps the set it was given.
    static func shared(gpu: GPU, _ need: Need) throws -> RawTextures {
        let id = ObjectIdentifier(gpu)
        return try lock.withLock {
            let previous = kept?.gpu == id && kept?.textures.need.bayer == need.bayer ? kept?.textures : nil
            if let previous, previous.need.covers(need) { return previous }
            let made = try RawTextures(gpu: gpu, previous?.need.union(need) ?? need, reusing: previous)
            kept = (id, made)
            return made
        }
    }

    /// Other scratch pictures shared the same way, by name: the whole picture's first state
    /// (`RawWork.recordWholeStart`) and its pyramid's levels. Each is kept at the largest size asked
    /// for (its steps are told the size they work on), so that a thumbnail's development between
    /// two full ones doesn't make it again.
    nonisolated(unsafe) private static var scratch: [String: (gpu: ObjectIdentifier, texture: Texture)] = [:]

    static func scratch(_ name: String, gpu: GPU, width: Int, height: Int, format: PixelFormat) throws -> Texture {
        let id = ObjectIdentifier(gpu)
        return try lock.withLock {
            let old = scratch[name].flatMap { $0.gpu == id && $0.texture.format == format ? $0.texture : nil }
            if let old, old.width >= width, old.height >= height { return old }
            let made = try gpu.texture(width: max(width, old?.width ?? 0), height: max(height, old?.height ?? 0), format: format, label: "raw \(name)")
            scratch[name] = (id, made)
            return made
        }
    }

    /// Lets go of the shared set, for when memory runs short.
    static func letGo() {
        lock.withLock {
            kept = nil
            scratch = [:]
        }
    }

    let need: Need
    /// A texel for bindings nothing reads.
    let dummy: Texture
    /// The developed picture (camera colours, balanced) of a work area; the finest luminance
    /// level's guide while the noise reduction runs.
    let picture: Texture
    let mosaic: Texture?
    let differences: Texture?
    let sums: Texture?
    let green: Texture?
    let colours: Texture?
    /// The reduced differences beside `colours`, when the colour is reduced inside the demosaic,
    /// and the work area's reduced cells they come from.
    let reducedColours: Texture?
    let votes: Texture?
    let rows: Texture?
    let fine: Texture?
    let start: Texture?
    let meansA: Texture?
    let meansB: Texture?
    let lumaA: Texture?
    let lumaB: Texture?
    let lumaLevel: Texture?
    let chromaA: Texture?
    let chromaB: Texture?
    let chromaSumsA: Texture?
    let chromaSumsB: Texture?
    let chromaLevel: Texture?
    /// A level's detail energy (one value a place), which its gain step reads 25 times.
    let energy: Texture?
    /// The fine levels made on lattices (every second block, `…1`, and every fourth, `…2`):
    /// their local levels, the luminance and the colour differences before and after them, their
    /// gains and the colour's guide there, and one level's energy at a time.
    let latticeMeans1: Texture?
    let latticeMeans2: Texture?
    let lumaPair1: Texture?
    let lumaPair2: Texture?
    let colourPair1: Texture?
    let colourPair2: Texture?
    let gain1: Texture?
    let gain2: Texture?
    let guide1: Texture?
    let guide2: Texture?
    let latticeEnergy: Texture?

    init(gpu: GPU, _ need: Need, reusing previous: RawTextures?) throws {
        let clipped = need.clipped
        self.need = need
        let w = need.width, h = need.height
        // A later tile can need a wider highlight field even when all other textures fit.
        // Keep each scratch texture that still fits to avoid holding two full sets at once.
        func make(_ old: Texture?, _ format: PixelFormat, _ label: String, _ width: Int, _ height: Int) throws -> Texture {
            if let old, old.width == width && old.height == height && old.format == format { return old }
            return try gpu.texture(width: width, height: height, format: format, label: "raw \(label)")
        }
        dummy = try make(previous?.dummy, .rgba32Float, "nothing", 1, 1)
        picture = try make(previous?.picture, .rgba32Float, "picture", w, h)
        if need.bayer {
            // Only the five Bayer intermediates extend past the active area.
            let w = need.width + 2 * Demosaic.reach, h = need.height + 2 * Demosaic.reach
            mosaic = try make(previous?.mosaic, .r32Float, "mosaic", w, h)
            differences = try make(previous?.differences, .rg32Float, "demosaic differences", w, h)
            sums = try make(previous?.sums, .rg32Float, "demosaic sums", w, h)
            green = try make(previous?.green, .r32Float, "demosaic green", w, h)
            colours = try make(previous?.colours, .rg32Float, "demosaic colours", w, h)
            reducedColours = need.reducedColours ? try make(previous?.reducedColours, .rg32Float, "demosaic reduced colours", w, h) : nil
        } else {
            (mosaic, differences, sums, green, colours, reducedColours) = (nil, nil, nil, nil, nil, nil)
        }
        if clipped {
            votes = try make(previous?.votes, .rgba32Float, "field votes", need.votes.width, need.votes.height)
            rows = try make(previous?.rows, .rgba32Float, "field rows", need.cells.width, need.votes.height)
            fine = try make(previous?.fine, .rgba32Float, "field", need.cells.width, need.cells.height)
        } else {
            (votes, rows, fine) = (nil, nil, nil)
        }
        if need.reduces {
            func level(_ old: Texture?, _ format: PixelFormat, _ label: String) throws -> Texture {
                try make(old, format, label, need.noise.width, need.noise.height)
            }
            start = try level(previous?.start, RawWork.noiseStates, "noise start")
            meansA = try level(previous?.meansA, RawWork.noiseLevels, "noise levels")
            meansB = try level(previous?.meansB, RawWork.noiseLevels, "noise levels")
            // A Bayer picture's luminance steps take the demosaic's textures, free by then.
            lumaA = try differences ?? level(previous?.lumaA, .rg32Float, "noise luminance")
            lumaB = try sums ?? level(previous?.lumaB, .rg32Float, "noise luminance")
            lumaLevel = try colours ?? level(previous?.lumaLevel, .rg32Float, "noise luminance level")
            // The colour differences, and the details kept from them, apart: the edge steps read
            // only the differences.
            chromaA = try level(previous?.chromaA, .rg32Float, "noise colour")
            chromaB = try level(previous?.chromaB, .rg32Float, "noise colour")
            chromaSumsA = try level(previous?.chromaSumsA, .rg32Float, "noise colour details")
            chromaSumsB = try level(previous?.chromaSumsB, .rg32Float, "noise colour details")
            energy = try level(previous?.energy, .r32Float, "noise energy")
            // Also holds each block's change at a working scale.
            chromaLevel = try level(previous?.chromaLevel, RawWork.noiseStates, "noise colour level")
            // Lattice 1 has at most n / 2 + 1 places along an axis of n blocks, lattice 2 at most
            // that halved and one more.
            let one = (need.noise.width / 2 + 1, need.noise.height / 2 + 1), two = (one.0 / 2 + 1, one.1 / 2 + 1)
            func on(_ places: (Int, Int), _ old: Texture?, _ format: PixelFormat, _ label: String) throws -> Texture {
                try make(old, format, label, places.0, places.1)
            }
            latticeMeans1 = try on(one, previous?.latticeMeans1, RawWork.noiseLevels, "noise levels on lattice 1")
            latticeMeans2 = try on(two, previous?.latticeMeans2, RawWork.noiseLevels, "noise levels on lattice 2")
            lumaPair1 = try on(one, previous?.lumaPair1, .rg32Float, "noise luminance on lattice 1")
            lumaPair2 = try on(two, previous?.lumaPair2, .rg32Float, "noise luminance on lattice 2")
            colourPair1 = try on(one, previous?.colourPair1, RawWork.noiseStates, "noise colour on lattice 1")
            colourPair2 = try on(two, previous?.colourPair2, RawWork.noiseStates, "noise colour on lattice 2")
            gain1 = try on(one, previous?.gain1, .r32Float, "noise gain on lattice 1")
            gain2 = try on(two, previous?.gain2, .r32Float, "noise gain on lattice 2")
            guide1 = try on(one, previous?.guide1, .r32Float, "noise colour guide on lattice 1")
            guide2 = try on(two, previous?.guide2, .r32Float, "noise colour guide on lattice 2")
            latticeEnergy = try on(one, previous?.latticeEnergy, .r32Float, "noise energy on a lattice")
        } else {
            (start, meansA, meansB, lumaA, lumaB, lumaLevel, chromaA, chromaB, chromaLevel) = (nil, nil, nil, nil, nil, nil, nil, nil, nil)
            (chromaSumsA, chromaSumsB, energy) = (nil, nil, nil)
            (latticeMeans1, latticeMeans2, lumaPair1, lumaPair2, colourPair1, colourPair2) = (nil, nil, nil, nil, nil, nil)
            (gain1, gain2, guide1, guide2, latticeEnergy) = (nil, nil, nil, nil, nil)
        }
    }
}

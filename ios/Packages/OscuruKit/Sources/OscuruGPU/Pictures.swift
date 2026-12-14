import Foundation
import OscuruCore

// The pictures an app asks for, made with the renderer: a photo at a size, a part of it, with a
// mask painted over it, its depth, or the whole of it at full size in tiles. What the platform
// adds is only its own: the developed photo (`SceneSource`), what its models found in it
// (`PhotoMattes`), and turning pixels into its pictures and files.

/// A part of the output frame, as fractions of it from its top-left corner.
public struct FrameRegion: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Its pixels in a frame of `width` × `height`: rounded, at least one, inside the frame.
    public func pixels(width frameWidth: Int, height frameHeight: Int) -> PixelRect {
        let left = Int((Double(frameWidth) * x).rounded())
        let top = Int((Double(frameHeight) * y).rounded())
        let w = Swift.max(1, Int((Double(frameWidth) * width).rounded()))
        let h = Swift.max(1, Int((Double(frameHeight) * height).rounded()))
        let frame = PixelRect(x: 0, y: 0, width: frameWidth, height: frameHeight)
        let inside = PixelRect(x: left, y: top, width: w, height: h).intersection(frame)
        guard inside.isEmpty else { return inside }
        // Wholly outside: the frame's nearest pixel.
        return PixelRect(x: Swift.min(Swift.max(left, 0), frameWidth - 1), y: Swift.min(Swift.max(top, 0), frameHeight - 1), width: 1, height: 1)
    }
}

/// A finished picture: 8-bit RGBA in the plan's output space, rows from the top.
public struct RenderedPicture: Sendable {
    public let width: Int
    public let height: Int
    public let pixels: Data
    /// With a mask shown, the share of the whole frame it covers (0 to 1).
    public var coverage: Double?

    public init(width: Int, height: Int, pixels: Data, coverage: Double? = nil) {
        self.width = width
        self.height = height
        self.pixels = pixels
        self.coverage = coverage
    }
}

/// What the platform's models found in a photo, for its masks. Each is asked for only when a mask
/// needs it, at most once per picture.
public struct PhotoMattes: @unchecked Sendable {
    /// The subject, people or sky (by `MaskArea.type`) over the developed image, upright and
    /// uncropped; nil when there is none of it.
    public var found: (String) -> Matte?
    /// A tapped object over the output frame (the photo framed as the plan frames it); nil when
    /// nothing is there.
    public var object: (MaskArea) -> Matte?
    /// How far each part of the developed image is (0 nearest, 1 farthest); nil when it cannot be
    /// estimated.
    public var depth: () -> Matte?

    public init(found: @escaping (String) -> Matte? = { _ in nil }, object: @escaping (MaskArea) -> Matte? = { _ in nil }, depth: @escaping () -> Matte? = { nil }) {
        self.found = found
        self.object = object
        self.depth = depth
    }

    /// The mattes as the renderer reads them, over the output frame of `plan`: the found ones and
    /// the depth brought through its geometry (`Matte.framed`), each once, or taken from `kept`
    /// where an earlier render framed the same matte the same way.
    public func framed(for plan: RenderPlan, sourceWidth: Int, sourceHeight: Int, kept: FramedMattes? = nil) -> MaskMattes {
        let geometry = plan.geometryStage
        let frame = plan.frameSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        func framed(_ matte: Matte) -> Matte {
            let size = Matte.framedSize(of: matte, frame: frame, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
            let make = { matte.framed(through: geometry, sourceWidth: sourceWidth, sourceHeight: sourceHeight, width: size.width, height: size.height) }
            return kept?.framed(matte, geometry: geometry, sourceWidth: sourceWidth, sourceHeight: sourceHeight, width: size.width, height: size.height, make)
                ?? make()
        }
        let cache = MatteCache()
        let found = self.found
        let object = self.object
        let depth = plan.masks.contains { $0.mask.depth != nil } ? self.depth().map(framed) : nil
        return MaskMattes(
            matte: { area in
                if area.type == "object" {
                    return cache.value("object|\(area.points)|\(area.exclude)") { object(area) }
                }
                // A matte that found nothing is not framed: its area is empty either way.
                return cache.value(area.type) { found(area.type).flatMap { $0.found ? framed($0) : nil } }
            }, depth: depth)
    }
}

/// Mattes brought over plans' frames (`Matte.framed`), kept for the renders after: a matte framed
/// through the same geometry over a photo of the same size comes out the same every time, and
/// framing one takes the processor milliseconds a render. The last few are kept, each with the
/// matte it was framed from, so neither can be mistaken for another while kept.
public final class FramedMattes: @unchecked Sendable {
    private struct Entry {
        let matte: Matte
        let geometry: RenderPlan.Geometry?
        let size: [Int]
        let framed: Matte
    }

    static let kept = 8
    private let lock = NSLock()
    private var entries: [Entry] = []

    public init() {}

    /// `matte` framed as `make` frames it, made once.
    func framed(
        _ matte: Matte, geometry: RenderPlan.Geometry?, sourceWidth: Int, sourceHeight: Int, width: Int, height: Int, _ make: () -> Matte
    ) -> Matte {
        let size = [sourceWidth, sourceHeight, width, height]
        let found = lock.withLock { () -> Matte? in
            guard let index = entries.firstIndex(where: { $0.matte === matte && $0.size == size && $0.geometry == geometry }) else { return nil }
            // The latest used last.
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.framed
        }
        if let found { return found }
        let framed = make()
        lock.withLock {
            entries.append(Entry(matte: matte, geometry: geometry, size: size, framed: framed))
            if entries.count > FramedMattes.kept { entries.removeFirst(entries.count - FramedMattes.kept) }
        }
        return framed
    }

    /// Lets go of every matte kept.
    public func letGo() {
        lock.withLock { entries = [] }
    }

    var count: Int { lock.withLock { entries.count } }
}

/// The mattes recent renders uploaded (`RenderPass`), each set in one buffer, kept by the mattes
/// it holds: a photo's renders read the same framed mattes (`FramedMattes`) again and again, and
/// the buffer, written once and only read after, serves them all. The last few are kept.
final class UploadedMattes: @unchecked Sendable {
    static let kept = 4
    private let lock = NSLock()
    private var entries: [(mattes: [Matte], buffer: Buffer)] = []

    /// The buffer holding `mattes`' values one after another, uploaded once.
    func buffer(for mattes: [Matte], gpu: GPU) throws -> Buffer {
        let found = lock.withLock { () -> Buffer? in
            guard let index = entries.firstIndex(where: { $0.mattes.count == mattes.count && zip($0.mattes, mattes).allSatisfy { $0 === $1 } }) else {
                return nil
            }
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.buffer
        }
        if let found { return found }
        let buffer = try gpu.buffer(bytes: mattes.reduce(0) { $0 + $1.values.count } * 4, label: "mattes")
        var offset = 0
        for matte in mattes {
            try matte.values.withUnsafeBytes { try gpu.write($0, to: buffer, offset: offset) }
            offset += matte.values.count * 4
        }
        lock.withLock {
            entries.append((mattes, buffer))
            if entries.count > UploadedMattes.kept { entries.removeFirst(entries.count - UploadedMattes.kept) }
        }
        return buffer
    }

    func letGo() {
        lock.withLock { entries = [] }
    }
}

/// Mattes worked out for one picture, by key.
private final class MatteCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Matte?] = [:]

    func value(_ key: String, _ make: () -> Matte?) -> Matte? {
        if let known = lock.withLock({ values[key] }) { return known }
        let made = make()
        lock.withLock { values[key] = made }
        return made
    }
}

extension RenderPlan {
    /// The plan's geometry stage; nil when it has none, so its output is the developed image as it is.
    public var geometryStage: Geometry? {
        for stage in stages {
            if case .geometry(let geometry) = stage { return geometry }
        }
        return nil
    }

    /// The unrounded size of the full-resolution frame. Manual transforms keep the crop's
    /// canvas. Otherwise measure the source span at the frame's middle, as in
    /// `ReferenceRenderer.blockSize`.
    public func frameSize(sourceWidth: Int, sourceHeight: Int) -> (width: Double, height: Double) {
        guard let geometry = geometryStage else { return (Double(sourceWidth), Double(sourceHeight)) }
        if let canvas = geometry.canvasHeight {
            let height = canvas * Double(sourceHeight)
            return (geometry.outputAspect * height, height)
        }
        let step = 1e-3
        func at(_ u: Double, _ v: Double) -> (Double, Double) {
            ReferenceRenderer.place(geometry, u, v, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        }
        func span(_ a: (Double, Double), _ b: (Double, Double)) -> Double {
            hypot((b.0 - a.0) * Double(sourceWidth), (b.1 - a.1) * Double(sourceHeight)) / (2 * step)
        }
        let width = span(at(0.5 - step, 0.5), at(0.5 + step, 0.5))
        let height = span(at(0.5, 0.5 - step), at(0.5, 0.5 + step))
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return (Double(sourceWidth), Double(sourceHeight)) }
        return (width, height)
    }

    /// The size to render the frame at so that what is shown, `region` of it or all of it, is at
    /// most `maxEdge` pixels on its long edge (0: full resolution); never larger than full size.
    public func renderSize(sourceWidth: Int, sourceHeight: Int, maxEdge: Double, region: FrameRegion? = nil) -> (width: Int, height: Int) {
        let full = frameSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        let shown = region.map { (full.width * $0.width, full.height * $0.height) } ?? full
        let long = Swift.max(shown.0, shown.1)
        let scale = maxEdge > 0 && long > 0 ? Swift.min(1, maxEdge / long) : 1
        return (Swift.max(1, Int((full.width * scale).rounded())), Swift.max(1, Int((full.height * scale).rounded())))
    }
}

extension Matte {
    /// This matte, over the developed image (upright and uncropped), brought over the output frame
    /// of `geometry` at `width` × `height`: each value is this matte's at the place the geometry
    /// takes that point of the frame from (`ReferenceRenderer.place`), bilinearly, edges clamped
    /// (`ReferenceMatte.sample`). `sourceWidth` × `sourceHeight` is the developed image's size. It
    /// keeps this matte's `found`: what the model found over the whole photo.
    public func framed(through geometry: RenderPlan.Geometry?, sourceWidth: Int, sourceHeight: Int, width: Int, height: Int) -> Matte {
        var out = [Float](repeating: 0, count: width * height)
        let values = self.values
        let (mw, mh) = (self.width, self.height)
        out.withUnsafeMutableBufferPointer { buffer in
            // Each row is written by one iteration only.
            nonisolated(unsafe) let base = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: height) { y in
                let v = (Double(y) + 0.5) / Double(height)
                for x in 0..<width {
                    let u = (Double(x) + 0.5) / Double(width)
                    let (su, sv) = geometry.map { ReferenceRenderer.place($0, u, v, sourceWidth: sourceWidth, sourceHeight: sourceHeight) } ?? (u, v)
                    let fx = Swift.min(Swift.max(su * Double(mw) - 0.5, 0), Double(mw - 1))
                    let fy = Swift.min(Swift.max(sv * Double(mh) - 0.5, 0), Double(mh - 1))
                    guard fx.isFinite, fy.isFinite else { continue }
                    let x0 = Int(fx)
                    let y0 = Int(fy)
                    let x1 = Swift.min(x0 + 1, mw - 1)
                    let y1 = Swift.min(y0 + 1, mh - 1)
                    let tx = Float(fx - Double(x0))
                    let ty = Float(fy - Double(y0))
                    let top = values[y0 * mw + x0] * (1 - tx) + values[y0 * mw + x1] * tx
                    let bottom = values[y1 * mw + x0] * (1 - tx) + values[y1 * mw + x1] * tx
                    base[y * width + x] = top * (1 - ty) + bottom * ty
                }
            }
        }
        return Matte(width: width, height: height, values: out, found: found)
    }

    /// The size a matte over the developed image is framed at: as many of its points across the
    /// frame as it has over that much of the developed image, within 16 and `limit` on the long
    /// edge, in the frame's proportions.
    public static func framedSize(of matte: Matte, frame: (width: Double, height: Double), sourceWidth: Int, sourceHeight: Int, limit: Int = 2048) -> (width: Int, height: Int) {
        let density = Swift.max(Double(matte.width) / Double(sourceWidth), Double(matte.height) / Double(sourceHeight))
        let long = Swift.max(frame.width, frame.height)
        let edge = Swift.min(Double(limit), Swift.max(16, (long * density).rounded()))
        let scale = edge / long
        return (Swift.max(1, Int((frame.width * scale).rounded())), Swift.max(1, Int((frame.height * scale).rounded())))
    }

    /// The value at (u, v), fractions of the frame from its top-left corner, as
    /// `ReferenceMatte.sample` reads it.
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

extension Renderer {
    /// A picture of `plan` over the photo `source` develops: the frame at most `maxEdge` pixels on
    /// the long edge of what is shown (0: full size), `region` of it or all of it. With `showing`,
    /// that mask of the plan is painted red over the photo, and the picture says how much of the
    /// frame it covers. Encoded 8-bit in the plan's output space.
    public func picture(
        _ plan: RenderPlan, source: SceneSource, maxEdge: Double, region: FrameRegion? = nil, mattes: PhotoMattes = PhotoMattes(), showing mask: Int? = nil
    ) throws -> RenderedPicture {
        let size = plan.renderSize(sourceWidth: source.width, sourceHeight: source.height, maxEdge: maxEdge, region: region)
        let frame = try FrameRender(
            renderer: self, plan: plan, source: source, width: size.width, height: size.height,
            mattes: mattes.framed(for: plan, sourceWidth: source.width, sourceHeight: source.height, kept: framedMattes), output: .encoded(.rgba8Unorm))
        let wanted = region?.pixels(width: size.width, height: size.height) ?? frame.bounds
        // A frame that renders whole is cut to the region after.
        let drawn = frame.rendersRegions ? wanted : frame.bounds
        var commands = Commands()
        let picture: Texture
        var coverage: MaskCoverage?
        if let mask {
            (picture, coverage) = try frame.record(drawn, showing: mask, commands: &commands)
        } else {
            picture = try frame.record(drawn, commands: &commands)
        }
        let readback = commands.read(picture, wanted.offset(by: drawn))
        try gpu.run(commands, label: "picture")
        frame.release(picture)
        frame.finish()
        try Renderer.checkDrawn(readback.data, width: wanted.width, height: wanted.height)
        return RenderedPicture(width: wanted.width, height: wanted.height, pixels: readback.data, coverage: coverage?.value)
    }

    /// The whole frame of `plan` at full size (or `width` × `height`), in tiles of at most `tile`
    /// pixels a side, each handed to `deliver` with where it lies in the frame, row by row from the
    /// top. A frame that takes its coarse tier from all of it comes as one tile. Returns the frame's
    /// size.
    @discardableResult
    public func renderTiles(
        _ plan: RenderPlan, source: SceneSource, size: (width: Int, height: Int)? = nil, mattes: PhotoMattes = PhotoMattes(), tile: Int = 1024,
        deliver: (PixelRect, Data) throws -> Void
    ) throws -> (width: Int, height: Int) {
        let size = size ?? plan.renderSize(sourceWidth: source.width, sourceHeight: source.height, maxEdge: 0)
        let frame = try FrameRender(
            renderer: self, plan: plan, source: source, width: size.width, height: size.height,
            mattes: mattes.framed(for: plan, sourceWidth: source.width, sourceHeight: source.height, kept: framedMattes), output: .encoded(.rgba8Unorm))
        let edge = frame.rendersRegions ? Swift.max(16, tile) : Swift.max(size.width, size.height)
        for top in stride(from: 0, to: size.height, by: edge) {
            for left in stride(from: 0, to: size.width, by: edge) {
                let rect = PixelRect(x: left, y: top, width: Swift.min(edge, size.width - left), height: Swift.min(edge, size.height - top))
                var commands = Commands()
                let picture = try frame.record(rect, commands: &commands)
                let readback = commands.read(picture)
                frame.release(picture)
                try gpu.run(commands, label: "tile")
                // This tile is complete. Its released textures are safe for the next
                // upload. The coarse fields and masks still in use stay with the frame.
                frame.transients.recycle()
                try Renderer.checkDrawn(readback.data, width: rect.width, height: rect.height)
                try deliver(rect, readback.data)
            }
        }
        frame.finish()
        return size
    }

    /// The depth estimate over a frame of `width` × `height` (`PhotoMattes.framed`), `region` of it
    /// or all of it, as greys whose encoded value is the distance: black nearest, white farthest.
    public static func depthPicture(_ depth: Matte, width: Int, height: Int, region: FrameRegion? = nil) -> RenderedPicture {
        let rect = region?.pixels(width: width, height: height) ?? PixelRect(x: 0, y: 0, width: width, height: height)
        var pixels = Data(count: rect.width * rect.height * 4)
        pixels.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            for y in 0..<rect.height {
                let v = (Double(rect.y + y) + 0.5) / Double(height)
                for x in 0..<rect.width {
                    let u = (Double(rect.x + x) + 0.5) / Double(width)
                    let grey = UInt8(Swift.max(0, Swift.min(255, (depth.sample(u, v) * 255).rounded())))
                    let at = (y * rect.width + x) * 4
                    out[at] = grey
                    out[at + 1] = grey
                    out[at + 2] = grey
                    out[at + 3] = 255
                }
            }
        }
        return RenderedPicture(width: rect.width, height: rect.height, pixels: pixels)
    }

    /// Makes sure a picture read back was drawn. Every picture the renderer finishes is opaque, so
    /// a graphics processor that did not draw (an app sent to the background, a device that went
    /// away) leaves alpha at zero, and a black picture must not pass for the photo. Looked at in
    /// places over the whole picture.
    static func checkDrawn(_ pixels: Data, width: Int, height: Int) throws {
        guard pixels.count == width * height * 4 else { throw GPUError.invalid("a picture of \(width) × \(height) came back with \(pixels.count) bytes") }
        let steps = 6
        try pixels.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for row in 0..<steps {
                for column in 0..<steps {
                    let x = (width - 1) * column / (steps - 1)
                    let y = (height - 1) * row / (steps - 1)
                    guard raw.load(fromByteOffset: (y * width + x) * 4 + 3, as: UInt8.self) != 0 else { throw GPUError.invalid("the picture was not drawn (the graphics processor did not do the work)") }
                }
            }
        }
    }
}

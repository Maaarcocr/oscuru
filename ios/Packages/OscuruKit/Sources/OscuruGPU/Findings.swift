import Foundation
import OscuruCore

/// What a finder found in one photo, for its masks, on every platform: the subject, people and sky
/// over the developed image, objects tapped in the photo as framed, and how far things are. Each
/// is looked for when a mask first needs it, then kept; the pictures the finder looks at are drawn
/// by the engine (`draw` closures), once, and kept until `forgetPictures`.
///
/// Not locked: the engine that owns it uses it from one place at a time, as it does the photo.
public final class PhotoFindings: @unchecked Sendable {
    /// What the models found ("subject", "people", "sky"), searched for once each.
    private var found: [String: Matte?] = [:]
    /// The photo as the models see it: developed as opened, small, uncropped.
    private var analysis: FinderPicture?
    /// The photo as framed (`key`) for selecting objects in, kept for further selections in it.
    private var selectionPicture: (key: String, picture: FinderPicture)?
    /// Objects selected so far, by framing and points: their mattes over the frame.
    private var selections: [String: Matte?] = [:]
    /// How far each part of the photo is, estimated once, on the whole uncropped picture.
    private var depthMap: DepthMap?
    private var estimatedDepth = false
    /// The depth estimate as a matte, made once: the same matte every render, so what the renderer
    /// keeps of it framed (`FramedMattes`) is found again.
    private var depthMatte: Matte?

    public init() {}

    /// The mattes for a render: `analysis` draws the photo as the models see it (developed as
    /// opened, uncropped and unturned, at most 1024 pixels on its long edge, sRGB); `framed` draws
    /// it as opened but framed as the render frames it (`framing` names that framing), for tapped
    /// objects. Without `depth`, no depth is estimated.
    public func mattes(
        finder: any Finder, framing: String, analysis: @escaping () -> RenderedPicture?, framed: @escaping () -> RenderedPicture?, depth: Bool = true
    ) -> PhotoMattes {
        PhotoMattes(
            found: { [unowned self] kind in self.found(kind, finder: finder, analysis: analysis) },
            object: { [unowned self] area in self.selection(area, framing: framing, finder: finder, draw: framed) },
            depth: { [unowned self] in depth ? self.depthMatte(finder: finder, analysis: analysis) : nil })
    }

    /// The subject, people or sky over the developed image; nil when there is none, or the model
    /// cannot run.
    public func found(_ kind: String, finder: any Finder, analysis draw: () -> RenderedPicture?) -> Matte? {
        if let known = found[kind] { return known }
        // Looked for once there is a picture to look in: a picture that could not be drawn is looked
        // in again next time, instead of the photo having no subject from then on.
        guard ["subject", "people", "sky"].contains(kind), let picture = analysisPicture(draw) else { return nil }
        let result: ReferenceMatte?
        switch kind {
        case "subject": result = finder.subject(in: picture)
        case "people": result = finder.people(in: picture)
        default: result = finder.sky(in: picture)
        }
        let matte = result.map { Matte(width: $0.width, height: $0.height, values: $0.values) }
        found[kind] = matte
        return matte
    }

    /// The object at the area's points (without what is at its excluded points) in the photo framed
    /// as `framing` names, as a matte over that frame. The picture is drawn once per framing; each
    /// selection is kept. Nil when nothing is there or the model cannot run.
    public func selection(_ area: MaskArea, framing: String, finder: any Finder, draw: () -> RenderedPicture?) -> Matte? {
        let key = "\(framing)|\(area.points)|\(area.exclude)"
        if let known = selections[key] { return known }
        let picture: FinderPicture
        if let saved = selectionPicture, saved.key == framing {
            picture = saved.picture
        } else {
            guard let drawn = draw() else { return nil }
            picture = PhotoFindings.finderPicture(drawn)
            selectionPicture = (framing, picture)
        }
        let matte = finder.object(in: picture, points: area.points, exclude: area.exclude).map { Matte(width: $0.width, height: $0.height, values: $0.values) }
        if selections.count > 32 { selections.removeAll() }
        selections[key] = matte
        return matte
    }

    /// How far each part of the photo is, over the whole picture as opened (before any crop, so a
    /// crop does not change the scale). Nil when the model cannot run.
    public func depth(finder: any Finder, analysis draw: () -> RenderedPicture?) -> DepthMap? {
        if !estimatedDepth, let picture = analysisPicture(draw) {
            estimatedDepth = true
            depthMap = finder.depth(in: picture)
        }
        return depthMap
    }

    /// The depth estimate as a matte, made once.
    public func depthMatte(finder: any Finder, analysis draw: () -> RenderedPicture?) -> Matte? {
        if let depthMatte { return depthMatte }
        depthMatte = depth(finder: finder, analysis: draw).map { Matte(width: $0.width, height: $0.height, values: $0.values) }
        return depthMatte
    }

    /// The photo as the models see it, drawn once.
    public func analysisPicture(_ draw: () -> RenderedPicture?) -> FinderPicture? {
        if let analysis { return analysis }
        analysis = draw().map(PhotoFindings.finderPicture)
        return analysis
    }

    /// Forgets the picture the models look at for the subject, people and sky (the photo changed
    /// size); what was found in it is kept.
    public func forgetAnalysis() {
        analysis = nil
    }

    /// Forgets the pictures drawn for the models, to be drawn again when needed (`letGo`).
    public func forgetPictures() {
        analysis = nil
        selectionPicture = nil
    }

    /// A rendered picture (RGBA, sRGB) as the models take it.
    public static func finderPicture(_ picture: RenderedPicture) -> FinderPicture {
        var rgb = [UInt8](repeating: 0, count: picture.width * picture.height * 3)
        picture.pixels.withUnsafeBytes { (rgba: UnsafeRawBufferPointer) in
            for pixel in 0..<(picture.width * picture.height) {
                rgb[pixel * 3] = rgba[pixel * 4]
                rgb[pixel * 3 + 1] = rgba[pixel * 4 + 1]
                rgb[pixel * 3 + 2] = rgba[pixel * 4 + 2]
            }
        }
        return FinderPicture(width: picture.width, height: picture.height, rgb: rgb)
    }
}

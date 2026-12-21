import Foundation
import OscuruCore
import OscuruScripting

/// One photo open in the engine: every picture of it the app shows, saves or sends comes from
/// here, and so does what scripts see of the app (`ScriptHost`). Usable from any thread.
public final class PhotoRenderer: ScriptHost, @unchecked Sendable {
    public let engine: any PhotoEngine
    /// The id the photo is open under in the engine.
    public let id: String
    public let info: PhotoInfo
    public let styles: StyleStore
    /// Told of every style saved through this photo, by the person or by a script.
    public var onSavedStyle: (@Sendable (Style) -> Void)?

    /// Long edges, in pixels: filling the screen, in the thread, in the library, on a style's tile.
    public static let screenEdge = 2048.0
    public static let cardEdge = 1400.0
    public static let thumbnailEdge = 480.0
    public static let styleEdge = 360.0

    public init(engine: any PhotoEngine, id: String, info: PhotoInfo, styles: StyleStore) {
        self.engine = engine
        self.id = id
        self.info = info
        self.styles = styles
    }

    /// Opens a file for as long as `work` runs: a renderer for a photo no editor has open.
    /// `info` adds what the photo's record keeps beside its file.
    public static func with<T>(
        _ url: URL, engine: any PhotoEngine, styles: StyleStore, info adding: (PhotoInfo) -> PhotoInfo = { $0 }, _ work: (PhotoRenderer) throws -> T
    ) throws -> T {
        try engine.with(url) { id, info in try work(PhotoRenderer(engine: engine, id: id, info: adding(info), styles: styles)) }
    }

    /// The photo as opened.
    public var original: EditingState { EditingState(defaults: info.defaults) }

    /// The photo as opened, framed like `state`, for comparing before and after.
    public func original(framedLike state: EditingState) -> EditingState {
        var original = original
        original.crop = state.crop
        return original
    }

    /// The photo with these settings, for the screen.
    public func picture(of state: EditingState, edge: Double) throws -> Picture {
        try engine.picture(id: id, state: state, defaults: info.defaults, edge: edge)
    }

    /// The photo with these settings as a small JPEG, to keep: a library thumbnail, a style's picture.
    public func jpeg(of state: EditingState, edge: Double) -> Data? {
        try? engine.jpeg(id: id, state: state, defaults: info.defaults, maxEdge: edge, region: nil, quality: 0.8)
    }

    /// Develops the photo at full resolution into a JPEG file.
    public func export(_ state: EditingState, to url: URL) throws {
        try engine.export(id: id, state: state, defaults: info.defaults, to: url)
    }

    /// The photo's settings with a style in place.
    public func apply(_ style: Style, to state: EditingState) -> EditingState {
        style.applied(to: state, defaults: info.defaults)
    }

    // MARK: ScriptHost

    public func analysis(of state: EditingState) -> ImageAnalysis? {
        guard let bitmap = try? engine.bitmap(id: id, state: state, defaults: info.defaults) else { return nil }
        return ImageAnalysis(pixels: bitmap.pixels, width: bitmap.width, height: bitmap.height)
    }

    public func image(of state: EditingState, region: ScriptRegion?, maxEdge: Int) -> Data? {
        try? engine.jpeg(id: id, state: state, defaults: info.defaults, maxEdge: Double(maxEdge), region: region, quality: 0.85)
    }

    public func maskImage(of state: EditingState, mask: Mask, region: ScriptRegion?, maxEdge: Int) -> (jpeg: Data, coverage: Double)? {
        try? engine.maskPreview(id: id, state: state, defaults: info.defaults, mask: mask, maxEdge: Double(maxEdge), region: region)
    }

    public func depthImage(of state: EditingState, region: ScriptRegion?, maxEdge: Int) -> Data? {
        (try? engine.depth(id: id, state: state, defaults: info.defaults, maxEdge: Double(maxEdge), region: region)) ?? nil
    }

    public func frameReports(of state: EditingState) throws -> [Int: FrameReport]? {
        try engine.frameReports(id: id, state: state)
    }

    public func styleNames() -> [String] { styles.styles.map(\.name) }
    public func style(named name: String) -> Style? { styles.named(name) }

    /// The one way a photo's look becomes a style, for the person and the assistant alike.
    public func saveStyle(name: String, state: EditingState) -> Bool {
        saveStyle(name: name, look: Look(state: state, defaults: info.defaults), shownOn: state)
    }

    /// Saves a look as it is (one imported from a preset keeps its own exposure and white balance),
    /// pictured on `state`, which has it on.
    @discardableResult
    public func saveStyle(name: String, look: Look, shownOn state: EditingState) -> Bool {
        guard let saved = styles.save(name: name, look: look, picture: jpeg(of: state, edge: PhotoRenderer.styleEdge)) else { return false }
        onSavedStyle?(saved)
        return true
    }

    public func deleteStyle(name: String) -> Bool {
        guard let style = styles.named(name) else { return false }
        styles.delete(id: style.id)
        return true
    }
}

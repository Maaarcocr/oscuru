import Foundation
import OscuruCore

/// What scripts need from the app while they run. Every method is called on the script's own
/// thread and may block while the engine renders.
public protocol ScriptHost: AnyObject, Sendable {
    /// Measurements of the photo rendered with these settings.
    func analysis(of state: EditingState) -> ImageAnalysis?
    /// An sRGB JPEG of the photo rendered with these settings. `region` is part of the frame, as
    /// fractions from its top-left corner.
    func image(of state: EditingState, region: ScriptRegion?, maxEdge: Int) -> Data?
    /// An sRGB JPEG of the photo with the area `mask` covers painted red, and the share of the frame
    /// it covers (0 to 1).
    func maskImage(of state: EditingState, mask: Mask, region: ScriptRegion?, maxEdge: Int) -> (jpeg: Data, coverage: Double)?
    /// An sRGB JPEG of how far each part of the frame is, as greys from black (nearest) to white
    /// (farthest). Nil when this build cannot estimate depth.
    func depthImage(of state: EditingState, region: ScriptRegion?, maxEdge: Int) -> Data?
    /// Merges a shot's frames the way these settings say (making the merge now if it is not kept
    /// already), and returns what lining each frame up found, by frame number. Nil when the photo's
    /// frames cannot be merged that way (they are gone, or cannot be read); throws when they could
    /// be but not now (no room in memory), saying why.
    func frameReports(of state: EditingState) throws -> [Int: FrameReport]?
    func styleNames() -> [String]
    func style(named name: String) -> Style?
    /// Saves the look of the photo with these settings as a style, replacing one of the same name.
    /// False when the name is unusable.
    func saveStyle(name: String, state: EditingState) -> Bool
    func deleteStyle(name: String) -> Bool
}

public struct ScriptRegion: Equatable, Sendable {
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
}

public struct ScriptRequest: Sendable {
    public var code: String
    /// The photo's settings when the script starts.
    public var state: EditingState
    public var info: PhotoInfo
    /// The photo's settings when the person gave the instruction this script belongs to.
    public var before: EditingState

    public init(code: String, state: EditingState, info: PhotoInfo, before: EditingState) {
        self.code = code
        self.state = state
        self.info = info
        self.before = before
    }
}

public struct ScriptFailure: Error, Equatable, Sendable {
    /// The JavaScript error's name: SyntaxError, RangeError, TypeError, Error, or Cancelled.
    public var name: String
    public var message: String
    /// 1-based line in the script, when known.
    public var line: Int?
    public var column: Int?

    public var json: JSONValue {
        var members: [String: JSONValue] = ["name": .string(name), "message": .string(message)]
        if let line { members["line"] = .number(Double(line)) }
        if let column { members["column"] = .number(Double(column)) }
        return .object(members)
    }
}

public struct ScriptOutcome: Sendable {
    /// Nil when the script ran to its end.
    public var error: ScriptFailure?
    /// The settings to make current: the script's result, or the starting settings when it failed.
    public var state: EditingState
    public var changes: [EditingState.Change]
    public var logs: [String]
    /// The value of the script's last expression, as text.
    public var returnValue: String?
    /// Pictures the script asked for with `photo.show`.
    public var shown: [LabeledImage]
    public var durationMs: Int

    /// What goes into the transcript. Explicit show() requests precede the editor's
    /// comparison pictures. A failed script can report pictures but never an edit.
    public func execution(from initial: EditingState, statistics: JSONValue? = nil, comparison: [LabeledImage] = []) -> ToolExecution {
        let changed = error == nil && state != initial
        var payload: [String: JSONValue] = [
            "status": error == nil ? "ok" : "error",
            "applied": .bool(changed),
            "changes": .array(changes.map(\.json)),
            "logs": .array(logs.map { .string($0) }),
            "durationMs": .number(Double(durationMs)),
        ]
        if let returnValue { payload["returnValue"] = .string(returnValue) }
        if let error { payload["error"] = error.json } else { payload["statistics"] = statistics ?? .null }
        return ToolExecution(payload: .object(payload), images: changed ? shown + comparison : shown, state: changed ? state : nil)
    }
}

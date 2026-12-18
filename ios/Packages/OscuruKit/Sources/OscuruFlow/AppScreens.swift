import Foundation
import OscuruCore

/// The application as the root of the tree: Home underneath, and whatever is over it (a photo, a
/// sheet, the camera). It lends Back and Dismiss to the screens in front of it.
extension AppModel: Screen {
    public enum Action: Decodable, Sendable {
        case back
        case dismiss
        case closeCamera
        /// The last shot, tapped beside the shutter: the camera closes and it opens.
        case openLastShot
        /// A Lightroom preset opened in the app from outside it (Files, Mail, AirDrop): a file on this machine.
        case openPresetFile(path: String)
        case onScreen(shown: Bool)
    }

    public func send(_ action: Action) async {
        switch action {
        case .back: back()
        case .dismiss: dismissSheet()
        case .closeCamera:
            closeCamera()
            cameraDismissed()
        case .openLastShot:
            closeCamera(opening: camera?.lastPhotoID)
            cameraDismissed()
        case .openPresetFile(let path):
            let url = URL(fileURLWithPath: path)
            guard let data = try? Data(contentsOf: url) else { return home.unreadablePreset = url.lastPathComponent }
            openPreset(data, fileName: url.lastPathComponent)
        case .onScreen(let shown): onScreen(shown)
        }
    }

    public var screenName: String { "app" }

    public struct State: Encodable {
        var photos: Int
        var styles: Int
        var on: String
        var busy: Bool
    }

    public var state: State {
        State(photos: library.photos.count, styles: styles.count, on: front?.screenName ?? "home", busy: false)
    }

    public var actions: [ActionInfo] {
        var list = [ActionInfo("openPresetFile", ["path": "file path"]), ActionInfo("onScreen", ["shown": "bool"])]
        if let camera {
            list.append(ActionInfo("closeCamera"))
            if camera.lastPhotoID != nil { list.append(ActionInfo("openLastShot")) }
        } else if sheet != nil {
            list.append(ActionInfo("dismiss"))
        } else if !path.isEmpty {
            list.append(ActionInfo("back"))
        }
        return list
    }

    public var front: (any Screen)? {
        if let camera { return camera }
        switch sheet {
        case .settings(let screen): return screen
        case .newStyle(let screen): return screen
        case nil: break
        }
        return path.last ?? home
    }

    /// The screens from the application to the one in focus, and a request of the platform's
    /// (a picker, the share sheet) in front of them while one waits.
    public var screens: [any Screen] {
        var list = chain
        if let request = requests.pending.first { list.append(RequestScreen(requests: requests, request: request, temporary: services.temporary)) }
        return list
    }

    /// The tree as `screens` has it.
    public var tree: Node {
        let nodes = screens.map { screen -> Node in
            var node = screen.node
            node.child = nil
            return node
        }
        return nodes.reversed().reduce(nil as Node?) { child, node in
            var node = node
            node.child = child
            return node
        }!
    }
}

/// The camera: the viewfinder's values, and the shutter.
extension Camera: Screen {
    public enum Action: Decodable, Sendable {
        case shoot
        case setMode(mode: ShootingMode)
        case setZoom(zoom: Double)
        case set(value: CameraValue, amount: Double?)
        case step(value: CameraValue, by: Int)
        case setBias(bias: Double)
        case focus(x: Double, y: Double)
        case setGuides(shown: Bool)
        case nextBracket
        case nextInterval
    }

    public func send(_ action: Action) async {
        switch action {
        case .shoot: shoot()
        case .setMode(let mode): setMode(mode)
        case .setZoom(let zoom): setZoom(zoom)
        case .set(let value, let amount): set(value, to: amount)
        case .step(let value, let count): step(value, by: count)
        case .setBias(let bias): setExposureBias(Float(bias))
        case .focus(let x, let y): focus(at: (x, y))
        case .setGuides(let shown): setGuides(shown)
        case .nextBracket: nextBracket()
        case .nextInterval: nextInterval()
        }
    }

    public var screenName: String { "camera" }

    public struct State: Encodable {
        var status: String
        var mode: String
        var lens: String?
        var zoom: Double
        var values: [String: Double]
        var set: [String]
        var frames: Int
        var shots: Int
        var saving: Int
        var lastPhoto: String?
        var problem: String?
        var busy: Bool
        /// What a host's camera screen draws besides: the lenses to choose from, each value's dial
        /// (its stops, and whether this lens lets it be set), the compensation, the meter while
        /// nothing is the camera's, the guides, a shot's frames as they are taken, and the live
        /// frame's histogram and blown map (a byte a cell, row by row, in the sensor's way up:
        /// `rotation` degrees clockwise turn it upright).
        var lenses: [LensInfo]
        var stops: [String: [Double]]
        var settable: [String]
        var bias: Double
        var manual: Bool
        var offset: Double
        var guides: Bool
        var burst: [Int]?
        var histogram: [Float]?
        var blown: Data?
        var blownWidth: Int?
        var blownHeight: Int?
        var rotation: Double
    }

    public struct LensInfo: Encodable {
        var id: String
        var label: String
        var zoom: Double
    }

    public var state: State {
        State(
            status: String(describing: status), mode: mode.rawValue, lens: lens?.id, zoom: zoom,
            values: Dictionary(uniqueKeysWithValues: values.map { ($0.rawValue, shown($0)) }),
            set: values.filter(isSet).map(\.rawValue), frames: frames, shots: shots, saving: saving, lastPhoto: lastPhotoID,
            problem: problem.map { String(describing: $0) }, busy: status == .starting || saving > 0 || burst != nil,
            lenses: shootingLenses.map { LensInfo(id: $0.id, label: $0.label, zoom: $0.zoom) },
            stops: Dictionary(uniqueKeysWithValues: values.map { ($0.rawValue, stops($0)) }), settable: values.filter(canSet).map(\.rawValue),
            bias: Double(exposureBias), manual: isManual, offset: reading.offset, guides: showsGuides, burst: burst.map { [$0.taken, $0.of] },
            histogram: statistics?.histogram, blown: statistics.map { Data($0.blown) }, blownWidth: statistics?.width,
            blownHeight: statistics?.height, rotation: frameRotation
        )
    }

    public var actions: [ActionInfo] {
        guard status == .ready else { return [] }
        return [
            ActionInfo("shoot"), ActionInfo("setMode", ["mode": "zero | proRAW"]), ActionInfo("setZoom", ["zoom": "number"]),
            ActionInfo("set", ["value": "aperture | time | iso | focus | frames", "amount": "number or null (the camera's)"]),
            ActionInfo("step", ["value": "camera value", "by": "int"]), ActionInfo("setBias", ["bias": "EV"]),
            ActionInfo("focus", ["x": "0…1", "y": "0…1"]), ActionInfo("setGuides", ["shown": "bool"]), ActionInfo("nextBracket"), ActionInfo("nextInterval"),
        ]
    }
}

/// A request of the platform's waiting for its answer: what a person does in the system's own
/// picker or share sheet, done here with files on this machine.
@MainActor
public final class RequestScreen: Screen {
    private let requests: PlatformRequests
    private let request: PlatformRequests.Request
    private let temporary: URL

    init(requests: PlatformRequests, request: PlatformRequests.Request, temporary: URL) {
        self.requests = requests
        self.request = request
        self.temporary = temporary
    }

    public enum Action: Decodable, Sendable {
        /// Files picked, by path: copied, as the system's pickers copy what they hand over.
        case pick(paths: [String])
        case done
        case cancel
        case fail(message: String)
    }

    public func send(_ action: Action) async {
        switch action {
        case .pick(let paths):
            do {
                requests.answer(request.id, try answer(paths))
            } catch {
                requests.answer(request.id, .failed(String(describing: error)))
            }
        case .done: requests.answer(request.id, .done)
        case .cancel: requests.answer(request.id, .cancelled)
        case .fail(let message): requests.answer(request.id, .failed(message))
        }
    }

    private func answer(_ paths: [String]) throws -> PlatformRequests.Answer {
        let sources = paths.map { URL(fileURLWithPath: $0) }
        switch request.kind {
        case .photos, .photoFiles:
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            let files = try sources.map { source -> PlatformRequests.PickedFile in
                let copy = temporary.appending(path: "\(UUID().uuidString)-\(source.lastPathComponent)")
                try FileManager.default.copyItem(at: source, to: copy)
                // A photo library names its files at random: the photo is named for when it was taken.
                return PlatformRequests.PickedFile(url: copy, name: request.kind == .photos ? nil : source.lastPathComponent)
            }
            return .files(files)
        case .preset:
            guard let source = sources.first else { return .cancelled }
            return .preset(try Data(contentsOf: source), fileName: source.lastPathComponent)
        case .references:
            return .pictures(try sources.map { try Data(contentsOf: $0) })
        case .share:
            return .done
        }
    }

    public var screenName: String { "request" }

    public struct State: Encodable {
        var kind: String
        var owner: String
        var files: [String]?
        /// The files to share, where they are: what a host hands its share sheet.
        var paths: [String]?
        var busy: Bool
    }

    public var state: State {
        var files: [String]?
        var paths: [String]?
        let kind: String
        switch request.kind {
        case .photos: kind = "photos"
        case .photoFiles: kind = "photoFiles"
        case .preset: kind = "preset"
        case .references(let max): kind = "references(max: \(max))"
        case .share(let urls):
            kind = "share"
            files = urls.map(\.lastPathComponent)
            paths = urls.map(\.path)
        }
        return State(kind: kind, owner: request.owner, files: files, paths: paths, busy: false)
    }

    public var actions: [ActionInfo] {
        if case .share = request.kind { return [ActionInfo("done"), ActionInfo("fail", ["message": "string"])] }
        return [ActionInfo("pick", ["paths": "[file path]"]), ActionInfo("cancel"), ActionInfo("fail", ["message": "string"])]
    }
}

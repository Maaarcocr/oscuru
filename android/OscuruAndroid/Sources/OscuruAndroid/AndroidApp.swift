import CAndroidHost
import Foundation
import Observation
import OscuruCore
import OscuruFixtures
import OscuruFlow

/// Oscuru's application, for an Android host: its screens (OscuruFlow), drawn by Kotlin from the
/// tree the driver reports and sent their actions over the same JSON protocol the command line and
/// the journeys use. Oscuru's server, the store and the assistant are the fixtures the journeys
/// run on, until Android has a sign-in and purchases of its own; the engine is the real one.
@MainActor
public final class AndroidApp {
    public static var current: AndroidApp?

    public let fixtures: Fixtures
    public let app: AppModel
    public let driver: Driver
    private let channel: DriverProtocol

    /// `root` keeps the library between launches; `resources` holds the package's files
    /// (`<resources>/<module>/...`) when the host unpacks them itself, as an app package needs.
    public init(root: URL, resources: URL?, modelDelay: Double = 1.5) {
        if let resources { Resources.loader = FolderResources(root: resources) }
        fixtures = Fixtures(root: root)
        var services = fixtures.services(model: ScriptedModel(delay: modelDelay))
        services.engine = AndroidEngine()
        #if os(Android)
        services.photoLibrary = AndroidPhotoLibrary()
        #endif
        app = AppModel(services: services)
        driver = Driver(app: app)
        channel = DriverProtocol(driver: driver)
    }

    public func start() async {
        await app.start()
        watch()
    }

    /// Tells the host each time anything the screens show changes.
    private func watch() {
        withObservationTracking {
            _ = app.tree
        } onChange: {
            Task { @MainActor in
                oscuru_host_changed()
                self.watch()
            }
        }
    }

    /// One request of the driver's protocol, answered.
    public func answer(_ line: String) async -> String {
        await channel.answer(line)
    }

    /// The version a turn of the open photo's conversation made, for the screen.
    public func picture(turn: String, edge: Double) async -> AndroidEngine.Bitmap? {
        guard let editor = app.path.last?.conversation?.editor,
            let state = editor.turns.first(where: { $0.id == turn })?.result
        else { return nil }
        let picture = edge > PhotoRenderer.cardEdge ? await editor.picture(of: state, filling: true) : await editor.picture(of: state)
        return picture?.image as? AndroidEngine.Bitmap
    }
}

// MARK: Called from the host (CAndroidHost), on Android's main thread.

@_cdecl("oscuru_swift_start")
public func oscuruStart(_ root: UnsafePointer<CChar>, _ resources: UnsafePointer<CChar>) {
    let root = URL(fileURLWithPath: String(cString: root), isDirectory: true)
    let resources = String(cString: resources)
    Task { @MainActor in
        let app = AndroidApp(root: root, resources: resources.isEmpty ? nil : URL(fileURLWithPath: resources, isDirectory: true))
        AndroidApp.current = app
        await app.start()
        oscuru_host_changed()
    }
}

@_cdecl("oscuru_swift_request")
public func oscuruRequest(_ id: Int32, _ json: UnsafePointer<CChar>) {
    let line = String(cString: json)
    Task { @MainActor in
        let answer = await AndroidApp.current?.answer(line) ?? #"{"ok":false,"error":"not started"}"#
        var bytes = Array(answer.utf8)
        bytes.withUnsafeMutableBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { oscuru_host_answer(id, $0.baseAddress, $0.count) }
        }
    }
}

@_cdecl("oscuru_swift_picture")
public func oscuruPicture(_ id: Int32, _ turn: UnsafePointer<CChar>, _ edge: Double) {
    let turn = String(cString: turn)
    Task { @MainActor in
        guard let bitmap = await AndroidApp.current?.picture(turn: turn, edge: edge) else {
            return oscuru_host_picture(id, nil, 0, 0)
        }
        bitmap.pixels.withUnsafeBytes { bytes in
            oscuru_host_picture(id, bytes.bindMemory(to: UInt8.self).baseAddress, Int32(bitmap.width), Int32(bitmap.height))
        }
    }
}

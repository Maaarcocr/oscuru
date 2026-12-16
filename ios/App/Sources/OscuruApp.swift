import LockedCameraCapture
import OscuruCore
import OscuruEngine
import OscuruFixtures
import OscuruFlow
import SwiftUI

@main
struct OscuruApp: App {
    @State private var model: AppModel
    @Environment(\.scenePhase) private var phase

    init() {
        _model = State(initialValue: AppModel(services: OscuruApp.services()))
    }

    /// Composition root: the only place that decides where things are kept and who answers.
    @MainActor
    private static func services() -> Services {
        let engine = Engine(models: Bundle.main.url(forResource: "Models", withExtension: nil))
        // Diagnostics watch the connection and log from launch, not from the first time they are looked at.
        Diagnostics.shared.drawing = engine
        // iOS does not let an app in the background use the graphics processor: work asked of the
        // engine meanwhile waits until the app is back on screen.
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in engine.isInBackground = true }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in engine.isInBackground = false }
        // Short of memory: every photo lets go of what it keeps only to draw faster.
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in engine.letGo() }

        let testing = UITesting.isActive
        // A server of one's own for trying things out (`npx cf dev` in server/), set in Xcode's scheme.
        let base = ProcessInfo.processInfo.environment["OSCURU_SERVER_URL"] ?? OscuruServer.base
        let server =
            testing
            ? ServerAccess(transport: UITesting.transport)
            : ServerAccess(base: base, transport: Network.transport, stream: Network.stream, watch: { Connection.watch }, pause: { try await Network.pause($0) })
        #if targetEnvironment(simulator)
            let standIn = true
        #else
            let standIn = testing
        #endif
        return Services(
            root: testing ? UITesting.root : URL.documentsDirectory.appending(path: "Oscuru", directoryHint: .isDirectory),
            engine: EngineAdapter(engine: engine),
            identity: testing ? UITesting.identity : AppStoreIdentity(),
            server: server,
            store: testing ? MemoryStore() : UserDefaults.standard,
            phrasebook: CatalogPhrasebook(),
            host: .current,
            photoLibrary: PhotoLibrary(),
            purchases: AppStorePurchases(),
            camera: { () -> any CaptureDevice in standIn ? StandInCamera() as any CaptureDevice : PhoneCamera() as any CaptureDevice },
            model: testing ? ScriptedModel(italian: Bundle.main.preferredLocalizations.first == "it") : nil
        )
    }

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(model)
                .preferredColorScheme(.dark)
                // The camera was asked for: by the Camera Control, the Action button or the camera control
                // (OscuruCameraIntent), or from the Lock Screen camera after Face ID.
                .onReceive(NotificationCenter.default.publisher(for: CameraLaunch.notification)) { _ in
                    if CameraLaunch.take() { model.openCamera() }
                }
                .onContinueUserActivity(NSUserActivityTypeLockedCameraCapture) { _ in model.openCamera() }
                // A Lightroom preset opened in Oscuru from Files, Mail or AirDrop becomes a style.
                .onOpenURL { url in open(url) }
                // Whether the app is on screen, so that next time it knows whether it crashed (AppModel.endedOnScreen).
                .onChange(of: phase, initial: true) { _, phase in model.onScreen(phase == .active) }
                .task {
                    if CameraLaunch.take() { model.openCamera() }
                    await model.start(purchases: !UITesting.isActive)
                    if UITesting.isActive, model.library.photos.isEmpty {
                        for photo in UITesting.startingPhotos() { _ = try? await model.library.add(from: photo.url, name: photo.name) }
                    }
                    if let preset = UITesting.samplePreset() { open(preset) }
                }
                // Vision's model for selecting an object by tapping it, fetched once, before it is wanted.
                .task(priority: .background) {
                    if !UITesting.isActive { await ObjectSelection.prepare() }
                }
        }
    }

    /// A file opened in the app from outside it, read while the system lets the app reach it.
    private func open(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            model.home.unreadablePreset = url.lastPathComponent
            return
        }
        model.openPreset(data, fileName: url.lastPathComponent)
    }
}

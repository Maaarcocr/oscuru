import LockedCameraCapture
import OscuruCore
import OscuruEngine
import SwiftUI

@main
struct OscuruApp: App {
    @State private var model: AppModel
    @Environment(\.scenePhase) private var phase

    init() {
        // Composition root: the only place that decides where things are kept and who answers.
        if UITesting.isActive {
            _model = State(initialValue: AppModel(root: UITesting.root, identity: UITesting.identity, transport: UITesting.transport, scriptedModel: ScriptedModel()))
        } else {
            // A server of one's own for trying things out (`npx cf dev` in server/), set in Xcode's scheme.
            let server = ProcessInfo.processInfo.environment["OSCURU_SERVER_URL"] ?? OscuruServer.base
            _model = State(
                initialValue: AppModel(
                    root: URL.documentsDirectory.appending(path: "Oscuru", directoryHint: .isDirectory), identity: AppStoreIdentity(), server: server,
                    transport: Network.transport, stream: Network.stream))
        }
    }

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(model)
                .preferredColorScheme(.dark)
                // The camera was asked for: by the Camera Control, the Action button or the camera control
                // (OscuruCameraIntent), or from the Lock Screen camera after Face ID.
                .onReceive(NotificationCenter.default.publisher(for: CameraLaunch.notification)) { _ in
                    if CameraLaunch.take() { model.cameraRequested = true }
                }
                .onContinueUserActivity(NSUserActivityTypeLockedCameraCapture) { _ in model.cameraRequested = true }
                // A Lightroom preset opened in Oscuru from Files, Mail or AirDrop becomes a style.
                .onOpenURL { url in model.openPreset(url) }
                // Whether the app is on screen, so that next time it knows whether it crashed (AppModel.endedOnScreen).
                .onChange(of: phase, initial: true) { _, phase in model.onScreen(phase == .active) }
                .task {
                    if CameraLaunch.take() { model.cameraRequested = true }
                    await model.account.refresh()
                    if UITesting.isActive, model.library.photos.isEmpty {
                        for photo in UITesting.startingPhotos() { _ = try? await model.library.add(from: photo.url, name: photo.name) }
                    }
                    if let preset = UITesting.samplePreset() { model.openPreset(preset) }
                }
                // Credits bought and not yet on the server, now and as they come, for as long as the app runs.
                .task {
                    if !UITesting.isActive { await model.account.deliverPurchases() }
                }
                // Vision's model for selecting an object by tapping it, fetched once, before it is wanted.
                .task(priority: .background) {
                    if !UITesting.isActive { await ObjectSelection.prepare() }
                }
                // SAM 3.1 compiled for the Neural Engine once per update, before the speed test wants it:
                // the first compile takes over a minute on an iPhone 18 Pro.
                .task(priority: .background) {
                    if !UITesting.isActive { await Diagnostics.shared.prepareNeuralEngine() }
                }
        }
    }
}

import CAndroidHost
import Foundation
import Observation
import OscuruCore
import OscuruFixtures
import OscuruFlow
import OscuruGPU
import OscuruONNX
import OscuruRaw

/// Oscuru's application, for an Android host: its screens (OscuruFlow), drawn by Kotlin from the
/// tree the driver reports and sent their actions over the same JSON protocol the command line and
/// the journeys use. The engine is the real one. Oscuru's server is reached through Android's HTTP
/// client, the person is their Google account and credits are bought on Google Play
/// (GoogleAccount.swift); with `fixtures` (the emulator, the checks) the server, store and assistant
/// are the fixtures the journeys run on, with a played-back conversation.
@MainActor
public final class AndroidApp {
    public static var current: AndroidApp?

    /// What the host says about itself at launch.
    public struct Config: Decodable {
        public var fixtures: Bool = false
        public var app: String = "Android"
        public var device: String = "Android"
        public var system: String = "Android"
        /// Where the host keeps SAM 3.1's files for LiteRT (`Masks.kt`); nil: no masks found by models.
        public var masks: String?
        /// Which install of the app this is (it changes with each new build): names the compiled pipelines kept.
        public var build: String?

        public init(fixtures: Bool = false) {
            self.fixtures = fixtures
        }
    }

    public let fixtures: Fixtures
    public let app: AppModel
    public let driver: Driver
    private let channel: DriverProtocol

    /// `root` keeps the library between launches; `resources` holds the package's files
    /// (`<resources>/<module>/...`) when the host unpacks them itself, as an app package needs.
    /// Compiles the renderer's fused kernel whole, unchecked, and with each of its operations taken
    /// out or left alone, each on a device of its own, telling logcat which compile.
    nonisolated public static func probeRenderer() {
        let operations = ["EXPOSURE", "PROFILE", "ADAPTIVE_TONE", "TONE_CURVE", "CUBE", "LOCAL_CUBES", "DETAIL", "VIGNETTE", "HALATION", "GRAIN", "OUTPUT"]
        /// The kernel with only `kept` of its operations: the others' lines emptied.
        func keeping(_ kept: Set<String>) -> @Sendable (String) -> String {
            { source in
                source.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
                    for name in operations where !kept.contains(name) && line.contains("case OP_\(name): {") && line.hasSuffix("}") {
                        return "            case OP_\(name): {}"
                    }
                    return String(line)
                }.joined(separator: "\n")
            }
        }
        /// `source` with `old` replaced by `new` inside function `function` only.
        func within(_ function: String, _ old: String, _ new: String) -> @Sendable (String) -> String {
            { source in
                guard let start = source.range(of: "fn \(function)(") else { return source }
                let end = source.range(of: "\nfn ", range: start.upperBound..<source.endIndex)?.lowerBound ?? source.endIndex
                return source.replacingCharacters(in: start.lowerBound..<end, with: String(source[start.lowerBound..<end]).replacingOccurrences(of: old, with: new))
            }
        }
        func chain(_ edits: [@Sendable (String) -> String]) -> @Sendable (String) -> String {
            { source in edits.reduce(source) { $1($0) } }
        }
        // The tone curve's parts: the tone curve alone keeps any of them.
        let parts: [(String, @Sendable (String) -> String)] = [
            ("toe", within("tone_display", "if (data[o + 18u] != 0u) { c = toe(c, o + 18u); }", "")),
            ("raised", within("tone_curve", "if (blend > 0.0) { raised = raised_whites(scene, o, textureLoad(levels, vec2i(13, 0), 0).x, white_shift, position); }", "")),
            ("levels", within("tone_display", "if (global != NONE) { c = tone_levels(c, global); }", "")),
            ("balance", within("tone_display", "if (balance != NONE) { c = tone_balance(c, balance, position); }", "")),
        ]
        /// The tone curve alone with only `part` of its four parts, then `edits`.
        func with(_ part: String, _ edits: [@Sendable (String) -> String] = []) -> @Sendable (String) -> String {
            chain([keeping(["TONE_CURVE"])] + parts.filter { $0.0 != part }.map(\.1) + edits)
        }
        let noLocals = within("tone_display", "let count = data[o + 3u];", "let count = 0u;")
        let variants = [
            GPUProbe.Variant(name: "whole"),
            GPUProbe.Variant(name: "only TONE_CURVE", edit: keeping(["TONE_CURVE"])),
            GPUProbe.Variant(name: "raised", edit: with("raised")),
            GPUProbe.Variant(name: "raised, no local loop", edit: with("raised", [noLocals])),
            GPUProbe.Variant(name: "raised, whole only", edit: with("raised", [
                within("raised_whites", "let r = tone_display(raised_scene(p, own.r, o), o, rest, position).r;", "let r = whole.r;"),
                within("raised_whites", "let g = tone_display(raised_scene(p, own.g, o), o, rest, position).g;", "let g = whole.g;"),
                within("raised_whites", "let b = tone_display(raised_scene(p, own.b, o), o, rest, position).b;", "let b = whole.b;"),
            ])),
            GPUProbe.Variant(name: "raised, no tone display", edit: with("raised", [
                within("raised_whites", "tone_display(", "tone_skip("),
                { $0 + "\nfn tone_skip(scene: vec3f, o: u32, global: u32, position: vec2i) -> vec3f { return scene; }\n" },
            ])),
            GPUProbe.Variant(name: "levels", edit: with("levels")),
            GPUProbe.Variant(name: "levels, interp without its loop", edit: with("levels", [
                within("interp", "while (high - low > 1u) {", "if (false) {"),
            ])),
            GPUProbe.Variant(name: "levels, interp loop bounded", edit: with("levels", [
                within("interp", "while (high - low > 1u) {", "for (var step = 0u; step < 16u; step++) {\n        if (high - low <= 1u) { break; }"),
            ])),
            GPUProbe.Variant(name: "levels, Blacks lowered only", edit: with("levels", [
                within("tone_levels", "if (lift || level_active(setting, 1u)) {", "if (false) {"),
                within("tone_levels", "if (!level_active(setting, 2u)) { return p; }", "if (true) { return p; }"),
            ])),
            GPUProbe.Variant(name: "levels, Contrast only", edit: with("levels", [
                within("tone_levels", "if (lower) {", "if (false) {"),
                within("tone_levels", "if (lift || level_active(setting, 1u)) {", "if (false) {"),
            ])),
            GPUProbe.Variant(name: "levels, no white map", edit: with("levels", [
                within("tone_levels", "if (raised == 2u || raised == 3u) { p = white_map(p, toned); }", ""),
            ])),
        ]
        GPUProbe.run(file: "render", entry: "run", constants: ["FORMAT": "rgba32float"], variants: variants) { oscuru_host_log($0) }
        oscuru_host_log("GPU probe: done")
    }

    /// `finder` stands in for SAM 3.1 (the Linux check).
    public init(root: URL, resources: URL?, config: Config = Config(fixtures: true), modelDelay: Double = 1.5, finder: (any Finder)? = nil) {
        if let resources { Resources.loader = FolderResources(root: resources) }
        #if os(Android)
        // The graphics processor's own warnings, the device it opens and any loss, in logcat.
        GPU.log = { oscuru_host_log($0) }
        // Each kernel and submission too, while the phone builds are being brought up.
        if config.fixtures { GPU.trace = { oscuru_host_log($0) } }
        // The driver's compiled pipelines, kept for this build only: the last build's are let go.
        let caches = root.appending(path: "gpu-cache", directoryHint: .isDirectory)
        let cache = caches.appending(path: "\(config.build ?? "unknown").bin")
        for old in (try? FileManager.default.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil)) ?? [] where old.lastPathComponent != cache.lastPathComponent {
            try? FileManager.default.removeItem(at: old)
        }
        GPU.pipelineCacheFile = cache
        // Photos' developments, kept between openings for this build (DevelopmentStore).
        DevelopmentStore.shared = DevelopmentStore(folder: root.appending(path: "developments", directoryHint: .isDirectory), version: config.build ?? "unknown", room: 1_000_000_000)
        // A test build with a file named gpu-probe beside the library finds which part of the
        // renderer's kernel the phone's driver refuses.
        if config.fixtures, FileManager.default.fileExists(atPath: root.appending(path: "gpu-probe").path) {
            Thread.detachNewThread { Self.probeRenderer() }
        }
        // One named gpu-direct: the noise reduction reads its taps straight from textures.
        if config.fixtures, FileManager.default.fileExists(atPath: root.appending(path: "gpu-direct").path) {
            RawSource.noiseTapsDirect = true
            oscuru_host_log("GPU: noise taps read directly")
        }
        // And with one named gpu-profile, each render's steps are run one at a time and timed
        // (each step told on its own too when the file says "steps").
        if config.fixtures, let text = try? String(contentsOf: root.appending(path: "gpu-profile"), encoding: .utf8) {
            GPU.profile = { oscuru_host_log($0) }
            GPU.profileSteps = text.contains("steps")
        }
        #endif
        fixtures = Fixtures(root: root, consented: config.fixtures)
        var services = fixtures.services(model: ScriptedModel(delay: modelDelay))
        let engine = AndroidEngine(finder: finder ?? Self.finder(config))
        services.engine = engine
        #if os(Android)
        Thread.detachNewThread { engine.warmUp() }
        #endif
        #if os(Android)
        services.photoLibrary = AndroidPhotoLibrary()
        services.camera = { AndroidCamera() }
        Library.note = { oscuru_host_log($0) }
        #endif
        if !config.fixtures {
            let server = ServerAccess(transport: AndroidHTTP.transport, stream: AndroidHTTP.stream)
            let identity = GoogleIdentity(folder: root, server: server)
            services.server = server
            services.identity = identity
            services.purchases = PlayPurchases(identity: identity)
            services.store = FileStore(file: root.appending(path: "settings.plist"))
            services.host = HostInfo(app: config.app, device: config.device, system: config.system)
            services.model = nil
        }
        app = AppModel(services: services)
        driver = Driver(app: app)
        channel = DriverProtocol(driver: driver)
    }

    /// SAM 3.1 on LiteRT, when the host has its files.
    private static func finder(_ config: Config) -> (any Finder)? {
        guard let path = config.masks, LiteRTMasks.available(in: URL(fileURLWithPath: path, isDirectory: true)) else {
            oscuru_host_log("Masks: this build has no SAM 3.1")
            return nil
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        do {
            return try SAM3Finder(models: folder, library: nil, accelerator: LiteRTMasks(folder: folder))
        } catch {
            oscuru_host_log("Masks: SAM 3.1 cannot run: \(error)")
            return nil
        }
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
                GPU.trace?("Driver: screens changed")
                oscuru_host_changed()
                self.watch()
            }
        }
    }

    /// One request of the driver's protocol, answered.
    public func answer(_ line: String) async -> String {
        guard let trace = GPU.trace else { return await channel.answer(line) }
        let started = Date()
        let answer = await channel.answer(line)
        trace("Driver: answered \(line.prefix(60)) in \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(answer.utf8.count) bytes")
        return answer
    }

    /// The version a turn of the open photo's conversation made, for the screen.
    public func picture(turn: String, edge: Double) async -> AndroidEngine.Bitmap? {
        guard let editor = app.path.last?.conversation?.editor,
            let state = editor.turns.first(where: { $0.id == turn })?.result
        else { return nil }
        let started = Date()
        let picture = edge > PhotoRenderer.cardEdge ? await editor.picture(of: state, filling: true) : await editor.picture(of: state)
        GPU.trace?("Picture: \(Int(edge)) for a turn in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        return picture?.image as? AndroidEngine.Bitmap
    }
}

extension AndroidApp.Config {
    public init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case fixtures, app, device, system, masks, build }
        let values = try decoder.container(keyedBy: Keys.self)
        self.init(fixtures: false)
        fixtures = try values.decodeIfPresent(Bool.self, forKey: .fixtures) ?? false
        app = try values.decodeIfPresent(String.self, forKey: .app) ?? app
        device = try values.decodeIfPresent(String.self, forKey: .device) ?? device
        system = try values.decodeIfPresent(String.self, forKey: .system) ?? system
        masks = try values.decodeIfPresent(String.self, forKey: .masks)
        build = try values.decodeIfPresent(String.self, forKey: .build)
    }
}

// MARK: Called from the host (CAndroidHost), on Android's main thread.

@_cdecl("oscuru_swift_start")
public func oscuruStart(_ root: UnsafePointer<CChar>, _ resources: UnsafePointer<CChar>, _ config: UnsafePointer<CChar>) {
    let root = URL(fileURLWithPath: String(cString: root), isDirectory: true)
    let resources = String(cString: resources)
    let config = (try? JSONDecoder().decode(AndroidApp.Config.self, from: Data(String(cString: config).utf8))) ?? AndroidApp.Config()
    Task { @MainActor in
        let app = AndroidApp(root: root, resources: resources.isEmpty ? nil : URL(fileURLWithPath: resources, isDirectory: true), config: config)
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

/// Android is short of memory: photos kept only to open again faster are closed, and every
/// photo lets go of what it keeps only to draw faster.
@_cdecl("oscuru_swift_let_go")
public func oscuruLetGo() {
    Task { @MainActor in
        guard let engine = AndroidApp.current?.app.engine else { return }
        Thread.detachNewThread { engine.letGo() }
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

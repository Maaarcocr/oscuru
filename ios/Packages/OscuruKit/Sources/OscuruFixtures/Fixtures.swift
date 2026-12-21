import Foundation
import OscuruCore
import OscuruFlow

/// Everything the application needs from a host, made up: an engine that draws nothing, Oscuru's
/// server played by `FixtureServer`, an App Store that sells credits at once, a photo library that
/// takes whatever it is given, a camera with two lenses, and a model that plays back a conversation.
/// Nothing reaches the network: a request the fixtures do not know is refused and recorded.
@MainActor
public final class Fixtures {
    public let root: URL
    public let engine = FixtureEngine()
    public let server: FixtureServer
    public let purchases = FixturePurchases()
    public let photoLibrary = FixturePhotoLibrary()
    public let store: any KeyValueStore
    public private(set) var cameras: [FixtureCamera] = []

    /// `credit`: what the server says the person has. `verified`: whether the App Store already
    /// knows who they are. `consented`: whether they already let the assistant see their photos.
    public init(root: URL? = nil, credit: Double = 2.47, verified: Bool = true, consented: Bool = true) {
        self.root = root ?? FileManager.default.temporaryDirectory.appending(path: "oscuru-fixtures-\(UUID().uuidString)", directoryHint: .isDirectory)
        server = FixtureServer(balance: credit)
        // Kept beside a library that outlives the process (the command line's), else in memory.
        store = root.map { FileStore(file: $0.appending(path: "settings.plist")) } ?? MemoryStore()
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        if consented { store.set(true, forKey: "assistant.allowed") }
        self.verified = verified
    }

    private let verified: Bool

    /// The services, with `model` answering for the assistant.
    public func services(model: any ModelClient = ScriptedModel(delay: 0.02)) -> Services {
        let server = server
        return Services(
            root: root.appending(path: "library", directoryHint: .isDirectory), engine: engine,
            identity: FixtureIdentity(known: verified ? Known(token: "fixture-app-transaction", user: "fixture") : nil),
            server: ServerAccess(base: "https://fixture.invalid", transport: { try await server.answer($0) }, pause: { _ in await Task.yield() }),
            store: store, phrasebook: EnglishPhrasebook(), host: HostInfo(app: "fixture", device: "fixture", system: "fixture"),
            photoLibrary: photoLibrary, purchases: purchases,
            camera: { [weak self] in
                let camera = FixtureCamera()
                self?.cameras.append(camera)
                return camera
            },
            model: model, temporary: root.appending(path: "tmp", directoryHint: .isDirectory)
        )
    }

    // MARK: Sample files

    /// A file to add to the library or pick, named `name`: its contents are only bytes, which the
    /// fixture engine accepts (named `*.unreadable.*` it is empty, which the engine refuses).
    public func sample(_ name: String) -> String {
        let folder = root.appending(path: "samples", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name)
        try? Data(name.lowercased().contains(".unreadable") ? [] : Array("fixture \(name)".utf8)).write(to: url)
        return url.path
    }

    /// A Lightroom preset (XMP): warm, faded, with a lens correction and a mask that do not carry over.
    public func samplePreset(named name: String = "Faded Summer") -> String {
        let xmp = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
                crs:Version="16.0" crs:Contrast2012="-15" crs:Shadows2012="+25" crs:Vibrance="-10" crs:LensProfileEnable="1"
                crs:SplitToningHighlightHue="45" crs:SplitToningHighlightSaturation="20" crs:GrainAmount="20">
               <crs:Name><rdf:Alt><rdf:li xml:lang="x-default">\(name)</rdf:li></rdf:Alt></crs:Name>
               <crs:ToneCurvePV2012><rdf:Seq><rdf:li>0, 25</rdf:li><rdf:li>255, 245</rdf:li></rdf:Seq></crs:ToneCurvePV2012>
               <crs:MaskGroupBasedCorrections><rdf:Seq><rdf:li><rdf:Description crs:What="Correction"/></rdf:li></rdf:Seq></crs:MaskGroupBasedCorrections>
              </rdf:Description>
             </rdf:RDF>
            </x:xmpmeta>
            """
        let folder = root.appending(path: "samples", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "\(name).xmp")
        try? Data(xmp.utf8).write(to: url)
        return url.path
    }

    /// A DNG shared from Lightroom with the preset it was made with (`name`, Contrast +24) embedded,
    /// and nothing else of a photo: only its preset is kept. Its path.
    public func sampleDNGPreset(named name: String = "Winter Light") -> String {
        let xmp = """
            <rdf:Description xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/">
              <crs:Preset><rdf:Description crs:Name="\(name)">
                <crs:Parameters><rdf:Description crs:Contrast2012="+24"/></crs:Parameters>
              </rdf:Description></crs:Preset>
            </rdf:Description>
            """
        // A little-endian TIFF directory with two entries, XMP and DNGVersion, then the XMP.
        var dng = Data([73, 73, 42, 0, 8, 0, 0, 0, 2, 0, 0xbc, 0x02, 1, 0])
        dng += withUnsafeBytes(of: UInt32(xmp.utf8.count).littleEndian) { Data($0) }
        dng += Data([38, 0, 0, 0, 0x12, 0xc6, 1, 0, 4, 0, 0, 0, 1, 4, 0, 0, 0, 0, 0, 0])
        dng += Data(xmp.utf8)
        let folder = root.appending(path: "samples", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "Shared.dng")
        try? dng.write(to: url)
        return url.path
    }
}

/// The words the application keeps or sends, in English.
public struct EnglishPhrasebook: Phrasebook {
    public init() {}

    public func message(for error: ModelError) -> String { "The assistant could not answer: \(error.message)" }

    public var promptIdeas: [SavedPrompt] {
        [
            SavedPrompt(title: "Cinematic", text: "Give it a restrained cinematic grade."),
            SavedPrompt(title: "Sky", text: "Bring the sky back."),
            SavedPrompt(title: "Natural", text: "Make it look natural, as I saw it."),
            SavedPrompt(title: "Black and white", text: "Make it a black and white print."),
        ]
    }

    public func styleWelcome(_ welcome: StyleWelcome) -> String {
        switch welcome {
        case .raw: "Tell me the look you want, or show me pictures that have it. I'll make it on your newest RAW photo."
        case .photo: "Tell me the look you want, or show me pictures that have it. I'll make it on your newest photo."
        case .preset(let name): "I made “\(name)” from your preset. Tell me if anything should change."
        }
    }

    public var styleFromPictures: String { "Make a style with the look of these pictures." }
}

/// Who the person is, or nobody until they verify.
public final class FixtureIdentity: Identity, @unchecked Sendable {
    private let lock = NSLock()
    private var known: Known?

    public init(known: Known?) {
        self.known = known
    }

    public struct NotSignedIn: Error {}

    public func current() async throws -> Known {
        guard let known = lock.withLock({ known }) else { throw NotSignedIn() }
        return known
    }

    public func verify() async throws -> Known {
        lock.withLock {
            if known == nil { known = Known(token: "fixture-app-transaction", user: "fixture") }
            return known!
        }
    }
}

/// Oscuru's server, as far as the app talks to it outside the assistant: the balance, and
/// purchases delivered. Anything else is refused and kept in `unexpected`.
public actor FixtureServer {
    public private(set) var balance: Double
    public private(set) var delivered: [String] = []
    public private(set) var unexpected: [String] = []

    public init(balance: Double) {
        self.balance = balance
    }

    public func setBalance(_ balance: Double) {
        self.balance = balance
    }

    public func answer(_ request: HTTPRequest) async throws -> HTTPResponse {
        let path = request.url.replacingOccurrences(of: "https://fixture.invalid", with: "")
        switch (request.method, path) {
        case ("GET", "/v1/balance"):
            return json(["balance": .number(balance)])
        case ("POST", "/v1/purchases"):
            let body = request.body.flatMap { JSONValue(text: String(decoding: $0, as: UTF8.self)) }
            guard let transaction = body?["transaction"]?.stringValue, transaction.hasPrefix("fixture:") else { return HTTPResponse(status: 400, body: Data()) }
            let product = String(transaction.dropFirst("fixture:".count))
            if !delivered.contains(transaction) {
                delivered.append(transaction)
                balance += Double(CreditPack.credits(product)) / 100
            }
            return json(["balance": .number(balance)])
        default:
            unexpected.append("\(request.method) \(path)")
            return HTTPResponse(status: 404, body: Data())
        }
    }

    private func json(_ value: JSONValue) -> HTTPResponse {
        HTTPResponse(status: 200, body: Data(value.text().utf8))
    }
}

/// The App Store: a pack is bought at once, unless `nextOutcome` says otherwise.
public final class FixturePurchases: PurchaseService, @unchecked Sendable {
    public enum Next: Sendable { case buy, cancel, askToBuy, fail }

    private let lock = NSLock()
    private var next: Next = .buy
    private var finished: [String] = []
    private var waiting: [PendingPurchase] = []
    private var listeners: [AsyncStream<PendingPurchase>.Continuation] = []

    public init() {}

    /// What the next purchase does.
    public func nextPurchase(_ next: Next) { lock.withLock { self.next = next } }
    /// Purchases the app has said are delivered.
    public var finishedPurchases: [String] { lock.withLock { finished } }

    public struct Failed: Error {}

    private func pending(_ productID: String) -> PendingPurchase {
        PendingPurchase(productID: productID, signed: "fixture:\(productID)") { [weak self] in
            self?.lock.withLock { self?.finished.append(productID) }
        }
    }

    public func purchase(_ productID: String) async throws -> PurchaseOutcome {
        switch lock.withLock({ next }) {
        case .buy: return .purchased(pending(productID))
        case .cancel: return .cancelled
        case .fail: throw Failed()
        case .askToBuy:
            lock.withLock { waiting.append(pending(productID)) }
            return .pending
        }
    }

    /// Someone approved the purchases waiting (Ask to Buy): they arrive among `updates`.
    public func approveWaiting() {
        let (approved, listeners) = lock.withLock { () -> ([PendingPurchase], [AsyncStream<PendingPurchase>.Continuation]) in
            defer { waiting = [] }
            return (waiting, self.listeners)
        }
        for purchase in approved { for listener in listeners { listener.yield(purchase) } }
    }

    public func updates() -> AsyncStream<PendingPurchase> {
        AsyncStream { continuation in lock.withLock { listeners.append(continuation) } }
    }
}

/// The person's photo library: it keeps the names of what it was given.
public final class FixturePhotoLibrary: PhotoLibraryWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var allowed = true
    private var files: [String] = []

    public init() {}

    public func setAllowed(_ allowed: Bool) { lock.withLock { self.allowed = allowed } }
    public var added: [String] { lock.withLock { files } }

    public func requestAddAccess() async -> Bool { lock.withLock { allowed } }

    public func add(_ urls: [URL]) async throws {
        for url in urls { _ = try Data(contentsOf: url) }
        lock.withLock { files += urls.map(\.lastPathComponent) }
    }
}

/// A camera with a wide and an ultra-wide lens, both shooting Bayer RAW, the wide also ProRAW.
/// A shot is a small file of bytes the fixture engine accepts as a DNG.
@MainActor
public final class FixtureCamera: CaptureDevice {
    public var allowed = true
    public private(set) var running = false
    public private(set) var captured = 0

    public init() {}

    public var isSimulated: Bool { true }
    public var fileExtension: String { "dng" }
    public var frameRotation: Double { 90 }

    public func requestAccess() async -> Bool { allowed }
    public func observe(reading: @escaping @Sendable (ExposureReading) -> Void, statistics: @escaping @Sendable (FrameStatistics) -> Void) {}

    private static let lenses = [
        Lens(id: "wide", label: "1×", zoom: 1, proRAW: true), Lens(id: "ultra", label: "0.5×", zoom: 0.5),
    ]

    public func configure() async -> ([Lens], Lens?, ExposureLimits) { (Self.lenses, Self.lenses[0], ExposureLimits()) }
    public func use(lensID: String) async -> LensState { LensState() }
    public func configure(proRAW: Bool, lensID: String) async -> LensState { LensState() }
    public func start() { running = true }
    public func stop() { running = false }
    public func focus(at point: (x: Double, y: Double)) {}
    public func setFocus(_ position: Double?) {}
    public func setExposureBias(_ bias: Float) {}
    public func apply(_ exposure: ExposureSettings, holding: Bool) async -> ExposureSettings { exposure }
    public func followRotation() {}

    public func capture(proRAW: Bool, didCapture: @escaping @Sendable () -> Void) async throws -> TakenShot {
        captured += 1
        didCapture()
        return TakenShot(data: Data("fixture \(proRAW ? "ProRAW" : "RAW") shot \(captured)".utf8))
    }

    public func captureBurst(count: Int, bracket: Double, interval: Double, progress: @escaping @Sendable (Int) -> Void) async throws -> [TakenFrame] {
        throw CameraError.noPhoto
    }
}

/// Small values kept in a file between runs of the command line.
public final class FileStore: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private let file: URL
    private var values: [String: Any]

    public init(file: URL) {
        self.file = file
        values = (try? Data(contentsOf: file)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
    }

    public func bool(forKey key: String) -> Bool { lock.withLock { values[key] as? Bool ?? false } }
    public func string(forKey key: String) -> String? { lock.withLock { values[key] as? String } }
    public func data(forKey key: String) -> Data? { lock.withLock { values[key] as? Data } }
    public func stringArray(forKey key: String) -> [String]? { lock.withLock { values[key] as? [String] } }

    public func set(_ value: Any?, forKey key: String) {
        lock.withLock {
            values[key] = value
            if let data = try? PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }
}

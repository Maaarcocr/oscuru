import Foundation
import OscuruCore
import OscuruScripting

// What the application asks of the platform it runs on. Each host (the iPhone app, the developer
// command line and its fixtures, a future Android app) hands its own implementations to `AppModel`;
// nothing in this module reaches an operating system's frameworks by itself.

/// A picture for the screen, as the host's engine made it. The application only passes it from
/// the engine to the view: what it holds is the host's (a `CGImage` on Apple's devices).
public struct Picture: @unchecked Sendable {
    public let width: Int
    public let height: Int
    /// The host's own image object.
    public let image: AnyObject

    public init(width: Int, height: Int, image: AnyObject) {
        self.width = width
        self.height = height
        self.image = image
    }
}

/// A part of the (cropped) frame, as fractions from its top-left corner.
public typealias FrameRegion = ScriptRegion

/// The engine: photos opened by id, and every picture of them. Usable from any thread; a photo
/// draws one thing at a time (the caller queues work per photo, `Rendering`).
public protocol PhotoEngine: AnyObject, Sendable {
    /// Opens a file under `id`, and says what it is.
    func open(id: String, url: URL) throws -> PhotoInfo
    func close(id: String)
    /// Opens a file for as long as `work` runs, under an id of its own.
    func with<T>(_ url: URL, _ work: (String, PhotoInfo) throws -> T) throws -> T
    /// The photo with these settings for the screen, `edge` pixels on its long side.
    func picture(id: String, state: EditingState, defaults: PhotoDefaults, edge: Double) throws -> Picture
    /// The photo with these settings as an sRGB JPEG, of `region` when given.
    func jpeg(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: FrameRegion?, quality: Double) throws -> Data
    /// A small sRGB RGBA8 bitmap of the photo, top row first, for statistics.
    func bitmap(id: String, state: EditingState, defaults: PhotoDefaults) throws -> (pixels: Data, width: Int, height: Int)
    /// The photo with the area `mask` covers painted red, as an sRGB JPEG, and how much of the frame it covers.
    func maskPreview(id: String, state: EditingState, defaults: PhotoDefaults, mask: Mask, maxEdge: Double, region: FrameRegion?) throws -> (jpeg: Data, coverage: Double)
    /// How far each part of the frame is, as greys in an sRGB JPEG. Nil when the host cannot tell.
    func depth(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: FrameRegion?) throws -> Data?
    /// What lining up a shot's frames the way `state` says found, by frame number.
    func frameReports(id: String, state: EditingState) throws -> [Int: FrameReport]?
    /// Develops the photo at full resolution into a JPEG file, with its capture details.
    func export(id: String, state: EditingState, defaults: PhotoDefaults, to url: URL) throws
    /// Lets go of everything kept only to draw faster.
    func letGo()
}

/// Small values kept between launches: `UserDefaults` on Apple's devices, memory in tests.
public protocol KeyValueStore: AnyObject {
    func bool(forKey key: String) -> Bool
    func string(forKey key: String) -> String?
    func data(forKey key: String) -> Data?
    func stringArray(forKey key: String) -> [String]?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: KeyValueStore {}

/// Values kept only while the process runs.
public final class MemoryStore: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    public init(_ values: [String: Any] = [:]) {
        self.values = values
    }

    public func bool(forKey key: String) -> Bool { lock.withLock { values[key] as? Bool ?? false } }
    public func string(forKey key: String) -> String? { lock.withLock { values[key] as? String } }
    public func data(forKey key: String) -> Data? { lock.withLock { values[key] as? Data } }
    public func stringArray(forKey key: String) -> [String]? { lock.withLock { values[key] as? [String] } }
    public func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
}

/// The words the application writes down or shows that come from the host's string catalog. Text on
/// screen is the views' own; these are the few the application itself keeps or sends.
public protocol Phrasebook: Sendable {
    /// What a failed request says in the thread.
    func message(for error: ModelError) -> String
    /// The prompts a person starts with, until they change them.
    var promptIdeas: [SavedPrompt] { get }
    /// How the conversation that makes a style opens.
    func styleWelcome(_ welcome: StyleWelcome) -> String
    /// What is sent when the person attaches pictures and writes nothing.
    var styleFromPictures: String { get }
}

public enum StyleWelcome: Sendable, Equatable {
    case raw
    case photo
    case preset(String)
}

/// What the host says about itself, for exports and reports.
public struct HostInfo: Sendable, Equatable {
    /// "1.0.4 (93)"
    public var app: String
    /// "iPhone18,1"
    public var device: String
    /// "iOS 27.1"
    public var system: String

    public init(app: String, device: String, system: String) {
        self.app = app
        self.device = device
        self.system = system
    }
}

/// The person's photo library, written to and never read.
public protocol PhotoLibraryWriter: Sendable {
    /// Asks to add photos (never to read them). False when the person said no.
    func requestAddAccess() async -> Bool
    /// Adds these files, each as a photo with its capture details.
    func add(_ files: [URL]) async throws
}

/// Who the person is, for Oscuru's server: the app store's signed word, and the identifier it
/// gives this person for this app (the same on every device and after reinstalling).
public struct Known: Sendable, Equatable {
    public var token: String
    public var user: String

    public init(token: String, user: String) {
        self.token = token
        self.user = user
    }
}

public protocol Identity: Sendable {
    /// Who the person is, as the store has it (it may fetch it, without asking anything).
    func current() async throws -> Known
    /// Asks the store afresh, which may ask the person to sign in.
    func verify() async throws -> Known
}

/// An identity the store has already vouched for.
public struct FixedIdentity: Identity {
    public let known: Known
    public init(known: Known) {
        self.known = known
    }
    public func current() async throws -> Known { known }
    public func verify() async throws -> Known { known }
}

/// The credit packs on sale: consumables in App Store Connect. What each gives is the server's to
/// say (`PACKS` in server/src/apple.ts); a pack's credits are in its name.
public enum CreditPack {
    /// In the order they are shown.
    public static let ids = ["com.rudilosso.oscuru.credits.250", "com.rudilosso.oscuru.credits.500", "com.rudilosso.oscuru.credits.1000"]

    /// How many credits a pack gives: the number its product ID ends with.
    public static func credits(_ id: String) -> Int { Int(id.split(separator: ".").last ?? "") ?? 0 }
}

/// A purchase the store has made and the server may not have yet. `finish` tells the store it is
/// delivered; until then the store hands it over again.
public struct PendingPurchase: Sendable {
    public var productID: String
    /// The store's signed transaction, which the server checks.
    public var signed: String
    public var finish: @Sendable () async -> Void

    public init(productID: String, signed: String, finish: @escaping @Sendable () async -> Void) {
        self.productID = productID
        self.signed = signed
        self.finish = finish
    }
}

/// How a purchase asked of the store ended.
public enum PurchaseOutcome: Sendable {
    case purchased(PendingPurchase)
    /// Waiting for someone's approval (Ask to Buy): it arrives later, among `PurchaseService.updates`.
    case pending
    case cancelled
}

/// The store, for buying credit.
public protocol PurchaseService: Sendable {
    /// Buys a pack, with the store's own sheet.
    func purchase(_ productID: String) async throws -> PurchaseOutcome
    /// Purchases not yet delivered (left unfinished, approved later, bought on another device),
    /// for as long as the app runs.
    func updates() -> AsyncStream<PendingPurchase>
}

/// How the application reaches Oscuru's server.
public struct ServerAccess: Sendable {
    public var base: String
    public var transport: HTTPTransport
    /// Streams the model's answers; nil where answers come whole.
    public var stream: HTTPStreamTransport?
    /// How a streamed request watches its connection.
    public var watch: @Sendable () -> StreamWatch
    /// Waits before a failed request is sent again: `seconds`, or less when the host has reason to
    /// think it would get through now (the network is back, the app is back on screen).
    public var pause: @Sendable (Double) async throws -> Void

    public init(
        base: String = OscuruServer.base, transport: @escaping HTTPTransport, stream: HTTPStreamTransport? = nil,
        watch: @escaping @Sendable () -> StreamWatch = { StreamWatch() },
        pause: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.base = base
        self.transport = transport
        self.stream = stream
        self.watch = watch
        self.pause = pause
    }
}

/// Everything the application needs from its host, gathered once at launch.
public struct Services {
    public var root: URL
    public var engine: any PhotoEngine
    public var identity: any Identity
    public var server: ServerAccess
    public var store: any KeyValueStore
    public var phrasebook: any Phrasebook
    public var host: HostInfo
    public var photoLibrary: any PhotoLibraryWriter
    public var purchases: any PurchaseService
    public var camera: @MainActor () -> any CaptureDevice
    /// Plays back a prepared conversation instead of asking Oscuru's server (UI tests, journeys).
    public var model: (any ModelClient)?
    /// Where files on their way out (exports, reports) are made.
    public var temporary: URL

    public init(
        root: URL, engine: any PhotoEngine, identity: any Identity, server: ServerAccess, store: any KeyValueStore, phrasebook: any Phrasebook,
        host: HostInfo, photoLibrary: any PhotoLibraryWriter, purchases: any PurchaseService, camera: @escaping @MainActor () -> any CaptureDevice,
        model: (any ModelClient)? = nil, temporary: URL = FileManager.default.temporaryDirectory
    ) {
        self.root = root
        self.engine = engine
        self.identity = identity
        self.server = server
        self.store = store
        self.phrasebook = phrasebook
        self.host = host
        self.photoLibrary = photoLibrary
        self.purchases = purchases
        self.camera = camera
        self.model = model
        self.temporary = temporary
    }
}

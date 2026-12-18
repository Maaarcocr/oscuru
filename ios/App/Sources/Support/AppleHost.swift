import CoreGraphics
import Foundation
import OscuruCore
import OscuruEngine
import OscuruFlow
import Photos
import StoreKit
import UIKit

// What the iPhone gives the application (`Services`): the engine, the App Store, the photo
// library, the network, the camera and the words of the string catalog.

/// The engine, as the application asks for pictures: on screen a `CGImage`.
final class EngineAdapter: PhotoEngine, @unchecked Sendable {
    let engine: Engine

    init(engine: Engine) {
        self.engine = engine
    }

    private static func rect(_ region: FrameRegion?) -> CGRect? {
        region.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
    }

    func open(id: String, url: URL) throws -> PhotoInfo { try engine.open(id: id, url: url) }
    func close(id: String) { engine.close(id: id) }
    func with<T>(_ url: URL, _ work: (String, PhotoInfo) throws -> T) throws -> T { try engine.with(url, work) }

    func picture(id: String, state: EditingState, defaults: PhotoDefaults, edge: Double) throws -> Picture {
        let image = try engine.image(id: id, state: state, defaults: defaults, options: RenderOptions(maxEdge: edge))
        return Picture(width: image.width, height: image.height, image: image)
    }

    func jpeg(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: FrameRegion?, quality: Double) throws -> Data {
        try engine.jpeg(id: id, state: state, defaults: defaults, options: RenderOptions(maxEdge: maxEdge, region: Self.rect(region)), quality: quality)
    }

    func bitmap(id: String, state: EditingState, defaults: PhotoDefaults) throws -> (pixels: Data, width: Int, height: Int) {
        try engine.bitmap(id: id, state: state, defaults: defaults)
    }

    func maskPreview(
        id: String, state: EditingState, defaults: PhotoDefaults, mask: Mask, maxEdge: Double, region: FrameRegion?
    ) throws -> (jpeg: Data, coverage: Double) {
        try engine.maskPreview(id: id, state: state, defaults: defaults, mask: mask, options: RenderOptions(maxEdge: maxEdge, region: Self.rect(region)))
    }

    func depth(id: String, state: EditingState, defaults: PhotoDefaults, maxEdge: Double, region: FrameRegion?) throws -> Data? {
        try engine.jpeg(id: id, state: state, defaults: defaults, options: RenderOptions(maxEdge: maxEdge, region: Self.rect(region), depth: true))
    }

    func frameReports(id: String, state: EditingState) throws -> [Int: FrameReport]? { try engine.frameReports(id: id, state: state) }

    func export(id: String, state: EditingState, defaults: PhotoDefaults, to url: URL) throws {
        _ = try engine.export(id: id, state: state, defaults: defaults, to: url)
    }

    func letGo() { engine.letGo() }
}

extension Picture {
    /// The picture as the engine drew it.
    var cgImage: CGImage { image as! CGImage }
}

/// The App Store's word, through StoreKit.
struct AppStoreIdentity: Identity {
    func current() async throws -> Known { Self.known(try await AppTransaction.shared) }

    func verify() async throws -> Known { Self.known(try await AppTransaction.refresh()) }

    private static func known(_ result: VerificationResult<AppTransaction>) -> Known {
        // The server checks Apple's signature itself.
        Known(token: result.jwsRepresentation, user: result.unsafePayloadValue.appTransactionID)
    }
}

/// Credit packs bought through StoreKit.
struct AppStorePurchases: PurchaseService {
    struct NotOnSale: Error {}

    private static func pending(_ result: VerificationResult<StoreKit.Transaction>) -> PendingPurchase {
        // Apple's signature is checked by the server, so what StoreKit could not check here goes too.
        let transaction = result.unsafePayloadValue
        return PendingPurchase(productID: transaction.productID, signed: result.jwsRepresentation) { await transaction.finish() }
    }

    func purchase(_ productID: String) async throws -> PurchaseOutcome {
        guard let product = try await Product.products(for: [productID]).first else { throw NotOnSale() }
        switch try await product.purchase() {
        case .success(let result): return .purchased(Self.pending(result))
        case .pending: return .pending
        case .userCancelled: return .cancelled
        @unknown default: return .cancelled
        }
    }

    /// Those left unfinished (the app closed, or the server was out of reach), then each one as it
    /// comes (approved by a parent, bought on another device).
    func updates() -> AsyncStream<PendingPurchase> {
        AsyncStream { continuation in
            let task = Task {
                for await result in StoreKit.Transaction.unfinished { continuation.yield(Self.pending(result)) }
                for await result in StoreKit.Transaction.updates { continuation.yield(Self.pending(result)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// The person's photo library, added to and never read.
struct PhotoLibrary: PhotoLibraryWriter {
    func requestAddAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return status == .authorized || status == .limited
    }

    func add(_ files: [URL]) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            for url in files {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = url.lastPathComponent
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: options)
            }
        }
    }
}

/// The words of the string catalog the application keeps or sends.
struct CatalogPhrasebook: Phrasebook {
    func message(for error: ModelError) -> String { L10n.message(for: error) }
    var promptIdeas: [SavedPrompt] { L10n.promptIdeas }

    func styleWelcome(_ welcome: StyleWelcome) -> String {
        switch welcome {
        case .raw: String(localized: .styleWelcomeRaw)
        case .photo: String(localized: .styleWelcomePhoto)
        case .preset(let name): String(localized: .styleWelcomePreset(name))
        }
    }

    var styleFromPictures: String { String(localized: .styleFromPictures) }
}

extension HostInfo {
    /// This app on this iPhone.
    @MainActor static var current: HostInfo {
        let bundle = Bundle.main.infoDictionary ?? [:]
        var machine = utsname()
        uname(&machine)
        let model = withUnsafeBytes(of: &machine.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return HostInfo(
            app: "\(bundle["CFBundleShortVersionString"] as? String ?? "?") (\(bundle["CFBundleVersion"] as? String ?? "?"))", device: model,
            system: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
    }
}

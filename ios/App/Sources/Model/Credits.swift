import Foundation
import StoreKit

/// The credit packs on sale: consumables in App Store Connect. What each gives is the server's to
/// say (`PACKS` in server/src/apple.ts); a pack's credits are in its name.
enum CreditPack {
    /// In the order they are shown.
    static let ids = ["com.rudilosso.oscuru.credits.250", "com.rudilosso.oscuru.credits.500", "com.rudilosso.oscuru.credits.1000"]

    /// How many credits a pack gives: the number its product ID ends with.
    static func credits(_ id: String) -> Int { Int(id.split(separator: ".").last ?? "") ?? 0 }
}

/// Who the person is, for Oscuru's server: the app transaction's signed form, and the Apple ID's
/// identifier for this app (the same on every device and after reinstalling).
struct Known: Sendable {
    var token: String
    var user: String
}

protocol Identity: Sendable {
    /// Who the person is, as StoreKit has it (it may fetch it, without asking anything).
    func current() async throws -> Known
    /// Asks the App Store afresh, which may ask the person to sign in.
    func verify() async throws -> Known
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

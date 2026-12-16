import Foundation
import Observation

/// What the application asks of the platform's own screens: a picker, the file browser, the
/// share sheet. The application asks and waits; the host shows the system's screen for the
/// request and answers it once, with what the person chose or with `.cancelled`. A host that has
/// nothing to show (the command line) answers from its fixtures.
@MainActor
@Observable
public final class PlatformRequests {
    public enum Kind: Equatable, Sendable {
        /// Photos from the person's photo library, as their files (RAW where there is one).
        case photos
        /// Photo files from the file browser.
        case photoFiles
        /// A Lightroom preset file (.xmp, .lrtemplate, or a DNG carrying one).
        case preset
        /// Pictures with the look a style should have, at most `max`, made small.
        case references(max: Int)
        /// Files to the system's share sheet.
        case share([URL])
    }

    public struct Request: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let kind: Kind
        /// The screen that asked, so the host shows the request where that screen is.
        public let owner: String
    }

    /// A file the person picked, copied where the application owns it (the platform's grant to
    /// the original ends with the request); the application deletes it when done.
    public struct PickedFile: Equatable, Sendable {
        public var url: URL
        /// Its own name; nil for a photo from a photo library, whose files are named at random.
        public var name: String?

        public init(url: URL, name: String?) {
            self.url = url
            self.name = name
        }
    }

    public enum Answer: Sendable {
        case files([PickedFile])
        /// Small JPEGs, in the order chosen.
        case pictures([Data])
        /// A preset file's contents and name.
        case preset(Data, fileName: String)
        /// The share sheet closed.
        case done
        case cancelled
        case failed(String)
    }

    /// Requests waiting for an answer, oldest first.
    public private(set) var pending: [Request] = []
    private var waiting: [UUID: CheckedContinuation<Answer, Never>] = [:]

    public init() {}

    /// Asks the host and waits for its answer. A task cancelled meanwhile gets `.cancelled` and
    /// the request is withdrawn.
    public func ask(_ kind: Kind, from owner: String) async -> Answer {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting[id] = continuation
                pending.append(Request(id: id, kind: kind, owner: owner))
            }
        } onCancel: {
            Task { @MainActor in self.answer(id, .cancelled) }
        }
    }

    /// The host's answer. A second answer to the same request, or one to a request withdrawn, is ignored.
    public func answer(_ id: UUID, _ answer: Answer) {
        pending.removeAll { $0.id == id }
        waiting.removeValue(forKey: id)?.resume(returning: answer)
    }

    /// The oldest request from `owner` that `matches`.
    public func first(from owner: String, where matches: (Kind) -> Bool) -> Request? {
        pending.first { $0.owner == owner && matches($0.kind) }
    }
}

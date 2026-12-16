import Foundation

/// Where the app's work with the engine runs: off Swift's few worker threads, in a lane per photo.
/// A render waits for its photo (the engine draws a photo one thing at a time); on a worker thread
/// that wait would hold the thread, and once they are all held everything else the app does stalls
/// with them: the library's thumbnails, other photos' pictures, their conversations. Here it holds
/// a thread of its own. Work on one photo runs one thing at a time, and photos do not wait for each other.
/// Work whose caller has stopped waiting (a card scrolled away, a picture already replaced) is
/// dropped when its turn comes instead of being drawn for nobody. What is on screen goes before
/// previews that can wait (`Priority`).
public enum Rendering {
    private static let lanes = Lanes()

    /// How soon work runs among the work waiting on its photo.
    public enum Priority: Sendable {
        /// What is on screen now: a card, the photo filling the screen, a step of the assistant.
        case shown
        /// What can wait: a style's tile, a thumbnail, closing the photo. Runs when nothing shown
        /// is waiting, so trying a style is never held up by every tile being drawn again.
        case preview
    }

    /// Runs `work` in its turn among the work on `photo` (any name that stands for one), and returns what it gives.
    public static func run<T: Sendable>(for photo: String, priority: Priority = .shown, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        let dropped = Flag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lanes.add(photo, priority) {
                    if dropped.isSet {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(with: Result { try work() })
                    }
                }
            }
        } onCancel: {
            dropped.set()
        }
    }

    /// The same, for work whose failure is nothing: nil when it failed or was dropped.
    public static func value<T: Sendable>(for photo: String, priority: Priority = .shown, _ work: @escaping @Sendable () throws -> T?) async -> T? {
        (try? await run(for: photo, priority: priority, work)) ?? nil
    }

    /// Work that nothing waits for (closing a photo), after everything already waiting on it.
    public static func later(for photo: String, _ work: @escaping @Sendable () -> Void) {
        lanes.add(photo, .preview, work)
    }

    /// How much work each photo has queued or under way, by the name it was queued under.
    public static var queued: [String: Int] { lanes.queued }

    /// Set once, from any thread.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// For each photo with work waiting, its work in two lines (shown, then preview), each in
    /// order, run one at a time on a thread of its own.
    private final class Lanes: @unchecked Sendable {
        private struct Lane {
            var shown: [@Sendable () -> Void] = []
            var preview: [@Sendable () -> Void] = []
            var running = false
            var waiting: Int { shown.count + preview.count + (running ? 1 : 0) }
        }

        private let lock = NSLock()
        private var lanes: [String: Lane] = [:]
        private let threads = DispatchQueue(label: "oscuru.rendering", qos: .userInitiated, attributes: .concurrent)

        var queued: [String: Int] { lock.withLock { lanes.mapValues(\.waiting) } }

        func add(_ photo: String, _ priority: Priority, _ work: @escaping @Sendable () -> Void) {
            let start = lock.withLock {
                var lane = lanes[photo] ?? Lane()
                switch priority {
                case .shown: lane.shown.append(work)
                case .preview: lane.preview.append(work)
                }
                let start = !lane.running
                lane.running = true
                lanes[photo] = lane
                return start
            }
            if start { threads.async { self.drain(photo) } }
        }

        /// Runs the photo's work until none is left, shown work first.
        private func drain(_ photo: String) {
            while let work = next(photo) { work() }
        }

        private func next(_ photo: String) -> (@Sendable () -> Void)? {
            lock.withLock {
                guard var lane = lanes[photo] else { return nil }
                let work: (@Sendable () -> Void)?
                if !lane.shown.isEmpty {
                    work = lane.shown.removeFirst()
                } else if !lane.preview.isEmpty {
                    work = lane.preview.removeFirst()
                } else {
                    work = nil
                }
                if let work {
                    lanes[photo] = lane
                    return work
                }
                lanes[photo] = nil
                return nil
            }
        }
    }
}

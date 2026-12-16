import Foundation
import Observation

/// What happened lately, for seeing why things are slow or stuck: the assistant's runs and steps,
/// and whatever the host notes (the network, the app leaving the screen). Settings → Diagnostics
/// shows it and shares it. Words here are for the developer, in English.
@MainActor
@Observable
public final class EventLog {
    public static let shared = EventLog()

    public struct Event: Identifiable, Sendable {
        public let id = UUID()
        public let date: Date
        public let text: String
    }

    /// The latest events, newest last.
    public private(set) var events: [Event] = []
    private static let kept = 400

    public init() {}

    /// Notes something that happened.
    public func log(_ text: String) {
        events.append(Event(date: Date(), text: text))
        if events.count > EventLog.kept { events.removeFirst(events.count - EventLog.kept) }
    }

    /// One line for something that has gone on since `date`: "12s", "3m 05s".
    public nonisolated static func elapsed(since date: Date, now: Date = Date()) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(date)))
        return seconds < 60 ? "\(seconds)s" : String(format: "%dm %02ds", seconds / 60, seconds % 60)
    }
}

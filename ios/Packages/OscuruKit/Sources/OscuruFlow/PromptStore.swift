import Foundation
import Observation

/// An instruction kept to send again with a tap: its words, and a short title for its button when
/// the words are too long or too plain to stand there themselves.
public struct SavedPrompt: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    /// Empty for none: the button then shows the words.
    public var title = ""
    public var text: String

    public init(id: UUID = UUID(), title: String = "", text: String) {
        self.id = id
        self.title = title
        self.text = text
    }

    /// What its button says.
    public var name: String { title.isEmpty ? text : title }
}

/// The person's prompts, above the composer of a photo that has not been given an instruction
/// yet. They start as a few ideas in the app's language, and from the first change on they are
/// whatever the person has made of them.
@MainActor
@Observable
public final class PromptStore {
    public private(set) var prompts: [SavedPrompt]
    /// Where they are kept; nil keeps them only while the app runs (UI tests start from the ideas each time).
    @ObservationIgnored private let defaults: (any KeyValueStore)?
    public static let key = "composer.prompts.titled"
    /// Where a version that knew no titles kept them, as their words alone.
    public static let untitledKey = "composer.prompts"

    public init(defaults: (any KeyValueStore)?, ideas: [SavedPrompt]) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.key), let kept = try? JSONDecoder().decode([SavedPrompt].self, from: data) {
            prompts = kept
        } else if let words = defaults?.stringArray(forKey: Self.untitledKey) {
            prompts = words.map { SavedPrompt(text: $0) }
        } else {
            prompts = ideas
        }
    }

    /// Replaces them all, in this order: each trimmed, and none without words.
    public func set(_ wanted: [SavedPrompt]) {
        let kept = wanted.compactMap { prompt -> SavedPrompt? in
            let text = prompt.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return SavedPrompt(id: prompt.id, title: prompt.title.trimmingCharacters(in: .whitespacesAndNewlines), text: text)
        }
        guard kept != prompts else { return }
        prompts = kept
        if let data = try? JSONEncoder().encode(kept) { defaults?.set(data, forKey: Self.key) }
    }
}

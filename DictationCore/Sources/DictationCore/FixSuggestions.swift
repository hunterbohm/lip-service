import Foundation

/// Words proposed from the user's fixes, waiting for a yes before they go into the dictionary. Kept in memory only,
/// so nothing a fix noticed is written anywhere until the user adds it. An ignored word is not proposed again until
/// the app restarts.
public struct FixSuggestions: Equatable, Sendable {
    /// The oldest suggestion goes first once this many wait.
    public static let limit = 5

    public private(set) var waiting: [Vocabulary.Term] = []
    private var ignored: Set<String> = []

    public init() {}

    /// Whether `term` was put in line now. Not when it was ignored, already waits, or the dictionary has the word.
    @discardableResult
    public mutating func propose(_ term: Vocabulary.Term, vocabulary: Vocabulary) -> Bool {
        let key = Self.key(term.text)
        guard !key.isEmpty, !ignored.contains(key), !Self.has(key, in: vocabulary),
              !waiting.contains(where: { Self.key($0.text) == key })
        else { return false }
        waiting.append(term)
        if waiting.count > Self.limit { waiting.removeFirst(waiting.count - Self.limit) }
        return true
    }

    /// A stale menu action must not add a word that was dismissed or superseded.
    public mutating func accept(_ term: Vocabulary.Term) -> Vocabulary.Term? {
        guard let index = waiting.firstIndex(of: term) else { return nil }
        return waiting.remove(at: index)
    }

    public mutating func ignore(_ text: String) {
        let key = Self.key(text)
        guard !key.isEmpty else { return }
        ignored.insert(key)
        waiting.removeAll { Self.key($0.text) == key }
    }

    /// Drops suggestions the dictionary has gained since, such as a word the user added by hand.
    public mutating func prune(against vocabulary: Vocabulary) {
        waiting.removeAll { Self.has(Self.key($0.text), in: vocabulary) }
    }

    /// What adding `term` does to the dictionary: nil when it already holds the word, so an entry the user made or
    /// edited by hand is never replaced by a learned one.
    public static func adding(_ term: Vocabulary.Term, to vocabulary: Vocabulary) throws(TermProblem) -> Vocabulary? {
        if has(key(term.text), in: vocabulary) { return nil }
        var updated = vocabulary
        try updated.save(term, replacing: nil)
        return updated
    }

    private static func has(_ key: String, in vocabulary: Vocabulary) -> Bool {
        vocabulary.terms.contains { Self.key($0.text) == key }
    }

    private static func key(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces).lowercased() }
}

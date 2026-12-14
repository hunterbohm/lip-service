import Foundation

/// A one-off user choice. This never creates a dictionary rule.
public struct PronounEdit: Sendable {
    public let location: Int
    public let word: String
    public let replacement: String
    public let preview: String

    public static func choices(in text: String) -> [Self] {
        let parts = text.split(whereSeparator: { $0.isWhitespace })
        var options: [Self] = []
        for i in parts.indices.reversed() {
            let part = parts[i]
            let word = String(part.prefix(while: { $0.isLetter }))
            guard ["I", "i", "it", "It"].contains(word),
                  part.dropFirst(word.count).allSatisfy({ ",.?!;:…".contains($0) }) else { continue }
            let start = i == 0 || parts[i-1].last.map { ".!?".contains($0) } == true
            let new = word.lowercased() == "it" ? "I" : (start ? "It" : "it")
            let preceding = parts[max(0,i-2)..<i].joined(separator:" ").suffix(26)
            let following = parts[(i+1)..<min(i+4,parts.count)].joined(separator:" ").prefix(36)
            let preview = [String(preceding), "\(word) → \(new)", String(following)].filter { !$0.isEmpty }.joined(separator:" ")
            options.append(Self(location: part.startIndex.utf16Offset(in: text), word: word,
                                replacement: new, preview: preview))
            if options.count == 12 { break }
        }
        return options
    }

    /// Only the unedited insertion, exactly where it was confirmed, can be changed.
    public func range(in field: String, inserted: String, start: Int) -> NSRange? {
        let source = field as NSString
        let count = inserted.utf16.count
        guard start >= 0, start <= source.length, count <= source.length - start,
              source.substring(with: NSRange(location: start, length: count)).utf16.elementsEqual(inserted.utf16),
              location + word.utf16.count <= count else { return nil }
        let range = NSRange(location: start + location, length: word.utf16.count)
        return source.substring(with: range) == word ? range : nil
    }
}

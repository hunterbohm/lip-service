import Foundation

/// Vets each replacement the boosting rescorer made, one at a time, and keeps only those that look like the term
/// the user meant. Everything else goes back to the words the speech model heard, spelled and spaced as heard.
/// When in doubt a replacement is refused: a missed name costs one fix, a swapped everyday phrase ("What's up?"
/// becoming WhatsApp, an everyday noun becoming a name from the screen) corrupts a sentence the speaker said correctly.
///
/// A replacement is a gap between words that raw and boosted text share. It is kept only when its boosted words
/// are exactly one known term and one of these holds:
/// - the heard words spell the term or one of its aliases, ignoring case, spaces and punctuation ("post hog");
/// - the heard words sound like the term, by the same sound key the vendored rescorer uses ("in physical");
/// - the heard words are as many as the term's, none is an everyday word or a contraction, each starts with the
///   same sound as its term word and is at least `fuzzyFloor` similar to it ("Obsidien").
/// So several words never collapse into a term, or one word split into several, unless they spell or sound like
/// it exactly.
public struct CorrectionPolicy: Sendable {
    public enum Source: Sendable { case saved, screen }

    /// How similar a heard word must be to a term word for a replacement that neither spells nor sounds like it.
    /// Names from the screen are unvetted, so they need more.
    public static let savedFuzzyFloor = 0.75
    public static let screenFuzzyFloor = 0.85

    struct Entry: Sendable {
        var text: String
        var words: [String]
        var compact: String
        var sound: String
        var aliasCompacts: Set<String>
        var source: Source
    }

    private let entries: [String: Entry]
    private let minSimilarity: Double

    /// `screenNames` that repeat a saved term count as the saved term.
    public init(vocabulary: Vocabulary?, screenNames: [String] = []) {
        var entries: [String: Entry] = [:]
        for term in vocabulary?.terms ?? [] {
            Self.add(term.text, aliases: term.aliases, source: .saved, to: &entries)
        }
        for name in screenNames { Self.add(name, aliases: [], source: .screen, to: &entries) }
        self.entries = entries
        minSimilarity = vocabulary?.minSimilarity ?? Vocabulary.defaultMinSimilarity
    }

    private static func add(_ text: String, aliases: [String], source: Source, to entries: inout [String: Entry]) {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let key = words.joined(separator: " ").lowercased()
        let compact = compact(text)
        guard !words.isEmpty, !compact.isEmpty, entries[key] == nil else { return }
        entries[key] = Entry(text: text, words: words, compact: compact, sound: soundKey(compact),
                             aliasCompacts: Set(aliases.map(Self.compact).filter { !$0.isEmpty }), source: source)
    }

    /// The boosted text with every refused replacement put back as heard. Nil when nothing is kept, so the caller
    /// uses the raw text unchanged.
    public func vet(raw: String, boosted: String?) -> String? {
        guard let boosted, boosted != raw else { return nil }
        let rawWords = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        let boostedWords = boosted.split(whereSeparator: \.isWhitespace).map(String.init)
        var output: [String] = []
        var kept = false
        var previous = (raw: 0, boosted: 0)
        // Bounded on long recordings: a stretch it cannot pair stays one gap, which `resolve` keeps as heard.
        let anchors = WordAlignment.commonWords(rawWords.map(Self.compact), boostedWords.map(Self.compact),
                                                emptyMatches: false)
        for anchor in anchors + [(rawWords.count, boostedWords.count)] {
            let heard = Array(rawWords[previous.raw..<anchor.0]), written = Array(boostedWords[previous.boosted..<anchor.1])
            let resolved = resolve(heard: heard, written: written)
            output += resolved
            kept = kept || resolved != heard
            guard anchor.0 < rawWords.count, anchor.1 < boostedWords.count else { break }
            // Shared letters: a change of case or punctuation only, which counts as a replacement of one word.
            let (heardWord, writtenWord) = (rawWords[anchor.0], boostedWords[anchor.1])
            let replacement = heardWord == writtenWord ? nil : accepted(heard: [heardWord], written: [writtenWord])
            output += replacement ?? [heardWord]
            kept = kept || (replacement.map { $0 != [heardWord] } ?? false)
            previous = (anchor.0 + 1, anchor.1 + 1)
        }
        guard kept else { return nil }
        let text = output.joined(separator: " ")
        return text == raw ? nil : text
    }

    /// Longest span, in words, on either side of one replacement.
    static let maxSpan = 4

    /// One gap between shared words, which may hold several replacements next to each other ("What's up? Profit
    /// Pilot" written as "WhatsApp ProfitPilot"). Pairs the gap into the most kept replacements, in order. Every
    /// heard word outside a kept replacement is written as heard, and every other written word is dropped.
    func resolve(heard: [String], written: [String]) -> [String] {
        guard !heard.isEmpty, !written.isEmpty, heard.count <= 24, written.count <= 24 else { return heard }
        let (h, w) = (heard.count, written.count)
        // best[i][j]: most kept replacements in heard[i...] and written[j...], with the step that reaches it.
        var best = Array(repeating: Array(repeating: (kept: 0, step: Step.end), count: w + 1), count: h + 1)
        for i in stride(from: h, through: 0, by: -1) {
            for j in stride(from: w, through: 0, by: -1) where i < h || j < w {
                var choice = i < h ? (kept: best[i + 1][j].kept, step: Step.keepHeard) : (kept: -1, step: Step.end)
                if j < w, best[i][j + 1].kept > choice.kept { choice = (kept: best[i][j + 1].kept, step: .dropWritten) }
                for a in 1...Self.maxSpan where i + a <= h {
                    for b in 1...Self.maxSpan where j + b <= w && best[i + a][j + b].kept + 1 > choice.kept {
                        if let words = accepted(heard: Array(heard[i..<(i + a)]), written: Array(written[j..<(j + b)])) {
                            choice = (kept: best[i + a][j + b].kept + 1, step: .replace(a, b, words))
                        }
                    }
                }
                best[i][j] = choice
            }
        }
        var output: [String] = []
        var (i, j) = (0, 0)
        while i < h || j < w {
            switch best[i][j].step {
            case .keepHeard:
                output.append(heard[i])
                i += 1
            case .dropWritten: j += 1
            case .replace(let a, let b, let words):
                output += words
                (i, j) = (i + a, j + b)
            case .end: return output
            }
        }
        return output
    }

    private enum Step {
        case end, keepHeard, dropWritten
        case replace(Int, Int, [String])
    }

    /// The words to write for one replacement, with the heard words' outer punctuation, or nil to keep them.
    func accepted(heard: [String], written: [String]) -> [String]? {
        guard !heard.isEmpty, !written.isEmpty, let entry = term(written) else { return nil }
        guard matches(heard: heard, entry: entry) else { return nil }
        var words = entry.words
        let leading = String(heard[0].prefix { !$0.isLetter && !$0.isNumber })
        let trailing = String(heard[heard.count - 1].reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed())
        words[0] = leading + words[0]
        words[words.count - 1] += trailing
        return words
    }

    /// The known term the written words spell exactly, ignoring case and outer punctuation.
    func term(_ written: [String]) -> Entry? {
        var key = String(written.joined(separator: " ").lowercased().drop { !$0.isLetter && !$0.isNumber })
        while let last = key.last, !last.isLetter, !last.isNumber { key.removeLast() }
        return entries[key]
    }

    func matches(heard: [String], entry: Entry) -> Bool {
        let compact = Self.compact(heard.joined())
        guard !compact.isEmpty else { return false }
        if entry.source == .screen, heard.count != entry.words.count { return false }
        if compact == entry.compact || entry.aliasCompacts.contains(compact) { return true }
        // A contraction is everyday speech. Only an exact spelling above may replace it.
        if heard.contains(where: Self.isContraction) { return false }
        if entry.source == .saved, Self.soundKey(compact) == entry.sound { return true }
        // Two distinctive components of a saved compound can differ by one sound.
        // Never apply this exception to a screen hint, contraction or short phrase.
        if entry.source == .saved, entry.words.count == 1, heard.count == 2,
           heard.allSatisfy({ Self.compact($0).count >= 4 }),
           compact.count >= 10, Self.soundKey(compact).first == entry.sound.first {
            return Self.similarity(Self.soundKey(compact), entry.sound) >= max(0.90, minSimilarity)
        }
        guard heard.count == entry.words.count else { return false }
        let floor = max(entry.source == .screen ? Self.screenFuzzyFloor : Self.savedFuzzyFloor, minSimilarity)
        return zip(heard, entry.words).allSatisfy { pair in
            let (heardWord, termWord) = pair
            let a = Self.compact(heardWord), b = Self.compact(termWord)
            if a == b { return true }
            guard !a.isEmpty, !b.isEmpty, !CommonWords.contains(a) else { return false }
            if entry.source == .screen { return Self.similarity(a, b) >= floor }
            let (soundA, soundB) = (Self.soundKey(a), Self.soundKey(b))
            guard soundA.first == soundB.first else { return false }
            return max(Self.similarity(a, b), Self.similarity(soundA, soundB)) >= floor
        }
    }

    static func isContraction(_ word: String) -> Bool {
        let letters = word.drop { !$0.isLetter }
        guard let mark = letters.firstIndex(where: { $0 == "'" || $0 == "’" }) else { return false }
        return letters[letters.index(after: mark)...].contains(where: \.isLetter)
    }

    /// Lowercased letters and digits.
    static func compact(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    /// 1 minus the edit distance over the longer length.
    static func similarity(_ a: String, _ b: String) -> Double {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty, !b.isEmpty else { return a.isEmpty && b.isEmpty ? 1 : 0 }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var next = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                next[j] = min(row[j] + 1, next[j - 1] + 1, row[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            row = next
        }
        return 1 - Double(row[b.count]) / Double(max(a.count, b.count))
    }

    /// The vendored rescorer's sound key (scripts/fetch-deps.sh, fifth patch): ph and f, ck and c and q as k, c
    /// before e, i or y and z as s, x as ks, y after the first letter as i, and a doubled sound once.
    static func soundKey(_ text: String) -> String {
        let letters = Array(text.lowercased().filter { $0.isLetter || $0.isNumber })
        var key: [Character] = []
        var index = 0
        while index < letters.count {
            let letter = letters[index]
            let next: Character? = index + 1 < letters.count ? letters[index + 1] : nil
            let sounds: [Character]
            switch letter {
            case "p" where next == "h", "c" where next == "k":
                sounds = [letter == "p" ? "f" : "k"]
                index += 1
            case "c": sounds = [next.map { "eiy".contains($0) } == true ? "s" : "k"]
            case "q": sounds = ["k"]
            case "x": sounds = ["k", "s"]
            case "z": sounds = ["s"]
            case "y" where !key.isEmpty: sounds = ["i"]
            default: sounds = [letter]
            }
            for sound in sounds where key.last != sound { key.append(sound) }
            index += 1
        }
        return String(key)
    }
}

import Foundation

/// A pair of fresh decodes may settle one ambiguous pronoun. Require both
/// to agree on every word and align their timing to the original recording.
/// Only the pronoun is taken from the replays. Original punctuation survives.
public enum PronounCheck {
    public static let slower = 0.95
    public static let faster = 1.05
    private static let reach = 2
    public struct Candidate: Sendable {
        fileprivate let text: String
        fileprivate let range: Range<String.Index>
        fileprivate let keys: [String]
        fileprivate let index: Int
        fileprivate let start: Double
        fileprivate let primary: Double
        fileprivate let alternative: String

        public func support(text: String, tokens: [TimedToken], confidence: [Float], speed: Double) -> Double? {
            guard confidence.count == tokens.count, speed.isFinite else { return nil }
            let parts = split(text).filter { !$0.key.isEmpty }
            let spans = words(tokens, confidence)
            guard parts.count == keys.count, spans.count == keys.count,
                  parts[index].core == alternative || (alternative == "it" && parts[index].core == "It") else { return nil }
            for i in keys.indices {
                let expected = i == index ? alternative.lowercased() : keys[i]
                guard spans[i].key == expected, parts[i].key == expected else { return nil }
            }
            let word = spans[index]
            guard abs(word.start * speed - start) <= 0.24, (0.50...1).contains(word.score) else { return nil }
            return word.score
        }

        public func confirmed(slowerScore: Double, fasterScore: Double) -> String? {
            guard (0.50...1).contains(slowerScore), (0.50...1).contains(fasterScore),
                  (slowerScore + fasterScore) / 2 >= primary + 0.05 else { return nil }
            return text.replacingCharacters(in: range, with: alternative)
        }
    }

    /// The one candidate of a short recording, replayed whole. Nil when there are two or more.
    public static func candidate(text: String, tokens: [TimedToken], confidence: [Float]) -> Candidate? {
        guard let scan = scan(text: text, tokens: tokens, confidence: confidence), scan.found.count == 1 else { return nil }
        let (i, to) = scan.found[0]
        let range = scan.runs[i].whole.lowerBound..<scan.runs[i].coreEnd
        return Candidate(text: text, range: range, keys: scan.spoken.map(\.key), index: i, start: scan.spoken[i].start,
                         primary: scan.spoken[i].score, alternative: spelling(to, in: text, at: range.lowerBound))
    }

    /// Recordings up to this long replay whole, with one candidate at most. Longer ones replay a short window
    /// around every candidate, so a replay costs the same wherever the pronoun falls.
    public static let wholeReplaySeconds = 14.0
    /// Words of audio a local replay decodes beyond the words it must match, on each side, so a word cut at the
    /// window's edge never has to match.
    private static let margin = 1
    /// The most audio a local replay decodes on either side of its pronoun, however slowly the words came.
    private static let maxSide = 3.0
    /// Audio kept before the first word or after the last one of the recording.
    private static let edgePad = 0.3

    /// One weak pronoun of a long recording, rechecked on a replay of the audio around it. The replays must
    /// repeat its neighbors, `reach` words each side, around the other pronoun, heard at the same time. Words
    /// beyond them may differ, because the window cuts them.
    public struct Local: Sendable {
        /// The samples to replay, from the recording as decoded.
        public let samples: Range<Int>
        fileprivate let offset: Double
        fileprivate let context: [String]
        fileprivate let at: Int
        fileprivate let start: Double
        fileprivate let primary: Double
        fileprivate let alternative: String
        fileprivate let edit: Edit

        /// The replay's text and tokens, timed from the start of `samples` as resampled at `speed`.
        public func support(text: String, tokens: [TimedToken], confidence: [Float], speed: Double) -> Double? {
            guard confidence.count == tokens.count, speed.isFinite else { return nil }
            let parts = split(text).filter { !$0.key.isEmpty }
            let spans = words(tokens, confidence)
            guard parts.count == spans.count, zip(parts, spans).allSatisfy({ $0.key == $1.key }) else { return nil }
            let places = occurrences(of: context, in: spans.map(\.key))
            guard places.count == 1 else { return nil }
            let k = places[0] + at
            guard parts[k].core == alternative || (alternative == "it" && parts[k].core == "It") else { return nil }
            let word = spans[k]
            guard abs(offset + word.start * speed - start) <= 0.24, (0.50...1).contains(word.score) else { return nil }
            return word.score
        }

        public func confirmed(slowerScore: Double, fasterScore: Double) -> Edit? {
            guard (0.50...1).contains(slowerScore), (0.50...1).contains(fasterScore),
                  (slowerScore + fasterScore) / 2 >= primary + 0.05 else { return nil }
            return edit
        }
    }

    /// One confirmed pronoun: the raw text's `word`th word, written `heard`, becomes the other pronoun.
    public struct Edit: Sendable, Equatable {
        fileprivate let word: Int
        fileprivate let heard: String
        fileprivate let to: Pronoun
        fileprivate let context: [String]
        fileprivate let at: Int
    }

    /// A local replay's decode: text, tokens and their confidence, timed in the replay's own seconds.
    public struct Replay: Sendable {
        public var text: String
        public var tokens: [TimedToken]
        public var confidence: [Float]
        public init(text: String, tokens: [TimedToken], confidence: [Float]) {
            (self.text, self.tokens, self.confidence) = (text, tokens, confidence)
        }
    }

    public struct Outcome: Sendable, Equatable {
        public var edits: [Edit] = []
        /// Candidates that got at least one replay. For the bench.
        public var replayed = 0
        public var lastWindowEnd = 0.0
        public init() {}
    }

    /// Every separated candidate of a long recording, each with its own window of `sampleCount` samples.
    public static func locals(text: String, tokens: [TimedToken], confidence: [Float], sampleCount: Int) -> [Local] {
        guard let scan = scan(text: text, tokens: tokens, confidence: confidence) else { return [] }
        let spans = scan.spoken, keys = spans.map(\.key), n = spans.count, rate = Recording.sampleRate
        return scan.found.compactMap { found -> Local? in
            let i = found.index
            let lo = max(0, i - reach), hi = min(n - 1, i + reach)
            let first = max(0, lo - margin), last = min(n - 1, hi + margin)
            let begin = first > 0 ? (spans[first - 1].end + spans[first].start) / 2 : spans[first].start - edgePad
            let end = last < n - 1 ? (spans[last].end + spans[last + 1].start) / 2 : spans[last].end + edgePad
            guard begin.isFinite, end.isFinite, spans[i].start >= 0, spans[i].start < Double(sampleCount) / rate else { return nil }
            let lower = Int((min(Double(sampleCount), max(0, max(begin, spans[i].start - maxSide) * rate))).rounded(.down))
            let upper = Int((min(Double(sampleCount), max(0, min(end, spans[i].start + maxSide) * rate))).rounded(.up))
            guard lower < upper else { return nil }
            let range = scan.runs[i].whole.lowerBound..<scan.runs[i].coreEnd
            let alternative = spelling(found.to, in: text, at: range.lowerBound)
            var context = Array(keys[lo...hi])
            context[i - lo] = alternative.lowercased()
            let edit = Edit(word: i, heard: String(scan.runs[i].core), to: found.to, context: Array(keys[lo...hi]),
                            at: i - lo)
            return Local(samples: lower..<upper, offset: Double(lower) / rate, context: context, at: i - lo,
                         start: spans[i].start, primary: spans[i].score, alternative: alternative, edit: edit)
        }
    }

    /// Rechecks every candidate of a long recording on its own window, slower then faster, as the short check
    /// does. A candidate the slower replay refutes gets no faster replay. `replay` decodes the window at the speed
    /// and returns nil on failure. Stops at cancellation, keeping what it confirmed.
    public static func recheck(text: String, tokens: [TimedToken], confidence: [Float], sampleCount: Int,
                               replay: (Range<Int>, Double) async -> Replay?) async -> Outcome {
        var outcome = Outcome()
        for local in locals(text: text, tokens: tokens, confidence: confidence, sampleCount: sampleCount) {
            guard !Task.isCancelled else { break }
            outcome.replayed += 1
            outcome.lastWindowEnd = Double(local.samples.upperBound) / Recording.sampleRate
            guard let a = await replay(local.samples, slower),
                  let slowerScore = local.support(text: a.text, tokens: a.tokens, confidence: a.confidence, speed: slower),
                  let b = await replay(local.samples, faster),
                  let fasterScore = local.support(text: b.text, tokens: b.tokens, confidence: b.confidence, speed: faster),
                  let edit = local.confirmed(slowerScore: slowerScore, fasterScore: fasterScore) else { continue }
            outcome.edits.append(edit)
        }
        return outcome
    }

    /// `base` is the raw text, or the raw text after dictionary edits. Each edit lands on its word in `base`, found
    /// by the same neighbors at the same occurrence, and is dropped when a dictionary edit touched them. Every
    /// other character of `base` stays. Linear in the text per edit. Nil when no edit lands.
    public static func apply(_ edits: [Edit], raw: String, onto base: String) -> String? {
        let rawKeys = split(raw).filter { !$0.key.isEmpty }.map(\.key)
        let runs = split(base).filter { !$0.key.isEmpty }, keys = runs.map(\.key)
        var targets: [(range: Range<String.Index>, to: Pronoun)] = []
        for edit in edits {
            let lo = edit.word - edit.at
            guard lo >= 0, lo + edit.context.count <= rawKeys.count,
                  rawKeys[lo..<(lo + edit.context.count)].elementsEqual(edit.context) else { continue }
            let inRaw = occurrences(of: edit.context, in: rawKeys), inBase = occurrences(of: edit.context, in: keys)
            guard inRaw.count == inBase.count, let ordinal = inRaw.firstIndex(of: lo) else { continue }
            let run = runs[inBase[ordinal] + edit.at]
            guard String(run.core) == edit.heard else { continue }
            targets.append((run.whole.lowerBound..<run.coreEnd, edit.to))
        }
        targets.sort { $0.range.lowerBound < $1.range.lowerBound }
        var output = "", cursor = base.startIndex
        for target in targets where target.range.lowerBound >= cursor {
            output += base[cursor..<target.range.lowerBound]
            output += spelling(target.to, in: base, at: target.range.lowerBound)
            cursor = target.range.upperBound
        }
        guard cursor > base.startIndex else { return nil }
        return output + base[cursor...]
    }

    private struct Scan {
        var spoken: [Span]
        var runs: [Run]
        /// Weak standalone pronouns that read as the other one, with that other one.
        var found: [(index: Int, to: Pronoun)]
    }

    private static func scan(text: String, tokens: [TimedToken], confidence: [Float]) -> Scan? {
        guard !tokens.isEmpty, confidence.count == tokens.count else { return nil }
        let runs = split(text).filter { !$0.key.isEmpty }
        let spoken = words(tokens, confidence)
        guard spoken.count >= 3, spoken.count == runs.count,
              zip(spoken, runs).allSatisfy({ $0.key == $1.key }) else { return nil }
        var found: [(index: Int, to: Pronoun)] = []
        for i in spoken.indices {
            guard let from = Pronoun(key: spoken[i].key), ["I","It","it"].contains(String(runs[i].core)),
                  (0..<0.85).contains(spoken[i].score), spoken[i].start.isFinite else { continue }
            let near = max(0, i - reach)...min(spoken.count - 1, i + reach)
            guard !near.contains(where: { $0 != i && Pronoun(key: spoken[$0].key) != nil }) else { continue }
            let to: Pronoun = from == .i ? .it : .i
            guard grammatical(i, to: to, spoken: spoken, runs: runs) else { continue }
            found.append((i, to))
        }
        return Scan(spoken: spoken, runs: runs, found: found)
    }

    private static func spelling(_ to: Pronoun, in text: String, at index: String.Index) -> String {
        to == .i ? "I" : startsSentence(text, at: index) ? "It" : "it"
    }

    /// Start of every place `pattern` appears in `keys`.
    private static func occurrences(of pattern: [String], in keys: [String]) -> [Int] {
        guard !pattern.isEmpty, pattern.count <= keys.count else { return [] }
        return (0...(keys.count - pattern.count)).filter { start in
            pattern.indices.allSatisfy { keys[start + $0] == pattern[$0] }
        }
    }

    public static func resample(_ input: [Float], speed: Double) -> [Float] {
        guard !input.isEmpty, speed == slower || speed == faster else { return input }
        let count = Int(ceil(Double(input.count) / speed))
        return (0..<count).map { index in
            let x = Double(index) * speed
            let base = min(Int(x), input.count - 1)
            // Quantized to 16-bit PCM, as a WAV round trip would give. Only the replays see this, never the
            // decode of the original recording.
            let a = Double(input[base]), b = Double(input[min(base + 1, input.count - 1)])
            let value = a + (x - Double(base)) * (b - a)
            return Float((value * 32768).rounded(.towardZero) / 32768)
        }
    }

    fileprivate enum Pronoun {
        case i, it
        init?(key: String) {
            switch key {
            case "i": self = .i
            case "it": self = .it
            default: return nil
            }
        }
    }

    /// A word from either model: its comparison key, when it was heard, and how sure the model was of it.
    private struct Span {
        var key: String
        var start: Double
        var end: Double
        var score: Double
    }

    /// A whitespace-separated run of the text. `core` is the run without trailing sentence punctuation.
    private struct Run {
        var whole: Range<String.Index>
        var coreEnd: String.Index
        var core: Substring
        var tail: Substring
        var key: String
    }

    private static let closers: Set<Character> = [",", ".", "?", "!", ";", ":", "…"]
    /// Words either pronoun can come right before as a subject.
    private static let shared: Set<String> = [
        "was", "wasn't", "will", "won't", "would", "wouldn't", "could", "couldn't", "can", "can't", "cannot",
        "should", "shouldn't", "might", "must", "may", "did", "didn't", "had", "hadn't",
        "went", "got", "made", "said", "came", "took", "thought", "felt", "knew", "saw", "left", "kept", "meant",
        "ran", "became", "began", "broke", "found", "heard", "lost", "sent", "told", "wrote", "gave", "held", "stood",
    ]
    /// Skipped, at most two, to reach the word that decides the grammar.
    private static let adverbs: Set<String> = [
        "just", "really", "also", "never", "always", "still", "actually", "probably", "definitely", "already",
        "even", "only", "literally", "totally", "honestly", "certainly", "clearly",
    ]
    /// After these "it" is an object, so it never becomes "I".
    private static let prepositions: Set<String> = [
        "to", "for", "with", "at", "of", "on", "in", "about", "from", "by", "into", "onto", "without", "through",
    ]
    /// Before these a clause-final "I" is a subject or complement ("you and I."), so it never becomes "it".
    private static let clauseWords: Set<String> = [
        "and", "or", "but", "than", "as", "so", "because", "if", "when", "then", "that", "um", "uh", "am",
    ]

    private static func grammatical(_ i: Int, to: Pronoun, spoken: [Span], runs: [Run]) -> Bool {
        let tail = runs[i].tail
        let before = i > 0 ? spoken[i - 1].key : nil
        var k = i + 1
        while k < spoken.count, k - i <= 2, runs[k].tail.isEmpty, adverbs.contains(spoken[k].key) { k += 1 }
        let after = tail.isEmpty && k < spoken.count ? spoken[k].key : nil
        func subject(_ word: String) -> Bool {
            shared.contains(word) || (word.count > 3 && word.hasSuffix("ed") && !word.hasSuffix("eed"))
        }
        switch to {
        case .i:
            guard let after, subject(after) else { return false }
            return !prepositions.contains(before ?? "")
        case .it:
            if tail.isEmpty, i + 1 < spoken.count {
                guard let after else { return false }
                return before != "am" && subject(after)
            }
            guard tail.isEmpty || tail.hasPrefix(".") || tail.hasPrefix(","), let before else { return false }
            return !clauseWords.contains(before)
        }
    }

    private static func startsSentence(_ text: String, at index: String.Index) -> Bool {
        guard let last = text[..<index].last(where: { !$0.isWhitespace }) else { return true }
        return [".", "!", "?", "…"].contains(last)
    }

    /// Lowercase letters, digits and inner apostrophes, so "Luckily," and "luckily" compare equal.
    private static func normalized(_ text: some StringProtocol) -> String {
        var out = ""
        for character in text.lowercased() {
            if character == "’" || character == "‘" || character == "'" {
                out.append("'")
            } else if character.isLetter || character.isNumber {
                out.append(character)
            }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
    }

    private static func split(_ text: String) -> [Run] {
        var out: [Run] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard !text[index].isWhitespace else {
                index = text.index(after: index)
                continue
            }
            var end = index
            while end < text.endIndex, !text[end].isWhitespace { end = text.index(after: end) }
            var coreEnd = end
            while coreEnd > index, closers.contains(text[text.index(before: coreEnd)]) {
                coreEnd = text.index(before: coreEnd)
            }
            out.append(Run(whole: index..<end, coreEnd: coreEnd, core: text[index..<coreEnd],
                           tail: text[coreEnd..<end], key: normalized(text[index..<end])))
            index = end
        }
        return out
    }

    /// The primary model's words: a token that starts with a space starts a word. A word's score is the highest
    /// confidence among its spelled pieces, so a confident piece anywhere keeps the word.
    private static func words(_ tokens: [TimedToken], _ confidence: [Float]) -> [Span] {
        var groups: [(text: String, start: Double, end: Double, score: Float?)] = []
        for (token, sure) in zip(tokens, confidence) {
            let spelled = token.text.contains { $0.isLetter || $0.isNumber }
            if token.text.hasPrefix(" ") || groups.isEmpty {
                groups.append((token.text, token.start, token.end, spelled ? sure : nil))
            } else {
                groups[groups.count - 1].text += token.text
                groups[groups.count - 1].end = max(groups[groups.count - 1].end, token.end)
                if spelled { groups[groups.count - 1].score = max(groups[groups.count - 1].score ?? sure, sure) }
            }
        }
        return groups.compactMap { group in
            let key = normalized(group.text)
            guard !key.isEmpty else { return nil }
            return Span(key: key, start: group.start, end: group.end, score: Double(group.score ?? .infinity))
        }
    }
}

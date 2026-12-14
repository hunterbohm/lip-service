import Foundation
import Testing
import DictationCore

/// Long recordings: every separated weak pronoun is replayed on a few seconds of audio around it. The fake decoder
/// "hears" the words of a script whose times fall inside the window, timed from the window's start as resampled.
@Suite struct LongPronounTests {
    static let step = 0.2

    /// `count` distinct filler words with `phrases` written over them at the given word index.
    static func words(_ count: Int, _ phrases: [Int: [String]]) -> [String] {
        var out = (0..<count).map { "w\($0)" }
        for (at, phrase) in phrases {
            for (k, word) in phrase.enumerated() { out[at + k] = word }
        }
        return out
    }

    static func tokens(_ words: [String], spacing: Double = step) -> [TimedToken] {
        words.enumerated().map { i, w in TimedToken(text: " " + w, start: Double(i) * spacing, end: Double(i) * spacing + 0.16) }
    }

    /// Scores 0.95 except the words at `weak`.
    static func scores(_ words: [String], weak: Set<Int>) -> [Float] {
        words.indices.map { weak.contains($0) ? 0.4 : 0.95 }
    }

    /// What a decoder of `script` hears in `range` at `speed`.
    static func hear(_ script: [String], _ range: Range<Int>, _ speed: Double, shift: Double = 0, score: Float = 0.95,
                     spacing: Double = step) -> PronounCheck.Replay {
        let offset = Double(range.lowerBound) / Recording.sampleRate, end = Double(range.upperBound) / Recording.sampleRate
        let inside = script.indices.filter { Double($0) * spacing >= offset && Double($0) * spacing + 0.16 <= end }
        let tokens = inside.map { i in
            TimedToken(text: " " + script[i], start: (Double(i) * spacing - offset) / speed + shift,
                       end: (Double(i) * spacing + 0.16 - offset) / speed + shift)
        }
        return PronounCheck.Replay(text: inside.map { script[$0] }.joined(separator: " "), tokens: tokens,
                                   confidence: Array(repeating: score, count: tokens.count))
    }

    /// The finished text (nil when nothing changed) and the outcome. `slower` and `faster` are the scripts each
    /// replay hears; `faster` defaults to `slower`.
    static func run(_ raw: [String], weak: Set<Int>, slower: [String], faster: [String]? = nil, shift: Double = 0,
                    score: Float = 0.95, spacing: Double = step) async -> (text: String?, outcome: PronounCheck.Outcome) {
        let text = raw.joined(separator: " ")
        let count = Int((Double(raw.count) * spacing + 1) * Recording.sampleRate)
        let outcome = await PronounCheck.recheck(text: text, tokens: tokens(raw, spacing: spacing),
                                                 confidence: scores(raw, weak: weak), sampleCount: count) { range, speed in
            hear(speed == PronounCheck.slower ? slower : faster ?? slower, range, speed, shift: shift, score: score,
                 spacing: spacing)
        }
        return (PronounCheck.apply(outcome.edits, raw: text, onto: text), outcome)
    }

    @Test func lateAndMultiplePronounsAllLand() async {
        let raw = Self.words(150, [10: ["so", "I", "was", "late"], 70: ["so", "it", "went", "well"],
                                   140: ["then", "I", "broke", "down"]])
        let truth = Self.words(150, [10: ["so", "it", "was", "late"], 70: ["so", "I", "went", "well"],
                                     140: ["then", "it", "broke", "down"]])
        let (text, outcome) = await Self.run(raw, weak: [11, 71, 141], slower: truth)
        #expect(text == truth.joined(separator: " "))
        #expect(outcome.replayed == 3)
        #expect(outcome.edits.count == 3)
    }

    @Test func aRefutedPronounDoesNotStopTheOthers() async {
        let raw = Self.words(120, [20: ["so", "I", "was", "late"], 90: ["so", "I", "was", "done"]])
        // The first really was "I": the replay hears it again. The second was "it".
        let truth = Self.words(120, [20: ["so", "I", "was", "late"], 90: ["so", "it", "was", "done"]])
        let (text, outcome) = await Self.run(raw, weak: [21, 91], slower: truth)
        #expect(text == truth.joined(separator: " "))
        #expect(outcome.replayed == 2)
        #expect(outcome.edits.count == 1)
    }

    @Test func firstAndLastWords() async {
        let raw = Self.words(100, [0: ["I", "went", "home"], 97: ["we", "fixed", "I."]])
        let truth = Self.words(100, [0: ["It", "went", "home"], 97: ["we", "fixed", "it."]])
        let (text, _) = await Self.run(raw, weak: [0, 99], slower: truth)
        #expect(text == truth.joined(separator: " "))
    }

    @Test func punctuationLayoutAndOtherWordsStay() async {
        var raw = Self.words(100, [40: ["done.", "I", "went", "home,"]])
        raw[60] = "Really?"
        let text = raw.joined(separator: " ").replacingOccurrences(of: "w50 ", with: "w50\n\n")
        let truth = Self.words(100, [40: ["done.", "It", "went", "home,"]])
        let count = Int(21 * Recording.sampleRate)
        let outcome = await PronounCheck.recheck(text: text, tokens: Self.tokens(raw),
                                                 confidence: Self.scores(raw, weak: [41]), sampleCount: count) { range, speed in
            Self.hear(truth, range, speed)
        }
        let expected = text.replacingOccurrences(of: "done. I went", with: "done. It went")
        #expect(PronounCheck.apply(outcome.edits, raw: text, onto: text) == expected)
    }

    @Test func eachReplayIsAFewSecondsHoweverLongTheRecording() {
        for spacing in [0.2, 2.5] {
            let raw = Self.words(400, [5: ["so", "I", "was", "late"], 380: ["so", "it", "went", "well"]])
            let count = Int((400 * spacing + 1) * Recording.sampleRate)
            let locals = PronounCheck.locals(text: raw.joined(separator: " "), tokens: Self.tokens(raw, spacing: spacing),
                                             confidence: Self.scores(raw, weak: [6, 381]), sampleCount: count)
            #expect(locals.count == 2)
            #expect(locals.allSatisfy { $0.samples.count <= Int(6 * Recording.sampleRate) + 1 })
        }
    }

    @Test func neighborsMustAgreeButWordsBeyondThemMayNot() async {
        let raw = Self.words(80, [30: ["so", "I", "was", "late"]])
        var neighbor = Self.words(80, [30: ["so", "it", "was", "late"]])
        neighbor[32] = "is"
        #expect(await Self.run(raw, weak: [31], slower: neighbor).text == nil)
        // w28 and w34 sit in the window, outside the two words each side that must match.
        var edges = Self.words(80, [30: ["so", "it", "was", "late"]])
        edges[28] = "uh"
        edges[34] = "okay"
        #expect(await Self.run(raw, weak: [31], slower: edges).text == Self.words(80, [30: ["so", "it", "was", "late"]]).joined(separator: " "))
    }

    @Test func bothReplaysMustAgree() async {
        let raw = Self.words(80, [30: ["so", "I", "was", "late"]])
        let truth = Self.words(80, [30: ["so", "it", "was", "late"]])
        #expect(await Self.run(raw, weak: [31], slower: truth, faster: raw).text == nil)
        #expect(await Self.run(raw, weak: [31], slower: raw, faster: truth).text == nil)
    }

    @Test func timingAndConfidenceMustAgree() async {
        let raw = Self.words(80, [30: ["so", "I", "was", "late"]])
        let truth = Self.words(80, [30: ["so", "it", "was", "late"]])
        #expect(await Self.run(raw, weak: [31], slower: truth, shift: 0.5).text == nil)
        #expect(await Self.run(raw, weak: [31], slower: truth, score: 0.42).text == nil)
    }

    @Test func aRepeatedPhraseInTheReplayIsAmbiguous() async {
        let raw = Self.words(80, [30: ["so", "I", "was", "late"]])
        // The window hears "w29 so it was late" twice over: no single place to read the pronoun from.
        let doubled = Self.words(80, [24: ["w29", "so", "it", "was", "late"], 30: ["so", "it", "was", "late"]])
        let local = PronounCheck.locals(text: raw.joined(separator: " "), tokens: Self.tokens(raw),
                                        confidence: Self.scores(raw, weak: [31]), sampleCount: 20 * 16_000)[0]
        let wide = (local.samples.lowerBound - 16_000)..<local.samples.upperBound
        let heard = Self.hear(doubled, wide, PronounCheck.slower)
        #expect(local.support(text: heard.text, tokens: heard.tokens, confidence: heard.confidence, speed: PronounCheck.slower) == nil)
    }

    @Test func failedDecodeKeepsTheOriginal() async {
        let raw = Self.words(80, [30: ["so", "I", "was", "late"]])
        let text = raw.joined(separator: " ")
        let outcome = await PronounCheck.recheck(text: text, tokens: Self.tokens(raw), confidence: Self.scores(raw, weak: [31]),
                                                 sampleCount: 20 * 16_000) { _, _ in nil }
        #expect(outcome.edits.isEmpty)
        #expect(outcome.replayed == 1)
    }

    @Test func adjacentOrConfidentPronounsAreNotCandidates() {
        let close = Self.words(80, [30: ["so", "I", "think", "it", "went"]])
        #expect(PronounCheck.locals(text: close.joined(separator: " "), tokens: Self.tokens(close),
                                    confidence: Self.scores(close, weak: [31, 33]), sampleCount: 20 * 16_000).isEmpty)
        let confident = Self.words(80, [30: ["so", "I", "was", "late"]])
        #expect(PronounCheck.locals(text: confident.joined(separator: " "), tokens: Self.tokens(confident),
                                    confidence: Self.scores(confident, weak: []), sampleCount: 20 * 16_000).isEmpty)
    }

    @Test func shortCheckStillAbandonsTwoCandidates() {
        let raw = Self.words(40, [5: ["so", "I", "was", "late"], 30: ["so", "it", "went", "well"]])
        let text = raw.joined(separator: " ")
        #expect(PronounCheck.candidate(text: text, tokens: Self.tokens(raw), confidence: Self.scores(raw, weak: [6, 31])) == nil)
        #expect(PronounCheck.locals(text: text, tokens: Self.tokens(raw), confidence: Self.scores(raw, weak: [6, 31]),
                                    sampleCount: 9 * 16_000).count == 2)
    }

    // MARK: Landing on text with dictionary edits

    static func confirmed(_ raw: [String], weak: Set<Int>, truth: [String]) async -> [PronounCheck.Edit] {
        await run(raw, weak: weak, slower: truth).outcome.edits
    }

    @Test func landsBesideADictionaryEditThatChangedTheWordCount() async {
        let raw = Self.words(80, [5: ["post", "hog"], 30: ["so", "I", "was", "late"]])
        let edits = await Self.confirmed(raw, weak: [31], truth: Self.words(80, [5: ["post", "hog"], 30: ["so", "it", "was", "late"]]))
        let base = raw.joined(separator: " ").replacingOccurrences(of: "post hog", with: "PostHog")
        #expect(PronounCheck.apply(edits, raw: raw.joined(separator: " "), onto: base)
                == base.replacingOccurrences(of: "so I was", with: "so it was"))
    }

    @Test func aDictionaryEditAmongTheNeighborsWins() async {
        let raw = Self.words(80, [30: ["so", "I", "was", "late"]])
        let edits = await Self.confirmed(raw, weak: [31], truth: Self.words(80, [30: ["so", "it", "was", "late"]]))
        #expect(edits.count == 1)
        let base = raw.joined(separator: " ").replacingOccurrences(of: "late", with: "Layte")
        #expect(PronounCheck.apply(edits, raw: raw.joined(separator: " "), onto: base) == nil)
    }

    @Test func aRepeatedPhraseLandsOnTheSameOccurrence() async {
        // Same words around both pronouns; only the second was "it".
        let phrase = ["we", "said", "I", "was", "late"]
        let raw = Self.words(80, [10: phrase, 50: phrase])
        let truth = Self.words(80, [10: phrase, 50: ["we", "said", "it", "was", "late"]])
        let edits = await Self.confirmed(raw, weak: [12, 52], truth: truth)
        #expect(edits.count == 1)
        let text = raw.joined(separator: " ")
        let base = text.replacingOccurrences(of: "w30", with: "Thirty")
        #expect(PronounCheck.apply(edits, raw: text, onto: base)
                == truth.joined(separator: " ").replacingOccurrences(of: "w30", with: "Thirty"))
        // A dictionary edit that makes a third copy leaves the occurrences unmatched, so nothing lands.
        let extra = text.replacingOccurrences(of: "w70 w71 w72 w73 w74", with: "we said I was late")
        #expect(PronounCheck.apply(edits, raw: text, onto: extra) == nil)
    }
}

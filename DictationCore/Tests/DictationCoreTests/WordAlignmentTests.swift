import Testing
@testable import DictationCore

@Suite("Word alignment") struct WordAlignmentTests {
    private static let policy = CorrectionPolicy(vocabulary: Vocabulary(terms: [
        Vocabulary.Term(text: "ProfitPilot"), Vocabulary.Term(text: "Hermes"), Vocabulary.Term(text: "PostHog"),
    ]))

    /// Deterministic words, `w0`, `w1` and so on, mixed with everyday words that repeat.
    private struct Words {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
        mutating func text(_ count: Int, prefix: String = "w", spread: Int = 50_000) -> [String] {
            let everyday = ["the", "and", "a", "to", "of", "it", "is", "that", "so", "we"]
            return (0..<count).map { _ in next(3) == 0 ? everyday[next(everyday.count)] : "\(prefix)\(next(spread))" }
        }
    }

    /// The alignment every caller used before long recordings were supported, kept here as the reference.
    private static func reference(_ a: [String], _ b: [String], emptyMatches: Bool) -> [(Int, Int)] {
        func same(_ i: Int, _ j: Int) -> Bool { a[i] == b[j] && (emptyMatches || !a[i].isEmpty) }
        var lengths = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                lengths[i][j] = same(i, j) ? lengths[i + 1][j + 1] + 1 : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var (i, j) = (0, 0)
        while i < a.count, j < b.count {
            if same(i, j) {
                pairs.append((i, j))
                (i, j) = (i + 1, j + 1)
            } else if lengths[i + 1][j] >= lengths[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }

    private static func isValid(_ pairs: [(Int, Int)], _ a: [String], _ b: [String], emptyMatches: Bool) -> Bool {
        zip(pairs, pairs.dropFirst()).allSatisfy { step in step.0.0 < step.1.0 && step.0.1 < step.1.1 }
            && pairs.allSatisfy { a[$0.0] == b[$0.1] && (emptyMatches || !a[$0.0].isEmpty) }
    }

    @Test func shortInputsAlignExactlyAsBefore() {
        var words = Words(state: 7)
        for round in 0..<200 {
            let a = (0..<words.next(40)).map { _ in ["", "x", "y", "z", "up", "the"][words.next(6)] }
            let b = (0..<words.next(40)).map { _ in ["", "x", "y", "z", "up", "the"][words.next(6)] }
            for emptyMatches in [false, true] {
                let got = WordAlignment.commonWords(a, b, emptyMatches: emptyMatches)
                let want = Self.reference(a, b, emptyMatches: emptyMatches)
                #expect(got.map(\.0) == want.map(\.0) && got.map(\.1) == want.map(\.1), "round \(round)")
            }
        }
        var long = Words(state: 11)
        let a = long.text(1500, spread: 300), b = long.text(1400, spread: 300)
        let got = WordAlignment.commonWords(a, b, emptyMatches: false), want = Self.reference(a, b, emptyMatches: false)
        #expect(got.map(\.0) == want.map(\.0) && got.map(\.1) == want.map(\.1))
    }

    @Test func longTextWithSparseEditsPairsEveryUnchangedWord() {
        var words = Words(state: 3)
        let a = words.text(12_000)
        var b = a
        for index in [0, 5, 4_000, 7_321, 11_990, 11_999] { b[index] = "changed\(index)" }
        b.insert("inserted", at: 9_000)
        b.remove(at: 2_000)
        let pairs = WordAlignment.commonWords(a, b, emptyMatches: false)
        #expect(Self.isValid(pairs, a, b, emptyMatches: false))
        #expect(pairs.count == a.count - 7)
    }

    @Test func longRepetitiveTextStillAligns() {
        let a = Array(repeating: "yes", count: 6_000) + ["profit", "pilot"] + Array(repeating: "yes", count: 6_000)
        let b = Array(repeating: "yes", count: 6_000) + ["profitpilot"] + Array(repeating: "yes", count: 6_000)
        let pairs = WordAlignment.commonWords(a, b, emptyMatches: false)
        #expect(Self.isValid(pairs, a, b, emptyMatches: false))
        #expect(pairs.count == 12_000)
    }

    @Test func longTextWithNoRareWordsAlignsNearTheDiagonal() {
        var words = Words(state: 21)
        let a = words.text(20_000, spread: 40)
        var b = a
        for index in stride(from: 0, to: b.count, by: 997) { b[index] = "zz\(index)" }
        let pairs = WordAlignment.commonWords(a, b, emptyMatches: false)
        #expect(Self.isValid(pairs, a, b, emptyMatches: false))
        #expect(pairs.count == a.count - 21)
    }

    @Test func bandedMatchesTheExactAlignmentWhenTheBandCoversEverything() {
        var words = Words(state: 23)
        for _ in 0..<300 {
            let x = (0..<(1 + words.next(60))).map { _ in words.next(4) }
            let y = (0..<(1 + words.next(60))).map { _ in words.next(4) }
            #expect(WordAlignment.banded(x, 0..<x.count, y, 0..<y.count).count
                == WordAlignment.longestCommon(x, 0..<x.count, y, 0..<y.count).count)
        }
    }

    @Test func unrelatedLongTextsFinishWithAValidAlignment() {
        var words = Words(state: 5)
        let a = words.text(15_000, prefix: "a"), b = words.text(15_000, prefix: "b")
        #expect(Self.isValid(WordAlignment.commonWords(a, b, emptyMatches: false), a, b, emptyMatches: false))
        var shuffled = a
        for index in stride(from: shuffled.count - 1, to: 0, by: -1) { shuffled.swapAt(index, words.next(index + 1)) }
        #expect(Self.isValid(WordAlignment.commonWords(a, shuffled, emptyMatches: true), a, shuffled, emptyMatches: true))
    }

    @Test func longRecordingKeepsCorrectionsNearStartAndEnd() {
        var words = Words(state: 9)
        let body = words.text(10_500)
        let raw = ["Ask", "profit", "pilot,", "then"] + body + ["check", "post", "hog", "and", "hermes."]
        let boosted = ["Ask", "ProfitPilot", "then"] + body + ["check", "PostHog", "and", "Hermes"]
        let want = (["Ask", "ProfitPilot,", "then"] + body + ["check", "PostHog", "and", "Hermes."]).joined(separator: " ")
        #expect(Self.policy.vet(raw: raw.joined(separator: " "), boosted: boosted.joined(separator: " ")) == want)
    }

    @Test func longRecordingRefusesUnrelatedEdits() {
        var words = Words(state: 13)
        let body = words.text(10_000)
        var boosted = body
        boosted[10] = "ProfitPilot"
        boosted[9_990] = "Hermes"
        #expect(Self.policy.vet(raw: body.joined(separator: " "), boosted: boosted.joined(separator: " ")) == nil)
        let other = words.text(10_000, prefix: "z")
        #expect(Self.policy.vet(raw: body.joined(separator: " "), boosted: other.joined(separator: " ")) == nil)
    }

    @Test func longRecordingKeepsPunctuationNearStartAndEnd() {
        var words = Words(state: 17)
        let body = words.text(10_200)
        let raw = ["ask", "profit", "pilot,", "put"] + body + ["launch", "in", "bee", "hive."]
        let boosted = ["ask", "ProfitPilot", "put"] + body + ["launch", "in", "Beehiiv"]
        let want = (["ask", "ProfitPilot,", "put"] + body + ["launch", "in", "Beehiiv."]).joined(separator: " ")
        #expect(PunctuationRestore.restore(raw: raw.joined(separator: " "), boosted: boosted.joined(separator: " ")) == want)
        let finished = TextFinisher(vocabulary: nil).finish(raw: raw.joined(separator: " "), boosted: boosted.joined(separator: " "))
        #expect(finished.hasPrefix("Ask ProfitPilot, put"))
    }
}

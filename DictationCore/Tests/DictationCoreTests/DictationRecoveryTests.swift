import Testing
@testable import DictationCore

@Suite("Fix suggestions wait for a yes") struct FixSuggestionsTests {
    private static let siobhan = Vocabulary.Term(text: "Siobhan", aliases: ["shivon"])
    private static let empty = Vocabulary(terms: [])

    @Test func aFixIsProposedNotSaved() {
        var suggestions = FixSuggestions()
        let proposed = suggestions.propose(Self.siobhan, vocabulary: Self.empty)
        #expect(proposed)
        #expect(suggestions.waiting == [Self.siobhan])
    }

    @Test func theSameWordIsProposedOnce() {
        var suggestions = FixSuggestions()
        suggestions.propose(Self.siobhan, vocabulary: Self.empty)
        let proposed = suggestions.propose(.init(text: "siobhan"), vocabulary: Self.empty)
        #expect(!proposed)
        #expect(suggestions.waiting.count == 1)
    }

    @Test func anIgnoredWordIsNotProposedAgain() {
        var suggestions = FixSuggestions()
        suggestions.propose(Self.siobhan, vocabulary: Self.empty)
        suggestions.ignore("SIOBHAN")
        #expect(suggestions.waiting.isEmpty)
        let proposed = suggestions.propose(Self.siobhan, vocabulary: Self.empty)
        #expect(!proposed)
    }

    @Test func aWordTheDictionaryHasIsNotProposed() {
        var suggestions = FixSuggestions()
        let proposed = suggestions.propose(Self.siobhan, vocabulary: Vocabulary(terms: [.init(text: "siobhan")]))
        #expect(!proposed)
    }

    @Test func aWordAddedByHandLeavesTheLine() {
        var suggestions = FixSuggestions()
        suggestions.propose(Self.siobhan, vocabulary: Self.empty)
        suggestions.prune(against: Vocabulary(terms: [.init(text: "Siobhan", aliases: ["chevonne"])]))
        #expect(suggestions.waiting.isEmpty)
    }

    @Test func theLineKeepsTheNewest() {
        var suggestions = FixSuggestions()
        for index in 0...FixSuggestions.limit { suggestions.propose(.init(text: "Word\(index)"), vocabulary: Self.empty) }
        #expect(suggestions.waiting.count == FixSuggestions.limit)
        #expect(suggestions.waiting.first?.text == "Word1")
    }

    @Test func acceptingTakesTheWaitingTerm() {
        var suggestions = FixSuggestions()
        suggestions.propose(Self.siobhan, vocabulary: Self.empty)
        #expect(suggestions.accept(Self.siobhan) == Self.siobhan)
        #expect(suggestions.waiting.isEmpty)
        #expect(suggestions.accept(Self.siobhan) == nil)
    }

    @Test func addingNeverReplacesAHandMadeEntry() throws {
        let manual = Vocabulary(terms: [.init(text: "Siobhan", aliases: ["chevonne"])])
        #expect(try FixSuggestions.adding(.init(text: "siobhan", aliases: ["shivon"]), to: manual) == nil)
    }

    @Test func addingKeepsEveryOtherEntry() throws {
        let manual = Vocabulary(terms: [.init(text: "ProfitPilot", aliases: ["profit pilot"])])
        let added = try #require(try FixSuggestions.adding(Self.siobhan, to: manual))
        #expect(added.terms == [.init(text: "ProfitPilot", aliases: ["profit pilot"]), Self.siobhan])
    }
}

@Suite("A paste is checked in its field") struct PasteLandingTests {
    @Test func wordsInTheFieldAreSeen() {
        #expect(PasteLanding.verdict(of: " Hello there.", values: ["Notes: Hello there."], isTextField: true) == .seen)
    }

    @Test func lineEndingsDoNotCountAgainstALanding() {
        #expect(PasteLanding.verdict(of: "One\nTwo", values: ["One\r\nTwo"], isTextField: true) == .seen)
    }

    @Test func aTextFieldWithoutTheWordsIsNotSeen() {
        #expect(PasteLanding.verdict(of: "Hello there.", values: ["Notes:", "Notes:"], isTextField: true) == .notSeen)
    }

    @Test func anyDoubtIsUnknown() {
        #expect(PasteLanding.verdict(of: "Hello there.", values: [""], isTextField: false) == .unknown)
        #expect(PasteLanding.verdict(of: "Hello there.", values: [], isTextField: true) == .unknown)
    }

    @Test func blankWordsNeedNoCheck() {
        #expect(PasteLanding.verdict(of: "  ", values: [], isTextField: true) == .seen)
    }
}

@Suite("Trouble says where the words went") struct DictationTroubleTests {
    @Test func eachMessagePointsAtTheMenuBarOrTheMicrophone() {
        let all: [DictationTrouble] = [.noAudio, .noWords(heardFiller: true), .noWords(heardFiller: false),
                                       .decodeFailed("timed out"), .retryNotPasted, .pasteUnconfirmed]
        for trouble in all { #expect(!trouble.message.isEmpty) }
        #expect(DictationTrouble.decodeFailed("timed out").message.contains("timed out"))
        #expect(DictationTrouble.decodeFailed("x").message.contains("Retry Last Dictation"))
        #expect(DictationTrouble.noWords(heardFiller: true).message.contains("Paste Original"))
    }
}

import Testing
@testable import DictationCore

@Suite("Correction policy") struct CorrectionPolicyTests {
    private static let saved = Vocabulary(terms: [
        Vocabulary.Term(text: "WhatsApp"), Vocabulary.Term(text: "ProfitPilot"), Vocabulary.Term(text: "PostHog"),
        Vocabulary.Term(text: "Beehiiv", aliases: ["behive", "beehive", "bee hive"]),
        Vocabulary.Term(text: "Infisical", aliases: ["in physical", "infisical"]),
        Vocabulary.Term(text: "Tailscale"), Vocabulary.Term(text: "Obsidian"), Vocabulary.Term(text: "Codex"),
        Vocabulary.Term(text: "Hermes"), Vocabulary.Term(text: "Sentry"), Vocabulary.Term(text: "Loom"),
        Vocabulary.Term(text: "Claude Code"),
    ])

    private static let policy = CorrectionPolicy(vocabulary: saved)
    // A saved term takes precedence over a screen name. Keep the two sources distinct.
    private static let withScreen = CorrectionPolicy(
        vocabulary: Vocabulary(terms: [.init(text: "ProfitPilot")]), screenNames: ["WhatsApp", "Rowan"])

    // Everyday phrases that must never become a term.

    @Test func whatsUpStaysAPhrase() {
        #expect(Self.policy.vet(raw: "Hey, what's up?", boosted: "Hey, WhatsApp") == nil)
        #expect(Self.policy.vet(raw: "What's up? See you soon.", boosted: "WhatsApp See you soon.") == nil)
        #expect(Self.withScreen.vet(raw: "What’s up?", boosted: "WhatsApp") == nil)
        #expect(Self.policy.vet(raw: "whats up", boosted: "WhatsApp") == nil)
    }

    @Test func anEverydayNounIsNeverASavedOrScreenTerm() {
        #expect(Self.policy.vet(raw: "Water the garden tonight.", boosted: "Water the WhatsApp tonight.") == nil)
        #expect(Self.withScreen.vet(raw: "Water the garden tonight.", boosted: "Water the WhatsApp tonight.") == nil)
    }

    @Test func manyWordsNeverCollapseIntoOneTerm() {
        #expect(Self.withScreen.vet(raw: "send it to the garden", boosted: "send WhatsApp") == nil)
        #expect(Self.policy.vet(raw: "what is up", boosted: "WhatsApp") == nil)
    }

    @Test func aReplacementThatIsNotATermIsRefused() {
        #expect(Self.policy.vet(raw: "look at it", boosted: "book at it") == nil)
        #expect(Self.policy.vet(raw: "a b c", boosted: "a c") == nil)
        #expect(Self.policy.vet(raw: "a c", boosted: "a b c") == nil)
    }

    @Test func everydayWordsKeepTheirSpelling() {
        #expect(Self.policy.vet(raw: "Take a look at this.", boosted: "Take a Loom at this.") == nil)
        #expect(Self.policy.vet(raw: "Make an entry.", boosted: "Make a Sentry.") == nil)
        #expect(Self.policy.vet(raw: "cloud code", boosted: "Claude Code") == nil)
    }

    // Corrections that must keep working.

    @Test func aCompoundNameMisheardByOneSoundIsKept() {
        #expect(Self.policy.vet(raw: "Ask Prophet Pilot", boosted: "Ask ProfitPilot") == "Ask ProfitPilot")
        #expect(Self.policy.vet(raw: "the garden", boosted: "WhatsApp") == nil)
    }

    @Test func spelledTermsAreKept() {
        #expect(Self.policy.vet(raw: "Idea for Profit Pilot.", boosted: "Idea for ProfitPilot") == "Idea for ProfitPilot.")
        #expect(Self.policy.vet(raw: "check post hog", boosted: "check PostHog") == "check PostHog")
        #expect(Self.policy.vet(raw: "the Tail scale node", boosted: "the Tailscale node") == "the Tailscale node")
        #expect(Self.policy.vet(raw: "ask hermes", boosted: "ask Hermes") == "ask Hermes")
    }

    @Test func aliasesAndSoundsAreKept() {
        #expect(Self.policy.vet(raw: "on Bee hive, by Friday", boosted: "on Beehiiv by Friday")
            == "on Beehiiv, by Friday")
        #expect(Self.policy.vet(raw: "store it in physical", boosted: "store it Infisical") == "store it Infisical")
        #expect(Self.policy.vet(raw: "open codecs", boosted: "open Codex") == "open Codex")
    }

    @Test func aCloseMisspellingOfASavedNameIsKept() {
        #expect(Self.policy.vet(raw: "open Obsidien today", boosted: "open Obsidian today") == "open Obsidian today")
    }

    @Test func aScreenHomophoneCannotOverrideTheTranscript() {
        let screen = CorrectionPolicy(vocabulary: nil, screenNames: ["Codex"])
        #expect(screen.vet(raw: "Check the codecs", boosted: "Check the Codex") == nil)
    }

    @Test func screenNamesCannotJoinUnrelatedWords() {
        let screen = CorrectionPolicy(vocabulary: nil, screenNames: ["LogIn"])
        #expect(screen.vet(raw: "Keep the log in the drawer", boosted: "Keep the LogIn the drawer") == nil)
    }

    @Test func screenNamesNeedACloserMatch() {
        #expect(Self.withScreen.vet(raw: "ask Rowen", boosted: "ask Rowan") == nil)
        #expect(Self.withScreen.vet(raw: "ask rowan", boosted: "ask Rowan") == "ask Rowan")
        // The same heard word is close enough for a saved term.
        let saved = CorrectionPolicy(vocabulary: Vocabulary(terms: [Vocabulary.Term(text: "Rowan")]))
        #expect(saved.vet(raw: "ask Rowen", boosted: "ask Rowan") == "ask Rowan")
    }

    @Test func oneRefusalLeavesTheOtherReplacementsInPlace() {
        #expect(Self.withScreen.vet(raw: "What's up? Profit Pilot is done, now water the garden.",
                                    boosted: "WhatsApp ProfitPilot is done, now water the WhatsApp.")
            == "What's up? ProfitPilot is done, now water the garden.")
    }

    @Test func refusedTextIsTheRawTextExactly() {
        #expect(Self.policy.vet(raw: "Hey,  what's up?", boosted: "Hey, WhatsApp") == nil)
        #expect(Self.policy.vet(raw: "same", boosted: "same") == nil)
        #expect(Self.policy.vet(raw: "same", boosted: nil) == nil)
        #expect(CorrectionPolicy(vocabulary: nil).vet(raw: "profit pilot", boosted: "ProfitPilot") == nil)
    }

    @Test func aStrictVocabularyAllowsOnlySpellingsAndSounds() {
        let strict = CorrectionPolicy(vocabulary: Vocabulary(terms: Self.saved.terms, minSimilarity: 1.0))
        #expect(strict.vet(raw: "open Obsidien", boosted: "open Obsidian") == nil)
        #expect(strict.vet(raw: "Profit Pilot", boosted: "ProfitPilot") == "ProfitPilot")
    }

    @Test func theFinisherStillPassesTheSelfTestWords() {
        let raw = "Idea for Profit Pilot, then post it on bee hive by friday."
        let boosted = "Idea for ProfitPilot then post it on bee hive by friday."
        let vetted = CorrectionPolicy(vocabulary: .bakeoff).vet(raw: raw, boosted: boosted)
        let text = TextFinisher(vocabulary: .bakeoff).finish(raw: raw, boosted: vetted)
        for word in ["ProfitPilot,", "Beehiiv", "Friday"] { #expect(text.contains(word), "\(word) in \(text)") }
    }

    @Test func contractionsAndSimilarity() {
        #expect(CorrectionPolicy.isContraction("What's"))
        #expect(CorrectionPolicy.isContraction("don’t"))
        #expect(!CorrectionPolicy.isContraction("'quoted"))
        #expect(!CorrectionPolicy.isContraction("pilots'"))
        #expect(CorrectionPolicy.similarity("abc", "abc") == 1)
        #expect(CorrectionPolicy.similarity("", "abc") == 0)
        #expect(abs(CorrectionPolicy.similarity("obsidien", "obsidian") - 7.0 / 8.0) < 1e-9)
        #expect(CorrectionPolicy.soundKey("in physical") == CorrectionPolicy.soundKey("Infisical"))
    }
}

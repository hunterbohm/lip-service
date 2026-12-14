import Foundation
import Testing
@testable import DictationCore

@Suite struct PronounCheckTests {
    private static let first = "Luckily, I was dry by noon."
    private static let second = "Luckily, it was dry by noon."

    static func input(_ s: String, _ score: Float, drift: Double = 0) -> ([TimedToken],[Float]) {
        let words = s.split(whereSeparator: { $0.isWhitespace })
        let tokens = words.enumerated().map { i,w in
            TimedToken(text: " " + String(w), start: Double(i)*0.2+drift, end: Double(i)*0.2+drift+0.16)
        }
        return (tokens, Array(repeating:score,count:tokens.count))
    }
    static func candidate(_ text: String, _ score: Float = 0.4) -> PronounCheck.Candidate? {
        let (tokens, scores) = input(text,score)
        return PronounCheck.candidate(text: text, tokens: tokens, confidence: scores)
    }
    static func run(_ s:String,_ slow:String,_ fast:String,primary:Float=0.4,other:Float=0.95,drift:Double=0) -> String {
        let (a,b)=input(slow,other,drift:drift), (c,d)=input(fast,other)
        guard let candidate = candidate(s, primary),
              let slower = candidate.support(text: slow,tokens:a,confidence:b,speed:PronounCheck.slower),
              let faster = candidate.support(text: fast,tokens:c,confidence:d,speed:PronounCheck.faster)
        else {return s}
        return candidate.confirmed(slowerScore:slower,fasterScore:faster) ?? s
    }
    @Test func fixesBothDirections() {
        #expect(Self.run(Self.first,Self.second,Self.second) == Self.second)
        #expect(Self.run(Self.second,Self.first,Self.first) == Self.first)
    }
    @Test func preservesOtherPronouns() {
        let raw = "When I think about the trip, luckily I was dry by noon."
        let alternate = "When I think about the trip, luckily it was dry by noon."
        #expect(Self.run(raw,alternate,alternate) == alternate)
    }
    @Test func capitalizationAndLayout() {
        #expect(Self.run("I  was\nbroken!", "It was broken.", "It was broken.") == "It  was\nbroken!")
    }
    @Test func oneReplayIsNotEnough() {
        #expect(Self.run(Self.first,Self.first,Self.second) == Self.first)
        #expect(Self.run(Self.first,Self.second,Self.first) == Self.first)
    }
    @Test func confidentOriginalWins() {
        #expect(Self.run(Self.first,Self.second,Self.second,primary:0.96) == Self.first)
    }
    @Test func weakEvidenceKeepsTheOriginal() {
        #expect(Self.run(Self.first,Self.second,Self.second,other:0.35) == Self.first)
        #expect(Self.run(Self.first,Self.second,Self.second,primary:0.75,other:0.76) == Self.first)
    }
    @Test func surroundingWordsMustAgree() {
        let changed = "Luckily, it was wet by noon."
        #expect(Self.run(Self.first, changed, changed) == Self.first)
        #expect(Self.candidate("it was") == nil)
    }
    @Test func timingMustAgree() {
        #expect(Self.run(Self.first,Self.second,Self.second,drift:0.8) == Self.first)
    }
    @Test func ambiguousOrProtectedSubjects() {
        for s in ["I think it was broken", "so it it was fine", "I was here and then it was there",
                  "so it is done now", "so it has gone now", "so I am here now", "so I think so",
                  "please give it to me", "we talked about it was fine", "you and I.", "why do I?",
                  "we can do it.", "so it's fine now", "so I'll be there", "he said 'it' was there",
                  "he said “it” was there","the IT was down"] {
            #expect(Self.candidate(s) == nil, "\(s)")
        }
    }
    @Test func mismatchedTimingsAndScores() {
        let (tokens,scores)=Self.input(Self.first,0.4)
        #expect(PronounCheck.candidate(text:Self.second,tokens:tokens,confidence:scores) == nil)
        #expect(PronounCheck.candidate(text:Self.first,tokens:tokens,confidence:[]) == nil)
    }
    @Test func resamplingPreservesConstantSignal() {
        let tone = [Float](repeating:0.25,count:950)
        let replay = PronounCheck.resample(tone,speed:0.95)
        #expect(replay.count == 1000)
        #expect(replay.allSatisfy { $0 == 0.25 })
        #expect(PronounCheck.resample([],speed:1.05).isEmpty)
        let ramp = PronounCheck.resample([0, 1, 0], speed:0.95)
        #expect(ramp[1] == Float(31129) / 32768)
        #expect(ramp[2] == Float(3276) / 32768)
    }
}

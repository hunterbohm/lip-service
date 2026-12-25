import Foundation

/// The rescorer's own comparison, from VocabularyRescorer+Utilities.swift and StringUtils.swift.
func similarity(_ a: String, _ b: String) -> Float {
    let (a, b) = (Array(a.lowercased()), Array(b.lowercased()))
    let longest = max(a.count, b.count)
    guard longest > 0 else { return 1.0 }
    guard !a.isEmpty, !b.isEmpty else { return 1.0 - Float(longest) / Float(longest) }
    var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in 0...a.count { table[i][0] = i }
    for j in 0...b.count { table[0][j] = j }
    for i in 1...a.count {
        for j in 1...b.count {
            table[i][j] = min(table[i - 1][j] + 1, table[i][j - 1] + 1, table[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
        }
    }
    return 1.0 - Float(table[a.count][b.count]) / Float(longest)
}

/// Any key will do here, as long as it is short enough to differ from the text.
func sound(_ text: String) -> String { text.replacingOccurrences(of: "ph", with: "f").filter { $0.isLetter || $0.isNumber } }
func alike(_ a: String, _ b: String) -> Float { max(similarity(a, b), similarity(sound(a), sound(b))) }

var random = SystemRandomNumberGenerator()
let letters = Array("aabbeeiioprsty'-7phfé").map(String.init) + ["e\u{301}", "ß", "🎙️"]
func text(_ length: ClosedRange<Int>) -> String {
    (0..<Int.random(in: length, using: &random)).map { _ in letters.randomElement(using: &random)! }.joined()
}

var wrong = 0, kept = 0, compared = 0
for _ in 0..<4_000 {
    let words = (0..<Int.random(in: 1...6, using: &random)).map { _ in text(0...7) }
    var forms = (0..<Int.random(in: 1...3, using: &random)).map { _ in text(1...12) }
    // Half the time a term is a letter or so away from words of the dictation, since random text is rarely close.
    if Bool.random(using: &random), let start = words.indices.randomElement(using: &random) {
        forms.append(words[start..<min(start + Int.random(in: 1...3, using: &random), words.count)].joined() + text(0...2))
    }
    let floor = [0, 0.5, 0.55, 0.7, 0.85, 0.9, 1].randomElement(using: &random)! as Float
    var gate = SimilarityGate(words: words, soundKey: sound)
    let candidates = forms.map { gate.candidate($0) }
    for start in words.indices {
        let runs = (1...3).filter { start + $0 <= words.count }.map { words[start..<(start + $0)].joined() }
        let expected = runs.contains { run in forms.contains { alike(run, $0) >= floor } }
        compared += 1
        kept += expected ? 1 : 0
        if gate.reaches(candidates, at: start, floor: floor) != expected { wrong += 1 }
    }
    for length in 1...min(4, words.count) {
        func phrase(_ start: Int) -> String { words[start..<(start + length)].joined(separator: " ") }
        let starts = 0..<(words.count - length + 1)
        let expected = starts.filter { start in forms.contains { alike(phrase(start), $0) >= floor } }
        // Asked twice, since the second answer comes from the phrases kept by the first.
        for _ in 0..<2 where gate.starts(of: candidates, length: length, in: starts, floor: floor, phrase: phrase) != expected { wrong += 1 }
    }
}
print("\(wrong == 0 ? "pass" : "FAIL")  the gate agrees with the full comparison at \(compared) places, \(kept) of them close enough, \(wrong) wrong")
if wrong > 0 || kept == 0 { exit(1) }

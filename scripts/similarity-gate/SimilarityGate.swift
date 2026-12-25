/// Which words of a dictation could be a dictionary term, answered without comparing them letter by letter.
///
/// The rescorer compares every term with every word, alone and run together with the next one or two, by spelling and by
/// sound. That is a few hundred thousand edit distances on a long dictation, and nearly all of them are between words as
/// far apart as `train` and `Kubernetes`. The gate says no to those from their lengths and the letters they have, and
/// stops an edit distance as soon as it is too large. It never says no to a word the rescorer would have kept, and a word
/// it lets through goes through the rescorer's own comparison, so the result is the same.
struct SimilarityGate {
    /// One spelling: its characters as numbers, and a bit for each of them. Two characters can share a bit.
    struct Spelling {
        let characters: [UInt32]
        let count: Int
        let present: UInt64
    }

    /// A word, a run of words or a term, as written and as its sound key.
    struct Candidate {
        let written: Spelling
        let sound: Spelling
    }

    private let soundKey: (String) -> String
    private var numbers: [Character: UInt32] = [:]
    /// For each word: alone, joined to the next, and joined to the next two.
    private var joined: [[Candidate]] = []
    /// For each number of words, the phrase that starts at each word.
    private var phrases: [Int: [Candidate]] = [:]

    init(words: [String], soundKey: @escaping (String) -> String) {
        self.soundKey = soundKey
        joined = words.indices.map { start in
            var text = ""
            return words[start..<min(start + 3, words.count)].map { word in
                text += word
                return candidate(text)
            }
        }
    }

    mutating func candidate(_ text: String) -> Candidate {
        Candidate(written: spelling(text), sound: spelling(soundKey(text)))
    }

    /// Whether the word at `start`, alone or joined to the next one or two, is at least `floor` similar to a form.
    func reaches(_ forms: [Candidate], at start: Int, floor: Float) -> Bool {
        joined[start].contains { words in forms.contains { Self.reaches(words, $0, floor: floor) } }
    }

    /// The starts of the phrases of `length` words that are at least `floor` similar to a form. `phrase` gives the text
    /// at a start, and is asked once for each start however many terms there are.
    mutating func starts(of forms: [Candidate], length: Int, in starts: Range<Int>, floor: Float,
                         phrase: (Int) -> String) -> [Int] {
        if phrases[length] == nil { phrases[length] = starts.map { candidate(phrase($0)) } }
        let candidates = phrases[length] ?? []
        return starts.filter { start in forms.contains { Self.reaches(candidates[start], $0, floor: floor) } }
    }

    static func reaches(_ a: Candidate, _ b: Candidate, floor: Float) -> Bool {
        reaches(a.written, b.written, floor: floor) || reaches(a.sound, b.sound, floor: floor)
    }

    /// `1 - editDistance / longest >= floor`, in the rescorer's own arithmetic.
    static func reaches(_ a: Spelling, _ b: Spelling, floor: Float) -> Bool {
        let longest = max(a.count, b.count)
        guard longest > 0 else { return 1 >= floor }
        // Every character one side has and the other lacks costs an edit, and so does every character of extra length.
        let least = max(abs(a.count - b.count), (a.present & ~b.present).nonzeroBitCount, (b.present & ~a.present).nonzeroBitCount)
        guard 1 - Float(least) / Float(longest) >= floor else { return false }
        var row = Array(0...b.count)
        for i in 0..<a.count {
            var diagonal = row[0], fewest = i + 1
            row[0] = i + 1
            for j in 0..<b.count {
                let edits = min(row[j + 1] + 1, row[j] + 1, diagonal + (a.characters[i] == b.characters[j] ? 0 : 1))
                diagonal = row[j + 1]
                row[j + 1] = edits
                fewest = min(fewest, edits)
            }
            guard 1 - Float(fewest) / Float(longest) >= floor else { return false }
        }
        return 1 - Float(row[b.count]) / Float(longest) >= floor
    }

    private mutating func spelling(_ text: String) -> Spelling {
        let characters = text.lowercased().map { character -> UInt32 in
            if let number = numbers[character] { return number }
            let number = UInt32(numbers.count)
            numbers[character] = number
            return number
        }
        return Spelling(characters: characters, count: characters.count, present: characters.reduce(0) { $0 | 1 << UInt64($1 % 64) })
    }
}

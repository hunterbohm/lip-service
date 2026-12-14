import Foundation
import Testing
@testable import DictationCore

@Suite struct PronounEditTests {
    @Test func correctOnlyLastI() throws {
        let text = "I'm moving it and I need it, since today I was planning a picnic."
        let options = PronounEdit.choices(in: text)
        #expect(options.count == 4)
        let edit = try #require(options.first)
        let before = "🎤 "
        let field = before + text
        let span = try #require(edit.range(in: field, inserted: text, start: before.utf16.count))
        #expect((field as NSString).replacingCharacters(in: span, with: edit.replacement)
            == "🎤 I'm moving it and I need it, since today it was planning a picnic.")
        #expect(edit.range(in: field + "?", inserted: text, start: 0) == nil)
        #expect(edit.range(in: field.replacingOccurrences(of: "today", with: "lately"), inserted: text,
                           start: before.utf16.count) == nil)
    }
    @Test func punctuationAndCase() {
        #expect(PronounEdit.choices(in: "I was here. It was fine.").map(\.replacement) == ["I","It"])
        #expect(PronounEdit.choices(in: "i was here").map(\.replacement) == ["It"])
        #expect(PronounEdit.choices(in: "I'm here. IT. It's fine. ‘it’ it’s I’ll").isEmpty)
    }
}

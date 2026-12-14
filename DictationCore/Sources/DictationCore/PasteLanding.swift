import Foundation

/// Whether a paste was seen in the field it went to. Only `notSeen` is worth telling the user: the field read fine and
/// is a plain text field, which shows its value reliably, yet the words never showed up. Any doubt is `unknown`, so a
/// web or custom field that hides its text never raises a false alarm.
public enum PasteLanding: Equatable, Sendable {
    case seen, notSeen, unknown

    /// `values` are the field's text from each read that succeeded after the paste, oldest first.
    public static func verdict(of text: String, values: [String], isTextField: Bool) -> PasteLanding {
        let wanted = normalized(text)
        if wanted.isEmpty { return .seen }
        if values.contains(where: { normalized($0).contains(wanted) }) { return .seen }
        guard isTextField, !values.isEmpty else { return .unknown }
        return .notSeen
    }

    /// Fields differ in line endings and may trim the edges of what was pasted, so neither counts against a landing.
    static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// What a dictation that went wrong says on the bar, and how the user gets the words back. Each points at the menu bar,
/// since the bar's toast has no button for these.
public enum DictationTrouble: Equatable, Sendable {
    /// The key was held long enough, but the microphone gave no sound at all.
    case noAudio
    /// The model heard nothing it could write. `heardFiller` when it heard something the cleanup took out.
    case noWords(heardFiller: Bool)
    /// The model threw. The audio is kept in memory for one retry until the next capture starts.
    case decodeFailed(String)
    /// A retry finished, but focus is no longer where the dictation started, so nothing was pasted.
    case retryNotPasted
    /// The paste went out, but its words never showed in a field that shows its text.
    case pasteUnconfirmed

    public var message: String {
        switch self {
        case .noAudio: "No sound came from the microphone. Check Microphone in the menu bar."
        case .noWords(heardFiller: true): "Only filler words were heard. Paste Original in the menu bar has them."
        case .noWords(heardFiller: false): "No words were heard. Hold the key while you speak."
        case .decodeFailed(let reason): "Transcription failed: \(reason). Retry Last Dictation is in the menu bar."
        case .retryNotPasted: "Transcribed, but focus moved, so nothing was pasted. It's in Recent Dictations."
        case .pasteUnconfirmed: "Your words didn't show up in that field. They're in Recent Dictations in the menu bar."
        }
    }
}

import Foundation

public struct HistoryApp: Equatable, Hashable, Codable, Sendable {
    public var name: String
    public var bundleID: String?

    public init(name: String, bundleID: String?) { (self.name, self.bundleID) = (name, bundleID) }
}

/// A Ghostwrite draft or a Hand off task, kept in history beside dictations but left out of their stats.
public enum HistoryKind: Equatable, Codable, Sendable {
    case ghostwrite(agent: String)
    case handOff(agent: String, destination: String)

    public var label: String {
        switch self {
        case .ghostwrite(let agent): "Ghostwrite · \(agent)"
        case .handOff(let agent, let destination): "Hand off · \(agent) · \(destination)"
        }
    }
}

public struct HistoryEntry: Equatable, Identifiable, Codable, Sendable {
    /// A UUID for the app's own dictations, `willow:` plus Willow's id for imported ones, so a re-import finds
    /// what it already added.
    public var id: String
    public var date: Date
    public var text: String
    public var audioSeconds: Double?
    public var words: Int
    public var app: HistoryApp?
    /// Nil for a dictation.
    public var kind: HistoryKind?

    public init(id: String = UUID().uuidString, date: Date = Date(), text: String, audioSeconds: Double?,
                app: HistoryApp?, kind: HistoryKind? = nil) {
        (self.id, self.date, self.text, self.audioSeconds, self.app, self.kind) = (id, date, text, audioSeconds, app, kind)
        words = Self.wordCount(text)
    }

    public var isDictation: Bool { kind == nil }

    /// A lone dash is not a word.
    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count { $0.contains { $0.isLetter || $0.isNumber } }
    }
}

public struct HistoryStats: Equatable, Sendable {
    public var totalWords: Int
    /// Today and the six days before it.
    public var wordsThisWeek: Int
    public var dictations: Int
    /// Words over audio minutes, counting only entries whose audio length is known.
    public var wordsPerMinute: Int?
    /// Consecutive days with a dictation, ending today, or yesterday while today has none yet.
    public var streakDays: Int

    public init(_ entries: [HistoryEntry], now: Date, calendar: Calendar) {
        let entries = entries.filter(\.isDictation)
        totalWords = entries.reduce(0) { $0 + $1.words }
        dictations = entries.count
        let today = calendar.startOfDay(for: now)
        let weekStart = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        wordsThisWeek = entries.filter { $0.date >= weekStart }.reduce(0) { $0 + $1.words }

        let timed = entries.filter { ($0.audioSeconds ?? 0) > 0 }
        let minutes = timed.reduce(0) { $0 + ($1.audioSeconds ?? 0) } / 60
        wordsPerMinute = timed.isEmpty ? nil : Int((Double(timed.reduce(0) { $0 + $1.words }) / minutes).rounded())

        var clock = DayClock(calendar: calendar)
        let days = Set(entries.map { clock.day(of: $0.date) })
        var day = days.contains(today) ? today : calendar.day(-1, after: today)
        var streak = 0
        while days.contains(day) {
            streak += 1
            day = calendar.day(-1, after: day)
        }
        streakDays = streak
    }
}

public struct HistoryDay: Equatable, Identifiable, Sendable {
    public var id: Date { startOfDay }
    public var startOfDay: Date
    public var entries: [HistoryEntry]
}

extension HistoryEntry {
    /// Newest day first, newest entry first within a day.
    public static func byDay(_ entries: [HistoryEntry], calendar: Calendar) -> [HistoryDay] {
        Dictionary(grouping: entries) { calendar.startOfDay(for: $0.date) }
            .map { HistoryDay(startOfDay: $0.key, entries: $0.value.sorted { $0.date > $1.date }) }
            .sorted { $0.startOfDay > $1.startOfDay }
    }

    /// `existing` plus the incoming entries whose ids it lacks, oldest first. Merging the same entries again
    /// adds nothing.
    public static func merging(_ incoming: [HistoryEntry], into existing: [HistoryEntry]) -> (entries: [HistoryEntry], added: Int) {
        var known = Set(existing.map(\.id))
        let added = incoming.filter { known.insert($0.id).inserted }
        return ((existing + added).sorted { $0.date < $1.date }, added.count)
    }
}

/// History's file has one JSON line per entry. Changes to it add or cut whole lines and leave every other byte alone, so a
/// line this version can't read, damaged or written by a later version, is kept.
extension HistoryEntry {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// All that is read of a line to tell whose it is, so a line from a later version counts too.
    private struct LineID: Decodable { var id: String }

    /// This entry as a line of the file.
    public var line: Data { ((try? Self.encoder.encode(self)) ?? Data()) + Data("\n".utf8) }

    /// `file` with a line at its end for each of `entries` that it has no line for yet, and those entries.
    public static func adding(_ entries: [HistoryEntry], to file: Data) -> (file: Data, added: [HistoryEntry]) {
        let newline = UInt8(ascii: "\n"), decoder = JSONDecoder()
        var known = Set(file.split(separator: newline).compactMap { try? decoder.decode(LineID.self, from: $0).id })
        var file = file
        // A write that was cut short leaves a last line with no end, which would take the next entry down with it.
        if let last = file.last, last != newline { file.append(newline) }
        let added = entries.filter { known.insert($0.id).inserted }
        for entry in added { file.append(entry.line) }
        return (file, added)
    }

    /// `file` without any line of entry `id`. The id can also be in what someone dictated, or name this entry inside
    /// another one's line, so a line that holds it is cut only when the id is its own.
    public static func removing(_ id: String, from file: Data) -> Data {
        guard let written = try? encoder.encode(id) else { return file }
        let newline = UInt8(ascii: "\n"), decoder = JSONDecoder()
        func isItsOwn(_ line: Data) -> Bool { (try? decoder.decode(LineID.self, from: line))?.id == id }
        var left = file, next = left.startIndex
        while let hit = left.range(of: written, in: next..<left.endIndex) {
            let start = left[..<hit.lowerBound].lastIndex(of: newline).map { $0 + 1 } ?? left.startIndex
            let end = left[hit.upperBound...].firstIndex(of: newline).map { $0 + 1 } ?? left.endIndex
            if isItsOwn(left[start..<end]) {
                left.removeSubrange(start..<end)
                next = start
            } else {
                next = end
            }
        }
        guard left.count == file.count else { return left }
        // No line has the id as this version writes it. JSON can spell it another way, as in "a\/b", so ask every line.
        left = Data()
        var rest = file[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(of: newline).map { $0 + 1 } ?? rest.endIndex
            if !isItsOwn(rest[..<end]) { left.append(rest[..<end]) }
            rest = rest[end...]
        }
        return left
    }
}

extension HistoryEntry {
    /// A list caption for when it was said: "Today at 4:12 PM", "Yesterday at 9:05 AM", the weekday within the
    /// past week, else "Oct 12 at 8:15 AM", with the year once it is not this year.
    public static func when(_ date: Date, now: Date, calendar: Calendar) -> String {
        let style = Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
        let time = date.formatted(style.hour().minute())
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        let day = switch days {
        case 0: "Today"
        case 1: "Yesterday"
        case 2...6: date.formatted(style.weekday(.wide))
        default: calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? date.formatted(style.month(.abbreviated).day()) : date.formatted(style.month(.abbreviated).day().year())
        }
        return "\(day) at \(time)"
    }
}

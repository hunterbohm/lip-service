import Foundation

/// The local day and hour of dates that come mostly in order, as history does. It asks the calendar once for each
/// run of dates in the same day. Asking for every entry took most of the time the Stats and Home pages spend counting
/// a long history, which they do on the main thread each time they draw.
struct DayClock {
    private let calendar: Calendar
    private var today = DateInterval(start: .distantPast, duration: 0)

    init(calendar: Calendar) { self.calendar = calendar }

    /// `calendar.startOfDay(for: date)`.
    mutating func day(of date: Date) -> Date {
        // `contains` counts the end as inside, and the end is the next day's start.
        if today.contains(date), date != today.end { return today.start }
        guard let interval = calendar.dateInterval(of: .day, for: date) else { return calendar.startOfDay(for: date) }
        today = interval
        return interval.start
    }

    /// `calendar.component(.hour, from: date)`. A day of any other length than 24 hours has a clock change in it.
    mutating func hour(of date: Date) -> Int {
        let start = day(of: date)
        guard today.start == start, today.duration == 86_400 else { return calendar.component(.hour, from: date) }
        return Int(date.timeIntervalSince(start) / 3600)
    }
}

extension Calendar {
    /// The start of the day `days` after `day`. Adding days alone keeps the hour, and where the clocks change at midnight
    /// a day starts at 1 AM, so the day after it would be missed.
    func day(_ days: Int, after day: Date) -> Date {
        date(byAdding: .day, value: days, to: day).map(startOfDay) ?? day.addingTimeInterval(Double(days) * 86_400)
    }
}

import Foundation

/// The one definition of "a day" on the server: a UTC Gregorian calendar day.
///
/// Every day-coarse column (`received_on`, `created_on`, quota and retention
/// days) is a Postgres DATE. Dates bind as timestamptz and Postgres casts
/// them to DATE in the session time zone, while DATE values read back as UTC
/// midnight. Stamping, bucketing and padding are only consistent when every
/// side agrees on UTC — a process-local `startOfDay` on a UTC+2 host stamped
/// every row with yesterday.
enum UTCDay {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// UTC midnight starting the day that contains `date`.
    static func start(of date: Date) -> Date {
        calendar.startOfDay(for: date)
    }

    /// UTC midnight of today.
    static func today(now: Date = Date()) -> Date {
        start(of: now)
    }

    /// `day` moved by `days` whole UTC days (negative goes back).
    static func adding(days: Int, to day: Date) -> Date {
        calendar.date(byAdding: .day, value: days, to: day) ?? day.addingTimeInterval(Double(days) * 86_400)
    }

    /// "Oct 9": a chart label for the UTC day containing `date`, in a fixed
    /// English locale so labels never shift with the host's zone or language.
    static func shortLabel(_ date: Date) -> String {
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.timeZone = calendar.timeZone
        style.locale = Locale(identifier: "en_US_POSIX")
        return date.formatted(style)
    }

    /// Whole UTC days from `from` to `to`.
    static func days(from: Date, to: Date) -> Int {
        calendar.dateComponents([.day], from: start(of: from), to: start(of: to)).day ?? 0
    }
}

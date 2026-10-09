import Foundation

/// Every date Debris puts on the wire is a UTC midnight. A local-calendar
/// day boundary would encode the device's UTC offset (`…T07:00:00Z` says
/// UTC−7) and land UTC+ devices on the previous day server-side. MetricKit's
/// reporting windows are truncated here too rather than trusted to be
/// day-aligned already.
enum DayCoarse {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    static func startOfDay(_ date: Date) -> Date {
        calendar.startOfDay(for: date)
    }
}

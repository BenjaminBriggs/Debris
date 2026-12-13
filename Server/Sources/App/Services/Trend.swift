import Foundation

/// Direction of a daily diagnostic series (roadmap: redesign trend labels).
/// Compares the last `window` *complete* days against the `window` before
/// them — day-coarse counts are all Debris has, so the comparison is
/// deliberately coarse too. More crashes is "climbing" (bad), fewer is
/// "falling" (good). Every trend label on the dashboard uses the same 7-day
/// window, so an app card, its groups and its headline never disagree.
enum Trend: String {
    case climbing
    case steady
    case falling
    /// Reports now, but the subject (fleet, app, group) wasn't observed for
    /// the whole earlier window, so there is nothing to compare against.
    /// Never "climbing" by default: a new app is not getting worse.
    case new

    /// `series` must be a padded daily series, oldest first (missing days as
    /// zeros), ending with today's partial bucket — which is left out: a
    /// day still filling would bias the recent window toward "falling".
    static func direction(of series: [Int], window: Int = 7, hasBaseline: Bool = true) -> Trend {
        // Without a baseline any report — today's included — makes it new.
        guard hasBaseline else { return series.contains { $0 > 0 } ? .new : .steady }
        let complete = series.dropLast()
        return compare(
            recent: complete.suffix(window).reduce(0, +),
            prior: complete.dropLast(window).suffix(window).reduce(0, +),
            hasBaseline: hasBaseline
        )
    }

    /// The rule on window totals. With a baseline, a quiet prior window and
    /// an active recent one is a real climb (something came back).
    static func compare(recent: Int, prior: Int, hasBaseline: Bool = true) -> Trend {
        guard hasBaseline else { return recent > 0 ? .new : .steady }
        guard prior > 0 else { return recent > 0 ? .climbing : .steady }
        let ratio = Double(recent) / Double(prior)
        if ratio >= 1.25 { return .climbing }
        if ratio <= 0.8 { return .falling }
        return .steady
    }

    /// Whether data from `firstSeen` on can fill both windows of complete
    /// days: the prior window starts `2 × window` days before today.
    static func hasBaseline(firstSeen: Date?, window: Int = 7, today: Date = Date()) -> Bool {
        guard let firstSeen else { return false }
        return UTCDay.start(of: firstSeen)
            <= UTCDay.adding(days: -2 * window, to: UTCDay.start(of: today))
    }
}

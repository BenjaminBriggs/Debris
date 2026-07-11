/// Direction of a daily diagnostic series (roadmap: redesign trend labels).
/// Compares the most recent `window` days against the `window` before them —
/// day-coarse counts are all Debris has, so the comparison is deliberately
/// coarse too. More crashes is "climbing" (bad), fewer is "falling" (good).
enum Trend: String {
    case climbing
    case steady
    case falling

    /// `series` must be a padded daily series, oldest first (missing days as
    /// zeros), or the windows would silently misalign.
    static func direction(of series: [Int], window: Int = 7) -> Trend {
        let recent = series.suffix(window).reduce(0, +)
        let prior = series.dropLast(window).suffix(window).reduce(0, +)
        guard prior > 0 else { return recent > 0 ? .climbing : .steady }
        let ratio = Double(recent) / Double(prior)
        if ratio >= 1.25 { return .climbing }
        if ratio <= 0.8 { return .falling }
        return .steady
    }
}

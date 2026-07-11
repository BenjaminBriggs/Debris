import Foundation

/// Dotted-numeric-aware version comparison for regression detection.
///
/// Rules: split on ".", pad the shorter side with "0", compare segment by
/// segment. Segments where both sides parse as base-10 Int compare
/// numerically (so 1.2.10 > 1.2.9 and "007" == "7"); otherwise the raw
/// segment strings compare lexicographically by Unicode scalar. Documented
/// quirk: pre-release suffixes sort after release ("2.0-beta" > "2.0"),
/// acceptable since regression only flips on strictly-newer and Apple app
/// versions are numeric.
enum AppVersion {
    /// Returns `.orderedAscending` when `lhs` < `rhs`.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        var lhsSegments = lhs.components(separatedBy: ".")
        var rhsSegments = rhs.components(separatedBy: ".")
        while lhsSegments.count < rhsSegments.count { lhsSegments.append("0") }
        while rhsSegments.count < lhsSegments.count { rhsSegments.append("0") }

        for (lhsSegment, rhsSegment) in zip(lhsSegments, rhsSegments) {
            if let lhsNumber = Int(lhsSegment), let rhsNumber = Int(rhsSegment) {
                if lhsNumber < rhsNumber { return .orderedAscending }
                if lhsNumber > rhsNumber { return .orderedDescending }
            } else {
                if lhsSegment < rhsSegment { return .orderedAscending }
                if lhsSegment > rhsSegment { return .orderedDescending }
            }
        }
        return .orderedSame
    }

    /// Strictly newer: equal versions are not newer.
    static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        compare(lhs, rhs) == .orderedDescending
    }
}

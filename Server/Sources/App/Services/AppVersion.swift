import Foundation

/// Dotted-numeric-aware version comparison for regression detection and
/// every version ordering on the dashboard (text collation ranks 9.9 above
/// 10.0).
///
/// Rules: split on ".", pad the shorter side with "0", compare segment by
/// segment. Each segment is its leading base-10 number plus any suffix;
/// numbers compare numerically (1.2.10 > 1.2.9, "007" == "7"). On equal
/// numbers a hyphenated suffix is a pre-release and sorts before the plain
/// release ("2.0-beta" < "2.0", "1.10-beta" > "1.9"); any other suffix sorts
/// after it ("1.2b" > "1.2"); two suffixes compare lexicographically.
/// Segments without a leading number fall back to raw lexicographic order.
enum AppVersion {
    /// Returns `.orderedAscending` when `lhs` < `rhs`.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        var lhsSegments = lhs.split(separator: ".", omittingEmptySubsequences: false)
        var rhsSegments = rhs.split(separator: ".", omittingEmptySubsequences: false)
        while lhsSegments.count < rhsSegments.count { lhsSegments.append("0") }
        while rhsSegments.count < lhsSegments.count { rhsSegments.append("0") }

        for (lhsSegment, rhsSegment) in zip(lhsSegments, rhsSegments) {
            let result = compareSegments(lhsSegment, rhsSegment)
            if result != .orderedSame { return result }
        }
        return .orderedSame
    }

    /// Strictly newer: equal versions are not newer.
    static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        compare(lhs, rhs) == .orderedDescending
    }

    private static func compareSegments(_ lhs: Substring, _ rhs: Substring) -> ComparisonResult {
        let lhsDigits = lhs.prefix(while: \.isASCIIDigit)
        let rhsDigits = rhs.prefix(while: \.isASCIIDigit)
        guard let lhsNumber = Int(lhsDigits), let rhsNumber = Int(rhsDigits) else {
            return lexicographic(lhs, rhs)
        }
        if lhsNumber != rhsNumber {
            return lhsNumber < rhsNumber ? .orderedAscending : .orderedDescending
        }
        let lhsSuffix = lhs.dropFirst(lhsDigits.count)
        let rhsSuffix = rhs.dropFirst(rhsDigits.count)
        if lhsSuffix == rhsSuffix { return .orderedSame }
        // Rank: pre-release (-x) < release (no suffix) < other suffix.
        func rank(_ suffix: Substring) -> Int {
            suffix.isEmpty ? 1 : suffix.hasPrefix("-") ? 0 : 2
        }
        let lhsRank = rank(lhsSuffix), rhsRank = rank(rhsSuffix)
        if lhsRank != rhsRank {
            return lhsRank < rhsRank ? .orderedAscending : .orderedDescending
        }
        return lexicographic(lhsSuffix, rhsSuffix)
    }

    private static func lexicographic(_ lhs: Substring, _ rhs: Substring) -> ComparisonResult {
        if lhs < rhs { return .orderedAscending }
        if lhs > rhs { return .orderedDescending }
        return .orderedSame
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

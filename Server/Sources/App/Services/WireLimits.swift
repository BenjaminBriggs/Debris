import DebrisModels

/// Length caps on the wire's free-text identity fields, which nothing
/// upstream bounded: the ingest key ships in every app bundle, so each of
/// these was an unbounded string a hostile client could fill to the body
/// limit. Generous against real values ("iPhone OS 27.0 (27A100)",
/// "Namespace SIGNAL, Code 0xb"); the developer-set fields (breadcrumbs,
/// non-fatal text) keep their own caps in IngestController, and the daily
/// byte quota backstops everything.
enum WireLimits {
    /// appVersion / buildNumber — the same cap the symbols upload uses.
    static let maxVersionLength = 64
    static let maxOSVersionLength = 128
    /// deviceModel, platform, platformArchitecture, terminationCategory.
    static let maxIdentifierLength = 64
    static let maxTerminationReasonLength = 1_024
    /// Objective-C exception name and class.
    static let maxExceptionNameLength = 256
    static let maxRegionInfoLength = 2_048

    /// The most UTF-8 bytes one character may average under a cap: 4 covers
    /// any single scalar, so real text never hits the byte cap first.
    static let maxBytesPerCharacter = 4

    /// Characters and UTF-8 bytes both. One `Character` can hold any number
    /// of combining scalars, so a character cap alone let a single
    /// 64-character version string run to the body limit. Bytes go first:
    /// `utf8.count` is O(1) on native strings, `count` walks graphemes.
    static func fits(_ value: String?, _ limit: Int) -> Bool {
        guard let value else { return true }
        return value.utf8.count <= limit * maxBytesPerCharacter && value.count <= limit
    }

    /// Identity fields are one-line tokens ("1.2.0", "iPhone17,2"): a control
    /// character there is never real, and one CR or LF breaks a CSV export
    /// row. Free text (termination reason, region info, breadcrumbs) can be
    /// multi-line, so only `containsNUL` guards it.
    static func isToken(_ value: String?) -> Bool {
        guard let value else { return true }
        return value.unicodeScalars.contains { $0.properties.generalCategory == .control } == false
    }

    static func tokensClean(_ report: CrashReport) -> Bool {
        isToken(report.appVersion)
            && isToken(report.buildNumber)
            && isToken(report.osVersion)
            && isToken(report.deviceModel)
            && isToken(report.platform)
            && isToken(report.platformArchitecture)
            && report.diagnostics.allSatisfy { diagnostic in
                isToken(diagnostic.terminationCategory)
                    && isToken(diagnostic.objcExceptionName)
                    && isToken(diagnostic.objcExceptionClassName)
            }
    }

    static func tokensClean(_ report: MetricsReport) -> Bool {
        isToken(report.appVersion)
            && isToken(report.buildNumber)
            && isToken(report.osVersion)
            && isToken(report.deviceModel)
            && isToken(report.platform)
            && isToken(report.platformArchitecture)
    }

    static func withinLimits(_ report: CrashReport) -> Bool {
        fits(report.appVersion, maxVersionLength)
            && fits(report.buildNumber, maxVersionLength)
            && fits(report.osVersion, maxOSVersionLength)
            && fits(report.deviceModel, maxIdentifierLength)
            && fits(report.platform, maxIdentifierLength)
            && fits(report.platformArchitecture, maxIdentifierLength)
            && report.diagnostics.allSatisfy { diagnostic in
                fits(diagnostic.terminationReason, maxTerminationReasonLength)
                    && fits(diagnostic.terminationCategory, maxIdentifierLength)
                    && fits(diagnostic.objcExceptionName, maxExceptionNameLength)
                    && fits(diagnostic.objcExceptionClassName, maxExceptionNameLength)
                    && fits(diagnostic.virtualMemoryRegionInfo, maxRegionInfoLength)
            }
    }

    static func withinLimits(_ report: MetricsReport) -> Bool {
        fits(report.appVersion, maxVersionLength)
            && fits(report.buildNumber, maxVersionLength)
            && fits(report.osVersion, maxOSVersionLength)
            && fits(report.deviceModel, maxIdentifierLength)
            && fits(report.platform, maxIdentifierLength)
            && fits(report.platformArchitecture, maxIdentifierLength)
    }
}

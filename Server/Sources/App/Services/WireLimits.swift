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

    static func fits(_ value: String?, _ limit: Int) -> Bool {
        (value?.count ?? 0) <= limit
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

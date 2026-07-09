import Foundation

public enum CrashReportSchema {
    public static let current = 1
}

/// The POST body for `/api/v1/reports`.
public struct CrashReportSubmission: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var reports: [CrashReport]

    public init(schemaVersion: Int = CrashReportSchema.current, reports: [CrashReport]) {
        self.schemaVersion = schemaVersion
        self.reports = reports
    }
}

/// One MetricKit diagnostic payload, mapped to the wire.
///
/// Privacy: there is deliberately no device or install identifier. `reportID`
/// is random per report, so reports from the same device cannot be correlated.
public struct CrashReport: Codable, Sendable, Equatable {
    /// Client-generated; the server's idempotency key.
    public var reportID: UUID
    public var appBundleID: String
    public var appVersion: String
    public var buildNumber: String
    public var osVersion: String
    /// Hardware family only, e.g. "iPhone15,3".
    public var deviceModel: String
    public var platformArchitecture: String?
    /// MetricKit's reporting window (already day-coarse).
    public var windowStart: Date
    public var windowEnd: Date
    public var diagnostics: [Diagnostic]

    public init(
        reportID: UUID = UUID(),
        appBundleID: String,
        appVersion: String,
        buildNumber: String,
        osVersion: String,
        deviceModel: String,
        platformArchitecture: String? = nil,
        windowStart: Date,
        windowEnd: Date,
        diagnostics: [Diagnostic]
    ) {
        self.reportID = reportID
        self.appBundleID = appBundleID
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.osVersion = osVersion
        self.deviceModel = deviceModel
        self.platformArchitecture = platformArchitecture
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.diagnostics = diagnostics
    }
}

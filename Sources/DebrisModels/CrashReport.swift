import Foundation

public enum CrashReportSchema {
    public static let current = 2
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
/// Never on the wire (enforced by the types simply not having fields):
/// `regionFormat`, `pid`, `signpostData`, `states`, ObjC exception message
/// strings, and no wall-clock time beyond MetricKit's day-coarse `timeRange`.
public struct CrashReport: Codable, Sendable, Equatable {
    /// Client-generated; the server's idempotency key.
    public var reportID: UUID
    public var appBundleID: String
    public var appVersion: String
    public var buildNumber: String
    /// `Environment.osVersion.number`, e.g. "27.0". The OS build number is
    /// deliberately not collected — day-coarse fleet data doesn't need it.
    public var osVersion: String
    /// `Environment.osVersion.platform`, e.g. "iOS".
    public var platform: String?
    /// Hardware family only, e.g. "iPhone15,3".
    public var deviceModel: String
    public var platformArchitecture: String?
    public var isTestFlightApp: Bool?
    public var lowPowerModeEnabled: Bool?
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
        platform: String? = nil,
        deviceModel: String,
        platformArchitecture: String? = nil,
        isTestFlightApp: Bool? = nil,
        lowPowerModeEnabled: Bool? = nil,
        windowStart: Date,
        windowEnd: Date,
        diagnostics: [Diagnostic]
    ) {
        self.reportID = reportID
        self.appBundleID = appBundleID
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.osVersion = osVersion
        self.platform = platform
        self.deviceModel = deviceModel
        self.platformArchitecture = platformArchitecture
        self.isTestFlightApp = isTestFlightApp
        self.lowPowerModeEnabled = lowPowerModeEnabled
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.diagnostics = diagnostics
    }
}

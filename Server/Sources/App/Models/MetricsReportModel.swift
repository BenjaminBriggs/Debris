import DebrisModels
import Fluent
import Vapor

/// One daily metric report, denormalized for querying. The metric families
/// themselves live in the `payload` jsonb column as the wire `MetricsPayload`.
final class MetricsReportModel: Model, @unchecked Sendable {
    static let schema = "metrics_reports"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "client_report_id")
    var clientReportID: UUID

    @Parent(key: "app_id")
    var app: AppModel

    /// Deliberately date-granular (privacy): no receipt timestamp is stored.
    @Field(key: "received_on")
    var receivedOn: Date

    @Field(key: "window_start")
    var windowStart: Date

    @Field(key: "window_end")
    var windowEnd: Date

    // The metric environment is optional on the wire, so all of these are
    // nullable. A nil app_version renders as unattributed on the dashboard.
    @OptionalField(key: "app_version")
    var appVersion: String?

    @OptionalField(key: "build_number")
    var buildNumber: String?

    @OptionalField(key: "os_version")
    var osVersion: String?

    @OptionalField(key: "platform")
    var platform: String?

    @OptionalField(key: "device_model")
    var deviceModel: String?

    @OptionalField(key: "is_testflight_app")
    var isTestFlightApp: Bool?

    /// The client's 30-day rotating install token — the distinct-active-
    /// devices denominator for crash-free users. Nullable (pre-token clients).
    @OptionalField(key: "install_token")
    var installToken: UUID?

    /// The sampling fraction the client reported under; NULL = 1 (unsampled).
    @OptionalField(key: "sample_rate")
    var sampleRate: Double?

    /// Carried so the dashboard can flag approximate per-version attribution
    /// (the environment's version is the *latest* version in the window).
    @OptionalField(key: "includes_multiple_app_versions")
    var includesMultipleAppVersions: Bool?

    // A keyed struct, so Fluent's Postgres encoder lands it as a real jsonb
    // object (a top-level single-value Codable would store as a JSON string).
    @Field(key: "payload")
    var payload: MetricsPayload

    init() {}

    init(report: MetricsReport, appID: UUID) {
        self.clientReportID = report.reportID
        self.$app.id = appID
        self.receivedOn = Calendar(identifier: .gregorian).startOfDay(for: Date())
        self.windowStart = report.windowStart
        self.windowEnd = report.windowEnd
        self.appVersion = report.appVersion
        self.buildNumber = report.buildNumber
        self.osVersion = report.osVersion
        self.platform = report.platform
        self.deviceModel = report.deviceModel
        self.isTestFlightApp = report.isTestFlightApp
        self.installToken = report.installToken
        self.sampleRate = report.sampleRate
        self.includesMultipleAppVersions = report.includesMultipleAppVersions
        self.payload = report.metrics
    }
}

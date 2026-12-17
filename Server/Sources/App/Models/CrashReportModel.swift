import DebrisModels
import Fluent
import Vapor

/// One diagnostic, denormalized for querying. `diagnosticRaw` is the
/// diagnostic re-encoded from the typed wire structs — schema-exact, not
/// byte-verbatim: keys outside the wire schema are dropped at decode, so a
/// smuggled field can never persist (NegativePersistenceTests proves it).
/// The call stack lives once, inside `diagnostic_raw` (`callStackTree` is a
/// view onto it); a duplicate column doubled every row's largest field.
final class CrashReportModel: Model, @unchecked Sendable {
    static let schema = "crash_reports"

    @ID(key: .id)
    var id: UUID?

    @Field(key: "client_report_id")
    var clientReportID: UUID

    @Field(key: "diagnostic_index")
    var diagnosticIndex: Int

    @Parent(key: "app_id")
    var app: AppModel

    @Field(key: "kind")
    var kind: String

    @Field(key: "app_version")
    var appVersion: String

    @Field(key: "build_number")
    var buildNumber: String

    @Field(key: "os_version")
    var osVersion: String

    /// `Environment.osVersion.platform`, e.g. "iOS". Nullable (wire v2).
    @OptionalField(key: "platform")
    var platform: String?

    @Field(key: "device_model")
    var deviceModel: String

    @OptionalField(key: "is_testflight_app")
    var isTestFlightApp: Bool?

    @OptionalField(key: "low_power_mode")
    var lowPowerModeEnabled: Bool?

    /// The client's 30-day rotating install token, for distinct-device
    /// counts. Nullable: absent from pre-token clients. Linkability is capped
    /// client-side by the rotation, not by anything the server does.
    @OptionalField(key: "install_token")
    var installToken: UUID?

    /// The sampling fraction the client reported under; NULL = 1 (unsampled).
    /// Count aggregates scale by 1/rate to estimate fleet totals.
    @OptionalField(key: "sample_rate")
    var sampleRate: Double?

    /// True when `STACKS_PER_GROUP_PER_DAY` left the call stack out.
    @Field(key: "stack_omitted")
    var stackOmitted: Bool

    @OptionalField(key: "signal")
    var signal: Int?

    @OptionalField(key: "exception_type")
    var exceptionType: Int?

    /// The wire carries a full-width `UInt64`, but Postgres BIGINT is signed —
    /// the value is stored as `Int64(bitPattern:)` (no DDL needed) and read
    /// back through `exceptionCodeValue`. `diagnostic_raw` jsonb keeps the
    /// true numeric losslessly (jsonb numerics are arbitrary-precision).
    @OptionalField(key: "exception_code")
    var exceptionCode: Int64?

    /// The wire-true unsigned exception code, for display.
    var exceptionCodeValue: UInt64? {
        exceptionCode.map(UInt64.init(bitPattern:))
    }

    @OptionalField(key: "termination_reason")
    var terminationReason: String?

    @OptionalField(key: "termination_category")
    var terminationCategory: String?

    @OptionalField(key: "hang_duration_s")
    var hangDurationSeconds: Double?

    @OptionalField(key: "signature")
    var signature: String?

    @Field(key: "window_start")
    var windowStart: Date

    @Field(key: "window_end")
    var windowEnd: Date

    /// Deliberately date-granular (privacy): no receipt timestamp is stored.
    @Field(key: "received_on")
    var receivedOn: Date

    // A keyed struct, so Fluent's Postgres encoder lands it as a real jsonb
    // object (a top-level single-value Codable would store as a JSON string).
    @Field(key: "diagnostic_raw")
    var diagnosticRaw: Diagnostic

    /// The diagnostic's stack (stored inside `diagnostic_raw`).
    var callStackTree: CallStackTree {
        get { diagnosticRaw.callStackTree }
        set { diagnosticRaw.callStackTree = newValue }
    }

    /// App-recorded event trail from the session that ended in this
    /// diagnostic, oldest first. Crashes and memory exceptions; stored as
    /// jsonb at ingest (see IngestController's raw insert).
    @OptionalField(key: "breadcrumbs")
    var breadcrumbs: [Breadcrumb]?

    init() {
        stackOmitted = false
    }

    init(report: CrashReport, diagnostic: Diagnostic, index: Int, appID: UUID) {
        self.clientReportID = report.reportID
        self.diagnosticIndex = index
        self.$app.id = appID
        self.kind = diagnostic.kind.rawValue
        self.appVersion = report.appVersion
        self.buildNumber = report.buildNumber
        self.osVersion = report.osVersion
        self.platform = report.platform
        self.deviceModel = report.deviceModel
        self.isTestFlightApp = report.isTestFlightApp
        self.lowPowerModeEnabled = report.lowPowerModeEnabled
        self.installToken = report.installToken
        self.sampleRate = report.sampleRate
        self.stackOmitted = false
        self.signal = diagnostic.signal
        self.exceptionType = diagnostic.exceptionType
        self.exceptionCode = diagnostic.exceptionCode.map(Int64.init(bitPattern:))
        self.terminationReason = diagnostic.terminationReason
        self.terminationCategory = diagnostic.terminationCategory
        self.hangDurationSeconds = diagnostic.hangDurationSeconds
        self.signature = CrashSignature.compute(for: diagnostic)
        self.windowStart = report.windowStart
        self.windowEnd = report.windowEnd
        self.receivedOn = UTCDay.today()
        self.diagnosticRaw = diagnostic
        self.breadcrumbs = diagnostic.breadcrumbs
    }
}

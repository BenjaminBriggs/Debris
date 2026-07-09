import DebrisModels
import Fluent
import Vapor

/// One diagnostic, denormalized for querying. The verbatim wire payload is in
/// `diagnosticRaw`; `callStackTree` duplicates the stack for jsonb queries.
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

    @Field(key: "device_model")
    var deviceModel: String

    @OptionalField(key: "signal")
    var signal: Int?

    @OptionalField(key: "exception_type")
    var exceptionType: Int?

    @OptionalField(key: "exception_code")
    var exceptionCode: Int?

    @OptionalField(key: "termination_reason")
    var terminationReason: String?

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

    // Typed as a dictionary rather than JSONValue: Fluent's Postgres encoder
    // stores a top-level single-value-container Codable as a JSON *string*,
    // not a jsonb object. Keyed at the top level it lands as real jsonb.
    // (MetricKit's callStackTree top level is always an object.)
    @Field(key: "call_stack_tree")
    var callStackTree: [String: JSONValue]

    @Field(key: "diagnostic_raw")
    var diagnosticRaw: Diagnostic

    var callStackTreeValue: JSONValue { .object(callStackTree) }

    init() {}

    init(report: CrashReport, diagnostic: Diagnostic, index: Int, appID: UUID) {
        self.clientReportID = report.reportID
        self.diagnosticIndex = index
        self.$app.id = appID
        self.kind = diagnostic.kind.rawValue
        self.appVersion = report.appVersion
        self.buildNumber = report.buildNumber
        self.osVersion = report.osVersion
        self.deviceModel = report.deviceModel
        self.signal = diagnostic.signal
        self.exceptionType = diagnostic.exceptionType
        self.exceptionCode = diagnostic.exceptionCode
        self.terminationReason = diagnostic.terminationReason
        self.hangDurationSeconds = diagnostic.hangDurationSeconds
        self.signature = CrashSignature.compute(for: diagnostic)
        self.windowStart = report.windowStart
        self.windowEnd = report.windowEnd
        self.receivedOn = Calendar(identifier: .gregorian).startOfDay(for: Date())
        if case .object(let dictionary) = diagnostic.callStackTree {
            self.callStackTree = dictionary
        } else {
            self.callStackTree = ["_raw": diagnostic.callStackTree]
        }
        self.diagnosticRaw = diagnostic
    }
}

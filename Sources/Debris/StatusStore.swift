import DebrisModels
import Foundation
import os

/// The outcome of the most recent upload drain that actually spoke to the
/// server, for debug surfaces (`DebrisStatusSnapshot`/`DebrisStatusView`).
/// A rejection here is the number-one adoption failure signal: the upload was
/// refused, and the SDK keeps the reports unless the server said it can never
/// accept them.
public struct DebrisUploadOutcome: Codable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        /// Every batch was accepted by the server.
        case accepted
        /// The upload was refused (3xx, 401, 403, other 4xx, or a 400/422/413
        /// from a proxy in front of the server — the reports stay queued), or
        /// the server discarded reports it can never accept (its own
        /// 400/422/413). Almost always a configuration problem (wrong
        /// `endpoint_url`, bad `api_key`, wire-schema mismatch, a proxy's
        /// body limit).
        case rejected
        /// 429/5xx/network failure; reports stay queued and retry later.
        case transientFailure
    }

    public var category: Category
    /// The HTTP status behind the category, when one was received (nil for
    /// network errors and encode failures; unset for clean acceptance).
    public var statusCode: Int?
    public var date: Date

    public init(category: Category, statusCode: Int? = nil, date: Date) {
        self.category = category
        self.statusCode = statusCode
        self.date = date
    }

    /// Short human label for debug surfaces ("Rejected (HTTP 401)") — the
    /// text `DebrisStatusView`'s outcome row shows.
    public var displayLabel: String {
        let code = statusCode.map { " (HTTP \($0))" } ?? ""
        switch category {
        case .accepted: return "Accepted"
        case .rejected: return "Rejected\(code)"
        case .transientFailure: return "Failed\(code) — will retry"
        }
    }
}

/// A local write Debris could not complete — almost always a full disk.
/// What it carried (a report, or the opt-out choice) did not persist.
public struct DebrisSaveFailure: Sendable, Equatable {
    /// What was being saved, e.g. "diagnostic report", "non-fatal".
    public var what: String
    public var reason: String
    public var date: Date

    public init(what: String, reason: String, date: Date) {
        self.what = what
        self.reason = reason
        self.date = date
    }

    init(what: String, error: any Error, date: Date = Date()) {
        self.init(what: what, reason: error.localizedDescription, date: date)
    }
}

/// Small persisted status under `Debris/status/`:
/// - `latest-metrics.json` — the latest wire `MetricsReport`, overwritten per
///   delivery (the debug UI's snapshot source).
/// - `upload-state.json` — the upload-throttle clock, the last genuinely
///   accepted upload, and the last drain outcome.
/// - `environment.json` — the TestFlight flag from the latest MetricKit
///   delivery, for non-fatals.
///
/// Best-effort: reads return nil on missing/corrupt files, writes swallow
/// errors (status is advisory, never load-bearing for report delivery).
actor StatusStore {
    private let logger = Logger(subsystem: "com.debris.reporter", category: "Status")
    /// In memory only: when the disk is full, writing the failure down
    /// would fail too.
    private var latestSaveFailure: DebrisSaveFailure?

    private struct UploadState: Codable {
        /// Throttle clock: any drain that emptied the queue, permanent
        /// rejections included (retrying can't help, so the clock advances).
        var lastDrainDate: Date?
        /// Only drains in which the server accepted every batch — what the
        /// debug UI truthfully calls "last successful upload".
        var lastSuccessfulUploadDate: Date?
        var lastOutcome: DebrisUploadOutcome?
        /// Automatic drains wait until this date after a transient failure:
        /// the server's Retry-After, or an exponential backoff. Persisted so
        /// a quota 429 or an outage isn't answered with a full resend on
        /// every foreground.
        var notBefore: Date?
        /// Transient failures in a row, for the backoff's exponent.
        var consecutiveFailures: Int?
        var deferredMetrics: DeferredMetrics?
    }

    /// Metrics held back by `metrics_upload_spread`: when they may go, and
    /// which token epoch they belong to. Persisted, so an app that is only
    /// ever opened for a few seconds still sends them the next time.
    struct DeferredMetrics: Codable, Equatable {
        /// When the drain they belong to ran. The throttle clock counts from
        /// here once they have gone, not from when they went: a crash that
        /// turns up after yesterday's metrics must not wait another day.
        var drainDate: Date
        var sendAfter: Date
        /// Nil = reports from before tokens existed.
        var token: UUID?

        var epoch: UploadEpoch { UploadEpoch(token: token) }
    }

    private let directory: URL
    private let fileManager = FileManager.default

    init(directory: URL? = nil) {
        self.directory = directory ?? DebrisContainer.base.appending(component: "status")
    }

    /// The upload-throttle clock. Falls back to the success date for state
    /// files written before the clock/success split, preserving the throttle
    /// across the SDK update.
    func lastDrainDate() -> Date? {
        let state = read(UploadState.self, from: "upload-state.json")
        return state?.lastDrainDate ?? state?.lastSuccessfulUploadDate
    }

    func lastSuccessfulUploadDate() -> Date? {
        read(UploadState.self, from: "upload-state.json")?.lastSuccessfulUploadDate
    }

    func lastUploadOutcome() -> DebrisUploadOutcome? {
        read(UploadState.self, from: "upload-state.json")?.lastOutcome
    }

    /// The earliest date an automatic drain may run (nil = no backoff).
    func notBeforeDate() -> Date? {
        read(UploadState.self, from: "upload-state.json")?.notBefore
    }

    /// Transient failures since the last drain that wasn't one.
    func consecutiveTransientFailures() -> Int {
        read(UploadState.self, from: "upload-state.json")?.consecutiveFailures ?? 0
    }

    func deferredMetrics() -> DeferredMetrics? {
        read(UploadState.self, from: "upload-state.json")?.deferredMetrics
    }

    /// False when it couldn't be saved (a full disk).
    @discardableResult
    func setDeferredMetrics(_ deferred: DeferredMetrics?) -> Bool {
        var state = read(UploadState.self, from: "upload-state.json") ?? UploadState()
        guard state.deferredMetrics != deferred else { return true }
        state.deferredMetrics = deferred
        write(state, to: "upload-state.json")
        // Dates lose their fractions on disk, so compare only whether it's there.
        return (deferredMetrics() == nil) == (deferred == nil)
    }

    /// Records what a drain did. The clock only advances when everything
    /// pending left the queue; the success date only when the server
    /// genuinely accepted every batch. A transient failure counts toward
    /// the backoff and stores `notBefore`; any other outcome clears both.
    /// `clock` sets the clock to another date than the outcome's.
    func recordDrainOutcome(
        _ outcome: DebrisUploadOutcome, advancingClock: Bool, clock: Date? = nil,
        notBefore: Date? = nil
    ) {
        var state = read(UploadState.self, from: "upload-state.json") ?? UploadState()
        state.lastOutcome = outcome
        if let clock {
            state.lastDrainDate = clock
        } else if advancingClock {
            state.lastDrainDate = outcome.date
        }
        if outcome.category == .accepted {
            state.lastSuccessfulUploadDate = outcome.date
        }
        if outcome.category == .transientFailure {
            state.consecutiveFailures = (state.consecutiveFailures ?? 0) + 1
            state.notBefore = notBefore
        } else {
            state.consecutiveFailures = nil
            state.notBefore = nil
        }
        write(state, to: "upload-state.json")
    }

    /// Logs a failed local write and keeps it for the debug surface.
    func recordSaveFailure(_ failure: DebrisSaveFailure) {
        logger.error("""
            Could not save \(failure.what, privacy: .public): \(failure.reason, privacy: .public)
            """)
        latestSaveFailure = failure
    }

    func lastSaveFailure() -> DebrisSaveFailure? {
        latestSaveFailure
    }

    /// The TestFlight flag from the latest MetricKit delivery — the only
    /// offline source for it. Non-fatals are built in-process, where the
    /// alternatives (the deprecated receipt URL, StoreKit's
    /// AppTransaction) are unreliable or would contact Apple.
    func isTestFlightApp() -> Bool? {
        read(EnvironmentState.self, from: "environment.json")?.isTestFlightApp
    }

    func recordTestFlightFlag(_ isTestFlightApp: Bool) {
        guard self.isTestFlightApp() != isTestFlightApp else { return }
        write(EnvironmentState(isTestFlightApp: isTestFlightApp), to: "environment.json")
    }

    private struct EnvironmentState: Codable {
        var isTestFlightApp: Bool?
    }

    func latestMetrics() -> MetricsReport? {
        read(MetricsReport.self, from: "latest-metrics.json")
    }

    func saveLatestMetrics(_ report: MetricsReport) {
        write(report, to: "latest-metrics.json")
    }

    // MARK: - Files

    private func read<Value: Decodable>(_ type: Value.Type, from name: String) -> Value? {
        guard let data = try? Data(contentsOf: directory.appending(component: name)) else {
            return nil
        }
        return try? CrashReportCoding.decoder().decode(Value.self, from: data)
    }

    private func write<Value: Encodable>(_ value: Value, to name: String) {
        guard let data = try? CrashReportCoding.encoder().encode(value) else { return }
        try? ensureDirectory()
        let url = directory.appending(component: name)
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: [.atomic])
        #endif
    }

    private func ensureDirectory() throws {
        guard fileManager.fileExists(atPath: directory.path) == false else { return }
        // Never leaves the device via backup (see DebrisContainer).
        try DebrisContainer.prepareDataDirectory(directory)
    }
}

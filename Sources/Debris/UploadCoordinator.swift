import DebrisModels
import Foundation

/// Owns both uploaders and the throttle clock: a drain happens at most once
/// per `interval` seconds of *successful* uploading. Failures keep per-batch
/// retry/backoff inside `BatchUploader` and never touch the clock.
actor UploadCoordinator {
    private let diagnosticsUploader: BatchUploader<CrashReport>
    private let metricsUploader: BatchUploader<MetricsReport>
    private let status: StatusStore
    private let optOut: OptOutStore
    /// Minimum seconds between successful drains; `0` means always due.
    private let interval: TimeInterval
    /// Injected for tests.
    private let now: @Sendable () -> Date
    /// Actors are reentrant: without this guard, a second drain entering
    /// while the first awaits inside a flush would hit `BatchUploader`'s
    /// own `isFlushing` guard (returning `.nothingPending` for work the
    /// first caller is still failing at), flush the *other* queue itself,
    /// and record success — advancing the throttle clock mid-transient-
    /// failure and re-queuing an immediate retry burst. Riding callers
    /// drop out instead; the in-flight drain sends everything pending, and
    /// anything saved after its read waits for the next trigger, exactly
    /// as it would have under sequential execution of the two calls.
    private var isDraining = false

    init(
        diagnosticsUploader: BatchUploader<CrashReport>,
        metricsUploader: BatchUploader<MetricsReport>,
        status: StatusStore,
        interval: TimeInterval,
        optOut: OptOutStore = OptOutStore(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.diagnosticsUploader = diagnosticsUploader
        self.metricsUploader = metricsUploader
        self.status = status
        self.interval = interval
        self.optOut = optOut
        self.now = now
    }

    func drainIfDue() async {
        let last = await status.lastDrainDate()
        // nil last (first-ever run) → due. A last drain in the future means
        // the clock went backwards: due, or nothing would upload until the
        // clock caught up.
        if let last, last <= now(), now().timeIntervalSince(last) < interval { return }
        await drainNow()
    }

    /// Drains without the due-check. Diagnostics first, then metrics.
    /// No-op while another drain is in flight (see `isDraining`).
    func drainNow() async {
        // The opt-out gate for uploads: reports queued by previous sessions
        // must not leave the device once the user said no.
        if optOut.isOptedOut { return }
        if isDraining { return }
        isDraining = true
        defer { isDraining = false }
        let diagnostics = await diagnosticsUploader.flush()
        let metrics = await metricsUploader.flush()
        let merged = FlushResult.merge(diagnostics, metrics)
        // An empty drain records nothing and leaves the clock untouched, so
        // the next real payload isn't delayed.
        guard merged.outcome != .nothingPending else { return }
        // A rejection anywhere in the drain is the headline outcome — the
        // server refused (reports kept) or reports were discarded as
        // unacceptable — and status must say so rather than reporting the
        // drain as a success.
        let category: DebrisUploadOutcome.Category =
            merged.hadRejection ? .rejected
            : merged.outcome == .failed ? .transientFailure
            : .accepted
        let statusCode: Int? = switch category {
        case .rejected: merged.rejectionStatusCode
        case .transientFailure: merged.transientStatusCode
        case .accepted: nil
        }
        await status.recordDrainOutcome(
            DebrisUploadOutcome(category: category, statusCode: statusCode, date: now()),
            // The clock advances when everything pending left the queue, or
            // when the server refused outright — a configuration problem
            // that retrying sooner than the interval can't fix. A transient
            // failure never advances it.
            advancingClock: merged.outcome == .allAccepted || merged.outcome == .refused
        )
    }
}

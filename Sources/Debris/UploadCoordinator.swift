import DebrisModels
import Foundation

/// Owns both uploaders and the throttle clock: a drain happens at most once
/// per `interval` seconds of *successful* uploading. Failures never touch the
/// clock; they set a persisted "not before" date instead (the server's
/// Retry-After, or an exponential backoff), which automatic drains respect.
///
/// A drain sends one install-token epoch (see `UploadEpoch`): the oldest
/// queued. Any other epoch waits for a later drain, so an old token and its
/// successor never upload back to back.
actor UploadCoordinator {
    /// First backoff after a transient failure; it doubles per failure in a
    /// row, up to `maxBackoff`.
    static let baseBackoff: TimeInterval = 60
    /// Also the cap on a server's Retry-After (the quota 429 sends the
    /// seconds until midnight UTC). A `notBefore` further out than this
    /// means the clock went backwards, so it is ignored.
    static let maxBackoff: TimeInterval = 24 * 60 * 60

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
    /// Set by a drain that arrived while another ran. The running drain
    /// goes round once more for the same epoch, so a report saved during it
    /// (a fresh crash) goes now rather than a whole interval later.
    private var redrainRequested = false
    /// Injected for tests: the backoff's jitter factor.
    private let jitter: @Sendable () -> Double

    init(
        diagnosticsUploader: BatchUploader<CrashReport>,
        metricsUploader: BatchUploader<MetricsReport>,
        status: StatusStore,
        interval: TimeInterval,
        optOut: OptOutStore = OptOutStore(),
        now: @escaping @Sendable () -> Date = { Date() },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.5...1.5) }
    ) {
        self.diagnosticsUploader = diagnosticsUploader
        self.metricsUploader = metricsUploader
        self.status = status
        self.interval = interval
        self.optOut = optOut
        self.now = now
        self.jitter = jitter
    }

    func drainIfDue() async {
        let now = now()
        // Backing off after a transient failure. A date beyond the longest
        // possible backoff means the clock went backwards: ignore it.
        if let notBefore = await status.notBeforeDate(), notBefore > now,
           notBefore.timeIntervalSince(now) <= Self.maxBackoff {
            return
        }
        let last = await status.lastDrainDate()
        // nil last (first-ever run) → due. A last drain in the future means
        // the clock went backwards: due, or nothing would upload until the
        // clock caught up.
        if let last, last <= now, now.timeIntervalSince(last) < interval { return }
        await drainNow()
    }

    /// How long to wait after `failures` transient failures in a row, given
    /// the server's Retry-After (if any): the longer of the two, capped.
    func backoff(failures: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let exponent = min(max(failures - 1, 0), 16)
        let exponential = Self.baseBackoff * Double(1 << exponent) * jitter()
        return min(max(exponential, retryAfter ?? 0), Self.maxBackoff)
    }

    /// Drains without the due-check: the oldest epoch, diagnostics first,
    /// then metrics. A call while another drain is in flight asks that drain
    /// to go round again (see `redrainRequested`) and returns.
    func drainNow() async {
        // The opt-out gate for uploads: reports queued by previous sessions
        // must not leave the device once the user said no.
        if optOut.isOptedOut { return }
        if isDraining {
            redrainRequested = true
            return
        }
        isDraining = true
        defer { isDraining = false }
        // Diagnostics' oldest epoch first; metrics' only when no diagnostics
        // are queued, or when the last drain was refused. A diagnostic that
        // can't get past a proxy stays queued after its token rotates, and
        // would otherwise pick its own epoch every time and hold back every
        // later epoch's metrics. Either way both uploaders send one epoch.
        var epoch = await diagnosticsUploader.oldestEpoch()
        let wasRefused = await status.lastUploadOutcome()?.category == .rejected
        if epoch == nil || wasRefused {
            epoch = await metricsUploader.oldestEpoch() ?? epoch
        }
        guard let epoch else { return }
        repeat {
            redrainRequested = false
            guard await drainOnce(epoch: epoch) else { return }
        } while redrainRequested && optOut.isOptedOut == false
    }

    /// One pass over `epoch`. True when the pass delivered and a redrain
    /// may follow; false after a failure or refusal, or when nothing was sent.
    private func drainOnce(epoch: UploadEpoch) async -> Bool {
        let diagnostics = await diagnosticsUploader.flush(epoch: epoch)
        let metrics = await metricsUploader.flush(epoch: epoch)
        let merged = FlushResult.merge(diagnostics, metrics)
        // An empty drain records nothing and leaves the clock untouched, so
        // the next real payload isn't delayed.
        guard merged.outcome != .nothingPending else { return false }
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
        let date = now()
        var notBefore: Date?
        if category == .transientFailure {
            let failures = await status.consecutiveTransientFailures() + 1
            notBefore = date.addingTimeInterval(
                backoff(failures: failures, retryAfter: merged.retryAfter))
        }
        await status.recordDrainOutcome(
            DebrisUploadOutcome(category: category, statusCode: statusCode, date: date),
            // The clock advances when everything pending in the epoch left
            // the queue, or when the server refused outright — a
            // configuration problem that retrying sooner than the interval
            // can't fix. A transient failure never advances it.
            advancingClock: merged.outcome == .allAccepted || merged.outcome == .refused,
            notBefore: notBefore
        )
        return merged.outcome == .allAccepted
    }
}

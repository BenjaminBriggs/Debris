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
///
/// With a `metricsSpread`, an automatic drain sends diagnostics at once and
/// puts that epoch's metrics off by a random part of it. Until those have
/// been tried, drains stay on their epoch, for the same reason.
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
    /// Longest random wait before an automatic drain sends metrics; 0 = none.
    private let metricsSpread: TimeInterval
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
    /// One of those drains was sending metrics too (their wait was over).
    private var redrainSendsMetrics = false
    /// Injected for tests: the backoff's jitter factor.
    private let jitter: @Sendable () -> Double
    /// Injected for tests: where in the spread this phone lands, 0..<1.
    private let spreadRoll: @Sendable () -> Double
    /// Wakes a running app when its metrics may go. If the app is suspended
    /// first, the next launch or foreground sends them.
    private var wake: Task<Void, Never>?

    init(
        diagnosticsUploader: BatchUploader<CrashReport>,
        metricsUploader: BatchUploader<MetricsReport>,
        status: StatusStore,
        interval: TimeInterval,
        metricsSpread: TimeInterval = 0,
        optOut: OptOutStore = OptOutStore(),
        now: @escaping @Sendable () -> Date = { Date() },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.5...1.5) },
        spreadRoll: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.diagnosticsUploader = diagnosticsUploader
        self.metricsUploader = metricsUploader
        self.status = status
        self.interval = interval
        self.metricsSpread = metricsSpread
        self.optOut = optOut
        self.now = now
        self.jitter = jitter
        self.spreadRoll = spreadRoll
    }

    deinit {
        wake?.cancel()
    }

    func drainIfDue() async {
        let now = now()
        // Backing off after a transient failure. A date beyond the longest
        // possible backoff means the clock went backwards: ignore it.
        if let notBefore = await status.notBeforeDate(), notBefore > now,
           notBefore.timeIntervalSince(now) <= Self.maxBackoff {
            return
        }
        // Metrics put off earlier are owed whatever the interval says: the
        // diagnostics they were parted from may have moved the clock on. A
        // date further out than the spread means the clock went backwards.
        if let deferred = await status.deferredMetrics() {
            let wait = deferred.sendAfter.timeIntervalSince(now)
            if wait <= 0 || wait > metricsSpread {
                await drainNow()
                return
            }
            wakeForMetrics(in: wait)
        }
        let last = await status.lastDrainDate()
        // nil last (first-ever run) → due. A last drain in the future means
        // the clock went backwards: due, or nothing would upload until the
        // clock caught up.
        if let last, last <= now, now.timeIntervalSince(last) < interval { return }
        await drain(holdingMetrics: metricsSpread > 0)
    }

    /// How long to wait after `failures` transient failures in a row, given
    /// the server's Retry-After (if any): the longer of the two, capped.
    func backoff(failures: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let exponent = min(max(failures - 1, 0), 16)
        let exponential = Self.baseBackoff * Double(1 << exponent) * jitter()
        return min(max(exponential, retryAfter ?? 0), Self.maxBackoff)
    }

    /// Drains everything without the due-check: the oldest epoch,
    /// diagnostics first, then metrics. A call while another drain is in
    /// flight asks that drain to go round again (see `redrainRequested`) and
    /// returns.
    func drainNow() async {
        await drain(holdingMetrics: false)
    }

    private func drain(holdingMetrics: Bool) async {
        // The opt-out gate for uploads: reports queued by previous sessions
        // must not leave the device once the user said no.
        if optOut.isOptedOut { return }
        if isDraining {
            redrainRequested = true
            if holdingMetrics == false { redrainSendsMetrics = true }
            return
        }
        isDraining = true
        defer {
            isDraining = false
            redrainSendsMetrics = false
        }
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
        if let deferred = await status.deferredMetrics() {
            if await metricsUploader.hasPending(epoch: deferred.epoch) {
                epoch = deferred.epoch
            } else {
                // Purged, or pushed out of the queue by newer reports.
                await status.setDeferredMetrics(nil)
            }
        }
        guard let epoch else { return }
        repeat {
            redrainRequested = false
            let holds = holdingMetrics && redrainSendsMetrics == false
            guard await drainOnce(epoch: epoch, holdingMetrics: holds) else { return }
        } while redrainRequested && optOut.isOptedOut == false
    }

    /// One pass over `epoch`. True when a redrain may follow: the pass
    /// delivered, or had nothing to send. False after a failure or refusal.
    private func drainOnce(epoch: UploadEpoch, holdingMetrics: Bool) async -> Bool {
        let diagnostics = await diagnosticsUploader.flush(epoch: epoch)
        let metrics: FlushResult
        var deferred: StatusStore.DeferredMetrics?
        if holdingMetrics, await putOffMetrics(epoch: epoch) {
            metrics = FlushResult(outcome: .nothingPending)
        } else {
            metrics = await metricsUploader.flush(epoch: epoch)
            // Their turn is over, whatever came of it. After a failure they
            // are ordinary pending metrics again: holding every drain to
            // their epoch until they got through could keep a newer epoch's
            // crashes back for a month.
            deferred = await status.deferredMetrics()
            await status.setDeferredMetrics(nil)
        }
        let merged = FlushResult.merge(diagnostics, metrics)
        // An empty drain records nothing and leaves the clock untouched, so
        // the next real payload isn't delayed.
        guard merged.outcome != .nothingPending else { return true }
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
        // Metrics that had been put off are the rest of an earlier drain, so
        // on their own they don't move the clock past it. If they failed,
        // that drain did: due again as soon as the backoff is over.
        var clock: Date?
        if let deferred {
            if category == .transientFailure {
                clock = Date(timeIntervalSince1970: 0)
            } else if diagnostics.outcome == .nothingPending {
                clock = deferred.drainDate
            }
        }
        await status.recordDrainOutcome(
            DebrisUploadOutcome(category: category, statusCode: statusCode, date: date),
            // The clock advances when everything pending in the epoch left
            // the queue, or when the server refused outright — a
            // configuration problem that retrying sooner than the interval
            // can't fix. A transient failure never advances it.
            advancingClock: merged.outcome == .allAccepted || merged.outcome == .refused,
            clock: clock,
            notBefore: notBefore
        )
        return merged.outcome == .allAccepted
    }

    /// Picks when this epoch's queued metrics may go, once. False when that
    /// couldn't be saved: they go now, or every drain would pick again.
    private func putOffMetrics(epoch: UploadEpoch) async -> Bool {
        guard await status.deferredMetrics() == nil,
              await metricsUploader.hasPending(epoch: epoch) else { return true }
        let wait = metricsSpread * spreadRoll()
        let date = now()
        guard await status.setDeferredMetrics(
            .init(drainDate: date, sendAfter: date.addingTimeInterval(wait), token: epoch.token))
        else { return false }
        wakeForMetrics(in: wait)
        return true
    }

    private func wakeForMetrics(in seconds: TimeInterval) {
        guard wake == nil else { return }
        wake = Task { [weak self] in
            // A second's grace, so the deadline has passed on waking.
            guard (try? await Task.sleep(for: .seconds(seconds + 1))) != nil else { return }
            await self?.metricsDue()
        }
    }

    private func metricsDue() async {
        wake = nil
        await drainIfDue()
    }
}

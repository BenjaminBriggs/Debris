#if canImport(MetricKit)
import DebrisModels
import Foundation
import MetricKit
import os

/// A point-in-time view of the reporter's local state, for host apps' debug
/// menus (see `DebrisStatusView` in the `DebrisDebugUI` product).
public struct DebrisStatusSnapshot: Sendable {
    /// The latest wire metrics report MetricKit delivered, if any.
    public var latestMetrics: MetricsReport?
    public var pendingDiagnostics: Int
    public var pendingMetrics: Int
    /// The last drain in which the server accepted every batch. Nil until
    /// then — a rejected upload never refreshes this.
    public var lastSuccessfulUpload: Date?
    /// What the most recent drain that spoke to the server actually did.
    /// `.rejected` means the server refused reports and the SDK deleted
    /// them — check `endpoint_url` and `api_key`.
    public var lastUploadOutcome: DebrisUploadOutcome?

    public init(
        latestMetrics: MetricsReport? = nil,
        pendingDiagnostics: Int = 0,
        pendingMetrics: Int = 0,
        lastSuccessfulUpload: Date? = nil,
        lastUploadOutcome: DebrisUploadOutcome? = nil
    ) {
        self.latestMetrics = latestMetrics
        self.pendingDiagnostics = pendingDiagnostics
        self.pendingMetrics = pendingMetrics
        self.lastSuccessfulUpload = lastSuccessfulUpload
        self.lastUploadOutcome = lastUploadOutcome
    }
}

/// Public entry point. Call once, early in app launch:
///
///     try DebrisReporter.shared.start()          // reads DebrisConfig.plist
///
/// or, for manual setups and tests:
///
///     DebrisReporter.shared.start(configuration: ...)
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
// The tvOS 27 SDK ships a MetricKit module (so canImport passes) but marks
// MetricManager and the diagnostic types unavailable; matching that here keeps
// Debris compiling into tvOS targets as an empty module, as v1 did.
@available(tvOS, unavailable)
public final class DebrisReporter: Sendable {
    public static let shared = DebrisReporter()

    private let logger = Logger(subsystem: "com.debris.reporter", category: "DebrisReporter")

    private struct Started {
        // The consumers' for-await tasks are what keep reports flowing;
        // retained for the app's lifetime.
        var consumer: DiagnosticReportConsumer
        #if !os(visionOS)
        // `MetricManager.metricReports` is visionOS-unavailable in the SDK.
        var metricsConsumer: MetricsConsumer
        #endif
        var configuration: DebrisConfiguration
        var breadcrumbs: BreadcrumbStore
        var coordinator: UploadCoordinator
        var statusStore: StatusStore
        var diagnosticsStore: PendingStore<CrashReport>
        var metricsStore: PendingStore<MetricsReport>
        var foregroundObserver: ForegroundObserver
        var installToken: InstallTokenStore
        /// Non-fatals recorded this session, against the per-session cap.
        var nonFatalsCaptured = 0
    }

    private let state = OSAllocatedUnfairLock<Started?>(initialState: nil)
    /// The persisted "share diagnostics" toggle — usable before `start()`.
    private let optOut = OptOutStore()

    private init() {}

    /// Whether collection and upload are enabled (default true). The value
    /// is persisted: opting out stops new diagnostics, metrics, breadcrumbs,
    /// and non-fatals from being saved AND stops queued reports from earlier
    /// sessions from uploading — effective immediately, surviving restarts.
    public var isCollectionEnabled: Bool {
        optOut.isOptedOut == false
    }

    /// Sets the persisted "share diagnostics" toggle. Callable before or
    /// after `start()`. Disabling does not delete already-queued data —
    /// pair with `purgeLocalData()` for a full "forget me".
    public func setCollectionEnabled(_ enabled: Bool) {
        optOut.setOptedOut(enabled == false)
        if enabled == false {
            logger.notice("Debris collection disabled by user opt-out")
        }
    }

    /// Deletes everything Debris stored on this device: pending report
    /// queues, breadcrumb session logs, upload status, and the install
    /// token. The opt-out preference survives. A later opt-in starts from a
    /// fresh install token — nothing links across the purge.
    public func purgeLocalData() {
        optOut.purgeLocalData()
        logger.notice("Debris local data purged")
    }

    /// Loads DebrisConfig.plist (downloaded from the Debris dashboard) from
    /// the main bundle and starts collecting.
    public func start() throws {
        start(configuration: try BootstrapConfig.load().configuration())
    }

    /// True for `.appex` processes, where Debris deliberately does not run:
    /// MetricKit delivery to extension processes is untested, the
    /// foreground-drain trigger never fires there, and the extension's own
    /// container would mint a second install token — one device counted
    /// twice in "users affected". Add Debris to the host app instead.
    static func isAppExtension(bundlePath: String = Bundle.main.bundlePath) -> Bool {
        bundlePath.hasSuffix(".appex")
    }

    public func start(configuration: DebrisConfiguration) {
        guard Self.isAppExtension() == false else {
            logger.notice(
                "DebrisReporter.start() is a no-op in app extensions — add Debris to the host app instead")
            return
        }
        let started: Bool = state.withLock { current in
            guard current == nil else { return false }
            let diagnosticsStore = PendingStore<CrashReport>()
            let metricsStore = PendingStore<MetricsReport>()
            let statusStore = StatusStore()
            let coordinator = UploadCoordinator(
                diagnosticsUploader: BatchUploader<CrashReport>(
                    configuration: configuration, store: diagnosticsStore),
                metricsUploader: BatchUploader<MetricsReport>(
                    configuration: configuration, store: metricsStore),
                status: statusStore,
                interval: configuration.uploadInterval,
                optOut: optOut
            )
            let breadcrumbs = BreadcrumbStore()
            let installToken = InstallTokenStore()
            // One manager registering everything — late subscription to a
            // second instance would lose data.
            let manager = MetricManager()
            let consumer = DiagnosticReportConsumer(
                manager: manager,
                configuration: configuration,
                store: diagnosticsStore,
                coordinator: coordinator,
                breadcrumbs: breadcrumbs,
                installToken: installToken,
                optOut: optOut
            )
            #if !os(visionOS)
            let metricsConsumer = MetricsConsumer(
                manager: manager,
                configuration: configuration,
                metricsStore: metricsStore,
                statusStore: statusStore,
                coordinator: coordinator,
                installToken: installToken,
                optOut: optOut
            )
            #endif
            let foregroundObserver = ForegroundObserver(coordinator: coordinator)
            #if !os(visionOS)
            current = Started(
                consumer: consumer,
                metricsConsumer: metricsConsumer,
                configuration: configuration,
                breadcrumbs: breadcrumbs,
                coordinator: coordinator,
                statusStore: statusStore,
                diagnosticsStore: diagnosticsStore,
                metricsStore: metricsStore,
                foregroundObserver: foregroundObserver,
                installToken: installToken
            )
            #else
            current = Started(
                consumer: consumer,
                configuration: configuration,
                breadcrumbs: breadcrumbs,
                coordinator: coordinator,
                statusStore: statusStore,
                diagnosticsStore: diagnosticsStore,
                metricsStore: metricsStore,
                foregroundObserver: foregroundObserver,
                installToken: installToken
            )
            #endif

            Task {
                // Start this session's log eagerly so a crumb-less session
                // yields an empty trail, not the one before it.
                await breadcrumbs.beginSession()
                // Reports generally arrive on the launch after the incident;
                // anything queued from previous launches uploads now if the
                // throttle interval has elapsed (first-ever run has no
                // persisted date and is always due).
                await coordinator.drainIfDue()
            }
            return true
        }
        if started == false {
            logger.warning("DebrisReporter.start() called more than once; ignoring")
        }
    }

    /// Records a breadcrumb, e.g. `addBreadcrumb("opened checkout")`.
    ///
    /// Crumbs are timestamped relative to session start, kept on disk (last
    /// 100 per session), and attached to any crash MetricKit later reports
    /// for that session. Do not put user content in messages — they are
    /// uploaded with crash reports. No-op before `start()`.
    public func addBreadcrumb(_ message: String) {
        guard isCollectionEnabled else { return }
        guard let breadcrumbs = state.withLock({ $0?.breadcrumbs }) else {
            logger.warning("addBreadcrumb(_:) called before start(); breadcrumb dropped")
            return
        }
        let recordedAt = Date()
        Task { await breadcrumbs.add(message: message, at: recordedAt) }
    }

    /// Non-fatals recorded per session before further captures are dropped —
    /// a hot loop calling `capture` must not flood the queue (breadcrumbs set
    /// the 100-per-session precedent).
    public static let maxNonFatalsPerSession = 100
    static let maxNonFatalMessageLength = 500
    static let maxNonFatalKeyLength = 200
    static let maxNonFatalContextPairs = 20
    static let maxNonFatalContextKeyLength = 64
    static let maxNonFatalContextValueLength = 200

    /// Records a developer-defined non-fatal event, e.g.
    /// `capture("payment decode failed", key: "payment-decode",
    /// context: ["endpoint": "/v2/checkout"])`.
    ///
    /// The event uploads with the system reports on the next due drain,
    /// carrying the calling thread's unsymbolicated stack and this session's
    /// breadcrumb trail. `key`, when given, defines the crash group (stable
    /// across releases as call sites move); otherwise events group by
    /// message. `context` is free key/value detail for the event's detail
    /// page (up to 20 pairs). Do not put user content in any of them — all
    /// are uploaded verbatim. No-op before `start()`, when the `non_fatals`
    /// collect flag is off, or past the per-session cap of
    /// `maxNonFatalsPerSession`.
    public func capture(
        _ message: String, key: String? = nil, context: [String: String]? = nil
    ) {
        guard isCollectionEnabled else { return }
        let started: Started? = state.withLock { current in
            guard var updated = current,
                  updated.configuration.collects.contains(.nonFatals),
                  updated.nonFatalsCaptured < Self.maxNonFatalsPerSession else { return nil }
            updated.nonFatalsCaptured += 1
            current = updated
            return updated
        }
        guard let started else {
            logger.warning("capture(_:key:) dropped: not started, non_fatals off, or session cap reached")
            return
        }
        // The stack must come from the caller's thread, synchronously.
        let tree = StackCapture.currentTree()
        let trimmedMessage = String(message.prefix(Self.maxNonFatalMessageLength))
        let trimmedKey = key.map { String($0.prefix(Self.maxNonFatalKeyLength)) }
        // Oversize context trims deterministically (sorted keys) rather than
        // dropping the event.
        let trimmedContext: [String: String]? = context.flatMap { pairs in
            guard pairs.isEmpty == false else { return nil }
            let kept = pairs.sorted { $0.key < $1.key }.prefix(Self.maxNonFatalContextPairs)
            // uniquingKeysWith: key truncation can collide.
            return Dictionary(kept.map { pair in
                (
                    String(pair.key.prefix(Self.maxNonFatalContextKeyLength)),
                    String(pair.value.prefix(Self.maxNonFatalContextValueLength))
                )
            }, uniquingKeysWith: { first, _ in first })
        }
        Task {
            // Out-of-cohort installs record nothing (see the consumers).
            let identity = await started.installToken.identity()
            guard identity.roll < started.configuration.sampleRate else { return }
            var diagnostic = Diagnostic(
                kind: .nonFatal,
                nonFatalMessage: trimmedMessage,
                nonFatalKey: trimmedKey,
                nonFatalContext: trimmedContext,
                callStackTree: tree
            )
            let trail = await started.breadcrumbs.currentSessionBreadcrumbs()
            diagnostic.breadcrumbs = trail.isEmpty ? nil : trail
            var report = NonFatalReport.report(diagnostic: diagnostic)
            report.installToken = identity.token
            report.sampleRate = started.configuration.sampleRate < 1
                ? started.configuration.sampleRate : nil
            try? await started.diagnosticsStore.save(report)
            await started.coordinator.drainIfDue()
        }
    }

    /// Local reporter status for debug UIs: the latest metric report, pending
    /// queue depths, and the last successful upload. Nil before `start()`.
    public func statusSnapshot() async -> DebrisStatusSnapshot? {
        guard let started = state.withLock({ $0 }) else { return nil }
        return DebrisStatusSnapshot(
            latestMetrics: await started.statusStore.latestMetrics(),
            pendingDiagnostics: await started.diagnosticsStore.count(),
            pendingMetrics: await started.metricsStore.count(),
            lastSuccessfulUpload: await started.statusStore.lastSuccessfulUploadDate(),
            lastUploadOutcome: await started.statusStore.lastUploadOutcome()
        )
    }
}
#endif

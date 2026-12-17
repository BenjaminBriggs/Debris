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
    /// `.rejected` means the server refused the reports (they stay queued)
    /// or discarded ones it can never accept — check `endpoint_url` and
    /// `api_key`.
    public var lastUploadOutcome: DebrisUploadOutcome?
    /// The most recent local write that failed this session (a report that
    /// could not be queued, or an opt-out that could not be saved) — almost
    /// always a full disk. Nil when every write succeeded.
    public var lastSaveFailure: DebrisSaveFailure?

    public init(
        latestMetrics: MetricsReport? = nil,
        pendingDiagnostics: Int = 0,
        pendingMetrics: Int = 0,
        lastSuccessfulUpload: Date? = nil,
        lastUploadOutcome: DebrisUploadOutcome? = nil,
        lastSaveFailure: DebrisSaveFailure? = nil
    ) {
        self.latestMetrics = latestMetrics
        self.pendingDiagnostics = pendingDiagnostics
        self.pendingMetrics = pendingMetrics
        self.lastSuccessfulUpload = lastSuccessfulUpload
        self.lastUploadOutcome = lastUploadOutcome
        self.lastSaveFailure = lastSaveFailure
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
    private let optOut: OptOutStore
    private let environment: Environment

    /// Where the reporter keeps its files and how it reaches the network —
    /// the seams tests drive `start()`/`capture()` end to end through.
    /// Production uses the defaults.
    struct Environment: Sendable {
        var baseDirectory: URL = DebrisContainer.base
        var sessionConfiguration: @Sendable () -> URLSessionConfiguration = { .ephemeral }
        var randomRoll: @Sendable () -> Double = { Double.random(in: 0..<1) }
        var uploadSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    }

    init(environment: Environment = Environment()) {
        self.environment = environment
        self.optOut = OptOutStore(baseDirectory: environment.baseDirectory)
    }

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
    ///
    /// The choice takes effect immediately either way. Returns false when it
    /// could not be saved (disk full): it then lasts only until the app
    /// exits, and the failure is logged — surface it if the toggle matters.
    @discardableResult
    public func setCollectionEnabled(_ enabled: Bool) -> Bool {
        let persisted = optOut.setOptedOut(enabled == false)
        if enabled == false {
            logger.notice("Debris collection disabled by user opt-out")
        }
        if persisted == false, let statusStore = state.withLock({ $0?.statusStore }) {
            let failure = DebrisSaveFailure(
                what: "opt-out choice", reason: "could not be saved; holds until the app exits",
                date: Date())
            Task { await statusStore.recordSaveFailure(failure) }
        }
        return persisted
    }

    /// Deletes everything Debris stored on this device: pending report
    /// queues, breadcrumb session logs (including this session's trail so
    /// far), upload status, and the install token. The opt-out preference
    /// survives. Anything recorded afterwards starts from a fresh install
    /// token and a fresh breadcrumb trail, so no report sent after the
    /// purge carries anything recorded before it.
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
        startTask(configuration: configuration)
    }

    /// `start(configuration:)` returning its launch work (session log +
    /// first drain), so tests can await it. Nil when nothing started.
    @discardableResult
    func startTask(configuration: DebrisConfiguration) -> Task<Void, Never>? {
        guard Self.isAppExtension() == false else {
            logger.notice(
                "DebrisReporter.start() is a no-op in app extensions — add Debris to the host app instead")
            return nil
        }
        guard DebrisConfiguration.isAllowedEndpoint(configuration.endpoint) else {
            logger.fault("""
                DebrisReporter not started: endpoint must be https (http only for localhost), \
                got \(configuration.endpoint.absoluteString, privacy: .public)
                """)
            return nil
        }
        let launch: Task<Void, Never>? = state.withLock { current in
            guard current == nil else { return nil }
            let base = environment.baseDirectory
            DebrisContainer.prepareDataDirectories(in: base)
            let diagnosticsStore = PendingStore<CrashReport>(directory: base.appending(component: "pending"))
            let metricsStore = PendingStore<MetricsReport>(
                directory: base.appending(component: "metrics-pending"))
            let statusStore = StatusStore(directory: base.appending(component: "status"))
            let coordinator = UploadCoordinator(
                diagnosticsUploader: BatchUploader<CrashReport>(
                    configuration: configuration, store: diagnosticsStore,
                    sessionConfiguration: environment.sessionConfiguration(),
                    optOut: optOut, sleep: environment.uploadSleep),
                metricsUploader: BatchUploader<MetricsReport>(
                    configuration: configuration, store: metricsStore,
                    sessionConfiguration: environment.sessionConfiguration(),
                    optOut: optOut, sleep: environment.uploadSleep),
                status: statusStore,
                interval: configuration.uploadInterval,
                metricsSpread: configuration.metricsUploadSpread,
                optOut: optOut
            )
            let breadcrumbs = BreadcrumbStore(directory: base.appending(component: "breadcrumbs"))
            let installToken = InstallTokenStore(
                directory: base.appending(component: "status"), randomRoll: environment.randomRoll)
            // One manager registering everything — late subscription to a
            // second instance would lose data.
            let manager = MetricManager()
            let consumer = DiagnosticReportConsumer(
                manager: manager,
                configuration: configuration,
                store: diagnosticsStore,
                statusStore: statusStore,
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

            return Task {
                // Start this session's log eagerly so a crumb-less session
                // yields an empty trail, not the one before it.
                await breadcrumbs.beginSession()
                // Reports generally arrive on the launch after the incident;
                // anything queued from previous launches uploads now if the
                // throttle interval has elapsed (first-ever run has no
                // persisted date and is always due).
                await coordinator.drainIfDue()
            }
        }
        guard let launch else {
            logger.warning("DebrisReporter.start() called more than once; ignoring")
            return nil
        }
        return launch
    }

    /// Records a breadcrumb, e.g. `addBreadcrumb("opened checkout")`.
    ///
    /// Crumbs are timestamped relative to session start, kept on disk (last
    /// 100 per session), and attached to any crash MetricKit later reports
    /// for that session. Do not put user content in messages — they are
    /// uploaded with crash reports. No-op before `start()`.
    public func addBreadcrumb(_ message: String) {
        breadcrumbTask(message)
    }

    /// `addBreadcrumb` returning its background write, so tests can await it.
    @discardableResult
    func breadcrumbTask(_ message: String) -> Task<Void, Never>? {
        guard isCollectionEnabled else { return nil }
        guard let breadcrumbs = state.withLock({ $0?.breadcrumbs }) else {
            logger.warning("addBreadcrumb(_:) called before start(); breadcrumb dropped")
            return nil
        }
        let recordedAt = Date()
        return Task { await breadcrumbs.add(message: message, at: recordedAt) }
    }

    /// Non-fatals recorded per session before further captures are dropped —
    /// a hot loop calling `capture` must not flood the queue (breadcrumbs set
    /// the 100-per-session precedent). Admission and trimming live in
    /// `NonFatalReport` where they are unit-tested.
    public static let maxNonFatalsPerSession = NonFatalReport.maxPerSession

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
        captureTask(message, key: key, context: context)
    }

    /// `capture` returning its background work, so tests can await it.
    @discardableResult
    func captureTask(
        _ message: String, key: String? = nil, context: [String: String]? = nil
    ) -> Task<Void, Never>? {
        guard isCollectionEnabled else { return nil }
        let started: Started? = state.withLock { current in
            guard var updated = current,
                  NonFatalReport.admits(
                      captured: updated.nonFatalsCaptured,
                      collectsNonFatals: updated.configuration.collects.contains(.nonFatals)
                  ) else { return nil }
            updated.nonFatalsCaptured += 1
            current = updated
            return updated
        }
        guard let started else {
            logger.warning("capture(_:key:) dropped: not started, non_fatals off, or session cap reached")
            return nil
        }
        // The stack must come from the caller's thread, synchronously.
        let tree = StackCapture.currentTree()
        let trimmed = NonFatalReport.trimmed(message: message, key: key, context: context)
        return Task {
            // Out-of-cohort installs record nothing (see the consumers).
            guard let identity = await started.installToken.readyIdentity(),
                  Sampling.admits(identity, sampleRate: started.configuration.sampleRate)
            else { return }
            var diagnostic = Diagnostic(
                kind: .nonFatal,
                nonFatalMessage: trimmed.message,
                nonFatalKey: trimmed.key,
                nonFatalContext: trimmed.context,
                callStackTree: tree
            )
            let trail = await started.breadcrumbs.currentSessionBreadcrumbs()
            diagnostic.breadcrumbs = trail.isEmpty ? nil : trail
            var report = NonFatalReport.report(
                diagnostic: diagnostic,
                isTestFlightApp: await started.statusStore.isTestFlightApp())
            report.installToken = identity.token
            report.sampleRate = Sampling.wireRate(started.configuration.sampleRate)
            do {
                try await started.diagnosticsStore.save(report)
            } catch {
                await started.statusStore.recordSaveFailure(
                    DebrisSaveFailure(what: "non-fatal", error: error))
            }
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
            lastUploadOutcome: await started.statusStore.lastUploadOutcome(),
            lastSaveFailure: await started.statusStore.lastSaveFailure()
        )
    }
}
#endif

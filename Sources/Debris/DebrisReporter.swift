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
    public var lastSuccessfulUpload: Date?

    public init(
        latestMetrics: MetricsReport? = nil,
        pendingDiagnostics: Int = 0,
        pendingMetrics: Int = 0,
        lastSuccessfulUpload: Date? = nil
    ) {
        self.latestMetrics = latestMetrics
        self.pendingDiagnostics = pendingDiagnostics
        self.pendingMetrics = pendingMetrics
        self.lastSuccessfulUpload = lastSuccessfulUpload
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
        var breadcrumbs: BreadcrumbStore
        var coordinator: UploadCoordinator
        var statusStore: StatusStore
        var diagnosticsStore: PendingStore<CrashReport>
        var metricsStore: PendingStore<MetricsReport>
        var foregroundObserver: ForegroundObserver
    }

    private let state = OSAllocatedUnfairLock<Started?>(initialState: nil)

    private init() {}

    /// Loads DebrisConfig.plist (downloaded from the Debris dashboard) from
    /// the main bundle and starts collecting.
    public func start() throws {
        start(configuration: try BootstrapConfig.load().configuration())
    }

    public func start(configuration: DebrisConfiguration) {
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
                interval: configuration.uploadInterval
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
                installToken: installToken
            )
            #if !os(visionOS)
            let metricsConsumer = MetricsConsumer(
                manager: manager,
                configuration: configuration,
                metricsStore: metricsStore,
                statusStore: statusStore,
                coordinator: coordinator,
                installToken: installToken
            )
            #endif
            let foregroundObserver = ForegroundObserver(coordinator: coordinator)
            #if !os(visionOS)
            current = Started(
                consumer: consumer,
                metricsConsumer: metricsConsumer,
                breadcrumbs: breadcrumbs,
                coordinator: coordinator,
                statusStore: statusStore,
                diagnosticsStore: diagnosticsStore,
                metricsStore: metricsStore,
                foregroundObserver: foregroundObserver
            )
            #else
            current = Started(
                consumer: consumer,
                breadcrumbs: breadcrumbs,
                coordinator: coordinator,
                statusStore: statusStore,
                diagnosticsStore: diagnosticsStore,
                metricsStore: metricsStore,
                foregroundObserver: foregroundObserver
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
        guard let breadcrumbs = state.withLock({ $0?.breadcrumbs }) else {
            logger.warning("addBreadcrumb(_:) called before start(); breadcrumb dropped")
            return
        }
        let recordedAt = Date()
        Task { await breadcrumbs.add(message: message, at: recordedAt) }
    }

    /// Local reporter status for debug UIs: the latest metric report, pending
    /// queue depths, and the last successful upload. Nil before `start()`.
    public func statusSnapshot() async -> DebrisStatusSnapshot? {
        guard let started = state.withLock({ $0 }) else { return nil }
        return DebrisStatusSnapshot(
            latestMetrics: await started.statusStore.latestMetrics(),
            pendingDiagnostics: await started.diagnosticsStore.count(),
            pendingMetrics: await started.metricsStore.count(),
            lastSuccessfulUpload: await started.statusStore.lastSuccessfulUploadDate()
        )
    }
}
#endif

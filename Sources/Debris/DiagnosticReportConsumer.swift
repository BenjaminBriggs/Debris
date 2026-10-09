#if canImport(MetricKit)
import DebrisModels
import Foundation
import MetricKit

/// Consumes `MetricManager.diagnosticReports` for the app's lifetime, mapping
/// each delivered report to the wire model and queueing it for upload.
///
/// The `MetricManager` is shared with `MetricsConsumer` (docs: one instance
/// registering everything) and kept alive by the for-await; the task itself is
/// retained in `DebrisReporter.Started`. Uploads ride the coordinator's
/// throttled drain — a mid-session hang report is queued and sent with the
/// next due drain rather than immediately.
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable) // MetricManager is unavailable in the tvOS SDK.
final class DiagnosticReportConsumer: Sendable {
    private let task: Task<Void, Never>

    init(
        manager: MetricManager,
        configuration: DebrisConfiguration,
        store: PendingStore<CrashReport>,
        coordinator: UploadCoordinator,
        breadcrumbs: BreadcrumbStore,
        installToken: InstallTokenStore,
        optOut: OptOutStore = OptOutStore()
    ) {
        task = Task {
            // Reports generally arrive on the launch after the incident, so
            // the trail that led up to a crash is the previous session's log.
            for await diagnosticReport in manager.diagnosticReports {
                // Checked per delivery, not once: opting out mid-session
                // stops persistence at the next event.
                guard optOut.isOptedOut == false else { continue }
                guard var report = DiagnosticMapper.report(
                    from: diagnosticReport, collects: configuration.collects) else { continue }
                // Sampling: out-of-cohort installs (roll ≥ sample_rate) queue
                // nothing at all. Stamped at queue time, so a report delivered
                // after a rotation keeps the epoch it belongs to.
                // Waits out an unreadable token file (before first unlock)
                // rather than stamping a throwaway token.
                guard let identity = await installToken.readyIdentity() else { continue }
                guard identity.roll < configuration.sampleRate else { continue }
                report.installToken = identity.token
                report.sampleRate = configuration.sampleRate < 1 ? configuration.sampleRate : nil
                let trail = await breadcrumbs.previousSessionBreadcrumbs()
                for annotated in DiagnosticMapper.attach(trail, to: [report]) {
                    try? await store.save(annotated)
                }
                await coordinator.drainIfDue()
            }
        }
    }
}
#endif

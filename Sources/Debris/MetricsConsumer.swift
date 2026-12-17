#if canImport(MetricKit)
import DebrisModels
import Foundation
import MetricKit

/// Consumes `MetricManager.metricReports` for the app's lifetime, mapping each
/// daily delivery to the wire model, queueing it for upload, and keeping the
/// latest report available for the debug UI.
///
/// Shares the one `MetricManager` with `DiagnosticReportConsumer` (docs: one
/// instance registering everything; late subscription loses data); the
/// for-await task is retained in `DebrisReporter.Started`.
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable) // MetricManager is unavailable in the tvOS SDK.
// `metricReports` is visionOS-unavailable in the SDK even though
// `MetricManager` isn't; DebrisReporter wraps metrics wiring in #if !os(visionOS).
@available(visionOS, unavailable)
final class MetricsConsumer: Sendable {
    private let task: Task<Void, Never>

    init(
        manager: MetricManager,
        configuration: DebrisConfiguration,
        metricsStore: PendingStore<MetricsReport>,
        statusStore: StatusStore,
        coordinator: UploadCoordinator,
        installToken: InstallTokenStore,
        optOut: OptOutStore = OptOutStore()
    ) {
        task = Task {
            for await report in manager.metricReports {
                // Checked per delivery: opting out stops persistence (the
                // debug-UI snapshot included) at the next event.
                guard optOut.isOptedOut == false else { continue }
                guard var wire = MetricsMapper.report(
                    from: report, collects: configuration.metricsCollects) else { continue }
                if let isTestFlightApp = wire.isTestFlightApp {
                    await statusStore.recordTestFlightFlag(isTestFlightApp)
                }
                // Out-of-cohort installs queue nothing (see the diagnostics
                // consumer); the debug UI still sees the latest report.
                // Waits out an unreadable token file (before first unlock)
                // rather than stamping a throwaway token.
                guard let identity = await installToken.readyIdentity() else { continue }
                await statusStore.saveLatestMetrics(wire)
                let sampleRate = configuration.effectiveMetricsSampleRate
                guard Sampling.admits(identity, sampleRate: sampleRate) else { continue }
                wire.installToken = identity.token
                wire.sampleRate = Sampling.wireRate(sampleRate)
                do {
                    try await metricsStore.save(wire)
                } catch {
                    await statusStore.recordSaveFailure(
                        DebrisSaveFailure(what: "metric report", error: error))
                }
                await coordinator.drainIfDue()
            }
        }
    }
}
#endif

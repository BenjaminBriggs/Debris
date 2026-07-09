#if canImport(MetricKit) && os(iOS)
import DebrisModels
import Foundation
import MetricKit
import os

/// Public entry point. Call once, early in app launch:
///
///     try DebrisReporter.shared.start()          // reads DebrisConfig.plist
///
/// or, for manual setups and tests:
///
///     DebrisReporter.shared.start(configuration: ...)
public final class DebrisReporter: Sendable {
    public static let shared = DebrisReporter()

    private let logger = Logger(subsystem: "com.debris.reporter", category: "DebrisReporter")
    // MXMetricManager holds subscribers weakly; if this reference is dropped,
    // diagnostics are silently lost. Retained here for the app's lifetime.
    private let state = OSAllocatedUnfairLock<MetricKitSubscriber?>(initialState: nil)

    private init() {}

    /// Loads DebrisConfig.plist (downloaded from the Debris dashboard) from
    /// the main bundle and starts collecting.
    public func start() throws {
        start(configuration: try BootstrapConfig.load().configuration())
    }

    public func start(configuration: DebrisConfiguration) {
        let started: Bool = state.withLock { subscriber in
            guard subscriber == nil else { return false }
            let store = PendingReportStore()
            let uploader = ReportUploader(configuration: configuration, store: store)
            let new = MetricKitSubscriber(
                configuration: configuration,
                store: store,
                uploader: uploader
            )
            MXMetricManager.shared.add(new)
            subscriber = new

            // Diagnostics generally arrive on the launch after the incident;
            // anything already queued from previous launches uploads now.
            Task { await uploader.flush() }
            return true
        }
        if started == false {
            logger.warning("DebrisReporter.start() called more than once; ignoring")
        }
    }
}
#endif

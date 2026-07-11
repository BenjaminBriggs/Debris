import Foundation

/// One app-recorded event preceding a diagnostic, e.g. "opened checkout".
///
/// Recorded via `DebrisReporter.addBreadcrumb(_:)` and attached best-effort to
/// crash diagnostics from the session believed to have crashed (MetricKit
/// delivers diagnostics on the launch after the incident, so the trail comes
/// from the previous session's on-disk log).
///
/// Privacy: times are offsets from session start, never wall-clock, keeping
/// reports day-coarse. Messages are authored by the integrating app — apps
/// must not put user content in them.
public struct Breadcrumb: Codable, Sendable, Equatable {
    /// Seconds between the recording session's start and this breadcrumb.
    public var sessionOffsetSeconds: Double
    public var message: String

    public init(sessionOffsetSeconds: Double, message: String) {
        self.sessionOffsetSeconds = sessionOffsetSeconds
        self.message = message
    }
}

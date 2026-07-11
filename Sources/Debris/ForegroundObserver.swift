import Foundation

#if canImport(UIKit) && !os(macOS)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Triggers a throttled drain when the app returns to the foreground —
/// MetricKit deliveries and offline periods both leave reports queued between
/// launches, and foregrounding is the natural moment to retry.
///
/// Registration only; the notification-center block hops straight into a Task,
/// so no main-actor work happens beyond delivery of the notification itself.
final class ForegroundObserver: Sendable {
    // The token is only written in init and removed in deinit.
    private nonisolated(unsafe) let token: (any NSObjectProtocol)?

    init(coordinator: UploadCoordinator) {
        #if canImport(UIKit) && !os(macOS)
        token = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task { await coordinator.drainIfDue() }
        }
        #elseif canImport(AppKit)
        token = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task { await coordinator.drainIfDue() }
        }
        #else
        token = nil
        #endif
    }

    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

import DebrisModels
import Foundation
import Testing
#if canImport(UIKit) && !os(macOS)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@testable import Debris

/// URLProtocol stub for the coordinator suite: canned status codes, records
/// request URLs. Separate class from `URLProtocolStub` because static stub
/// state is process-global and `.serialized` only serializes within one
/// suite — sharing state across suites would interleave.
final class CoordinatorURLProtocolStub: URLProtocol {
    nonisolated(unsafe) private static var responseCodes: [Int] = []
    nonisolated(unsafe) private(set) static var receivedURLs: [URL] = []
    /// When set, the next request to start loading blocks until
    /// `openGate()` — lets a test hold a drain suspended mid-flush.
    nonisolated(unsafe) private static var gate: DispatchSemaphore?
    private static let lock = NSLock()

    static func reset(responseCodes: [Int], gateFirstRequest: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        self.responseCodes = responseCodes
        receivedURLs = []
        gate = gateFirstRequest ? DispatchSemaphore(value: 0) : nil
    }

    static func openGate() {
        lock.lock()
        defer { lock.unlock() }
        gate?.signal()
    }

    /// The gate applies to the first request only; `signal()`-before-`wait()`
    /// is safe (the semaphore just holds the credit).
    private static func firstRequestGate() -> DispatchSemaphore? {
        lock.lock()
        defer { lock.unlock() }
        return receivedURLs.count == 1 ? gate : nil
    }

    static func receivedURLCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return receivedURLs.count
    }

    private static func nextCode() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return responseCodes.isEmpty ? 500 : responseCodes.removeFirst()
    }

    private static func record(url: URL?) {
        lock.lock()
        defer { lock.unlock() }
        if let url {
            receivedURLs.append(url)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.record(url: request.url)
        Self.firstRequestGate()?.wait()
        let code = Self.nextCode()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: code,
            httpVersion: nil,
            // A near-zero Retry-After keeps retry-exhausting tests fast
            // (BatchUploader honors it over the exponential backoff).
            headerFields: (429...599).contains(code) ? ["Retry-After": "0.01"] : nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (200...299).contains(code) ? ackBody() : Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// Stub state is process-global to this suite, so its tests must not interleave.
@Suite(.serialized) struct UploadCoordinatorTests {
    private struct Harness {
        var coordinator: UploadCoordinator
        var diagnosticsStore: PendingStore<CrashReport>
        var metricsStore: PendingStore<MetricsReport>
        var status: StatusStore
        var directory: URL

        func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Rebuilding with the same directory simulates an app relaunch: fresh
    /// actors, same persisted state.
    private func makeHarness(
        interval: TimeInterval = 3600,
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_752_000_000) },
        directory: URL? = nil
    ) -> Harness {
        let directory = directory ?? FileManager.default.temporaryDirectory
            .appending(component: "debris-coordinator-tests-\(UUID().uuidString)")

        let configuration = DebrisConfiguration(
            endpoint: URL(string: "https://crash.example.com/api/v1/reports")!,
            apiKey: "dbr_test",
            uploadInterval: interval
        )
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [CoordinatorURLProtocolStub.self]

        let diagnosticsStore = PendingStore<CrashReport>(
            directory: directory.appending(component: "pending"))
        let metricsStore = PendingStore<MetricsReport>(
            directory: directory.appending(component: "metrics-pending"))
        let status = StatusStore(directory: directory.appending(component: "status"))
        let coordinator = UploadCoordinator(
            diagnosticsUploader: BatchUploader<CrashReport>(
                configuration: configuration,
                store: diagnosticsStore,
                sessionConfiguration: sessionConfiguration
            ),
            metricsUploader: BatchUploader<MetricsReport>(
                configuration: configuration,
                store: metricsStore,
                sessionConfiguration: sessionConfiguration
            ),
            status: status,
            interval: interval,
            now: now
        )
        return Harness(
            coordinator: coordinator,
            diagnosticsStore: diagnosticsStore,
            metricsStore: metricsStore,
            status: status,
            directory: directory
        )
    }

    private func seedDiagnostic(_ store: PendingStore<CrashReport>) async throws {
        try await store.save(
            CrashReport(
                appBundleID: "com.example.demo",
                appVersion: "1.2.0",
                buildNumber: "42",
                osVersion: "27.0",
                deviceModel: "iPhone15,3",
                windowStart: Date(timeIntervalSince1970: 1_752_000_000),
                windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
                diagnostics: [
                    Diagnostic(
                        kind: .crash,
                        signal: 11,
                        callStackTree: CallStackTree(
                            callStackPerThread: true, threads: [], binaryInfo: [:]
                        )
                    )
                ]
            )
        )
    }

    private func seedMetrics(_ store: PendingStore<MetricsReport>) async throws {
        try await store.save(
            MetricsReport(
                windowStart: Date(timeIntervalSince1970: 1_752_000_000),
                windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
                appBundleID: "com.example.demo",
                metrics: MetricsPayload(
                    hangTime: HistogramPayload(buckets: [
                        HistogramPayload.Bucket(lower: 0, upper: 1, count: 3)
                    ])
                )
            )
        )
    }

    @Test func firstEverRunDrainsImmediately() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202, 202])

        try await seedDiagnostic(harness.diagnosticsStore)
        try await seedMetrics(harness.metricsStore)
        await harness.coordinator.drainIfDue()

        #expect(CoordinatorURLProtocolStub.receivedURLs.count == 2)
        #expect(await harness.diagnosticsStore.count() == 0)
        #expect(await harness.metricsStore.count() == 0)
        #expect(await harness.status.lastSuccessfulUploadDate() != nil)
    }

    @Test func withinIntervalSendsNothing() async throws {
        let start = Date(timeIntervalSince1970: 1_752_000_000)
        let harness = makeHarness(interval: 3600, now: { start })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])

        // 30 minutes ago — not yet due.
        await harness.status.recordDrainOutcome(
            DebrisUploadOutcome(category: .accepted, date: start.addingTimeInterval(-1800)),
            advancingClock: true)
        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()

        #expect(CoordinatorURLProtocolStub.receivedURLs.isEmpty)
        #expect(await harness.diagnosticsStore.count() == 1)
    }

    @Test func pastIntervalDrains() async throws {
        let start = Date(timeIntervalSince1970: 1_752_000_000)
        let harness = makeHarness(interval: 3600, now: { start })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])

        await harness.status.recordDrainOutcome(
            DebrisUploadOutcome(category: .accepted, date: start.addingTimeInterval(-3601)),
            advancingClock: true)
        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()

        #expect(CoordinatorURLProtocolStub.receivedURLs.count == 1)
        #expect(await harness.diagnosticsStore.count() == 0)
        #expect(await harness.status.lastSuccessfulUploadDate() == start)
    }

    @Test func transientFailureLeavesClockUnsetAndFilesPending() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        // Diagnostics fail all attempts; metrics succeed.
        CoordinatorURLProtocolStub.reset(responseCodes: [500, 500, 500, 202])

        try await seedDiagnostic(harness.diagnosticsStore)
        try await seedMetrics(harness.metricsStore)
        await harness.coordinator.drainIfDue()

        #expect(await harness.diagnosticsStore.count() == 1)
        #expect(await harness.metricsStore.count() == 0)
        // A transient failure anywhere never advances the clock.
        #expect(await harness.status.lastSuccessfulUploadDate() == nil)
        #expect(await harness.status.lastDrainDate() == nil)
        // And the recorded outcome names the failure.
        #expect(await harness.status.lastUploadOutcome() == DebrisUploadOutcome(
            category: .transientFailure, statusCode: 500,
            date: Date(timeIntervalSince1970: 1_752_000_000)))
    }

    @Test func successPersistsClockAcrossRecreation() async throws {
        let start = Date(timeIntervalSince1970: 1_752_000_000)
        let harness = makeHarness(interval: 3600, now: { start })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])

        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()
        #expect(await harness.status.lastSuccessfulUploadDate() == start)

        // Relaunch 10 minutes later: same directory, fresh actors — still
        // within the interval, so nothing is sent.
        let relaunched = makeHarness(
            interval: 3600,
            now: { start.addingTimeInterval(600) },
            directory: harness.directory
        )
        CoordinatorURLProtocolStub.reset(responseCodes: [202])
        try await seedDiagnostic(relaunched.diagnosticsStore)
        await relaunched.coordinator.drainIfDue()

        #expect(CoordinatorURLProtocolStub.receivedURLs.isEmpty)
        #expect(await relaunched.diagnosticsStore.count() == 1)
    }

    /// A last drain recorded while the clock ran ahead would otherwise make
    /// nothing due until the clock caught up.
    @Test func lastDrainInTheFutureIsDue() async throws {
        let start = Date(timeIntervalSince1970: 1_752_000_000)
        let harness = makeHarness(interval: 3600, now: { start })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])

        await harness.status.recordDrainOutcome(
            DebrisUploadOutcome(category: .accepted, date: start.addingTimeInterval(30 * 86_400)),
            advancingClock: true)
        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()

        #expect(CoordinatorURLProtocolStub.receivedURLs.count == 1)
        #expect(await harness.status.lastDrainDate() == start)
    }

    @Test func zeroIntervalAlwaysDrains() async throws {
        let start = Date(timeIntervalSince1970: 1_752_000_000)
        let harness = makeHarness(interval: 0, now: { start })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202, 202])

        await harness.status.recordDrainOutcome(
            DebrisUploadOutcome(category: .accepted, date: start),
            advancingClock: true)  // just uploaded
        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLs.count == 1)

        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLs.count == 2)
    }

    @Test func emptyQueueDrainDoesNotAdvanceClock() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])

        await harness.coordinator.drainIfDue()

        #expect(CoordinatorURLProtocolStub.receivedURLs.isEmpty)
        // The clock stays untouched so the next real payload isn't delayed.
        #expect(await harness.status.lastSuccessfulUploadDate() == nil)
    }

    @Test func drainsDiagnosticsThenMetrics() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202, 202])

        try await seedMetrics(harness.metricsStore)
        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()

        #expect(CoordinatorURLProtocolStub.receivedURLs.map(\.absoluteString) == [
            "https://crash.example.com/api/v1/reports",
            "https://crash.example.com/api/v1/metrics",
        ])
    }

    /// Cold-launch race: `start()`'s drain and the foreground observer's
    /// drain fire nearly simultaneously. The riding caller must be a no-op —
    /// before the `isDraining` guard it slipped past BatchUploader's
    /// `isFlushing` guard on diagnostics (`.nothingPending`), flushed metrics
    /// itself (202), and recorded success — advancing the throttle clock
    /// while the first caller's diagnostics flush was still failing
    /// transiently, delaying the crash report's retry by a full interval.
    @Test func concurrentDrainNeverAdvancesClockDuringTransientFailure() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        // Diagnostics fail all three attempts (the first held open by the
        // gate); the metrics flush that follows succeeds.
        CoordinatorURLProtocolStub.reset(
            responseCodes: [500, 500, 500, 202], gateFirstRequest: true
        )

        try await seedDiagnostic(harness.diagnosticsStore)
        try await seedMetrics(harness.metricsStore)

        let firstDrain = Task { await harness.coordinator.drainIfDue() }
        // Wait until the first drain is suspended inside its diagnostics POST.
        let deadline = Date().addingTimeInterval(10)
        while CoordinatorURLProtocolStub.receivedURLCount() == 0 {
            try #require(Date() < deadline, "first drain never issued a request")
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // The concurrent trigger: must not flush anything or touch the clock.
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)
        #expect(await harness.status.lastSuccessfulUploadDate() == nil)

        CoordinatorURLProtocolStub.openGate()
        await firstDrain.value

        // Same outcome as the single-caller transient-failure case: the
        // diagnostic stays pending and the clock never advanced, so the next
        // foreground retries immediately.
        #expect(await harness.diagnosticsStore.count() == 1)
        #expect(await harness.metricsStore.count() == 0)
        #expect(await harness.status.lastSuccessfulUploadDate() == nil)
    }

    @Test func metricsPermanentRejectionDeletesPendingFile() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [422])

        try await seedMetrics(harness.metricsStore)
        await harness.coordinator.drainIfDue()

        #expect(await harness.metricsStore.count() == 0)
        // Permanent rejection counts as "sent" — retrying can't help, so the
        // throttle clock advances…
        #expect(await harness.status.lastDrainDate() != nil)
        // …but it is never reported as a successful upload (the fix-first
        // bug: a broken config used to refresh "last successful upload").
        #expect(await harness.status.lastSuccessfulUploadDate() == nil)
        #expect(await harness.status.lastUploadOutcome() == DebrisUploadOutcome(
            category: .rejected, statusCode: 422,
            date: Date(timeIntervalSince1970: 1_752_000_000)))
    }

    /// The misconfigured-adoption scenario end to end: a 401 (bad api_key)
    /// keeps the report queued for a fixed config and surfaces as a
    /// rejection, not a success.
    @Test func rejectedDrainRecordsRejectionOutcome() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [401, 202])

        try await seedDiagnostic(harness.diagnosticsStore)
        try await seedMetrics(harness.metricsStore)
        await harness.coordinator.drainIfDue()

        #expect(await harness.diagnosticsStore.count() == 1)
        #expect(await harness.metricsStore.count() == 0)
        // The metrics batch was accepted, but a rejection anywhere in the
        // drain is the headline: reports were silently discarded.
        #expect(await harness.status.lastUploadOutcome() == DebrisUploadOutcome(
            category: .rejected, statusCode: 401,
            date: Date(timeIntervalSince1970: 1_752_000_000)))
        #expect(await harness.status.lastSuccessfulUploadDate() == nil)
        // A refusal advances the clock: retrying before the interval can't
        // fix a configuration problem.
        #expect(await harness.status.lastDrainDate() != nil)
    }

    @Test func acceptedDrainRecordsAcceptedOutcome() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])

        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()

        #expect(await harness.status.lastUploadOutcome() == DebrisUploadOutcome(
            category: .accepted, statusCode: nil,
            date: Date(timeIntervalSince1970: 1_752_000_000)))
        #expect(await harness.status.lastSuccessfulUploadDate() != nil)
    }

    /// Returning to the foreground triggers a (throttled) drain.
    @Test func foregroundingTriggersADrain() async throws {
        let harness = makeHarness(interval: 0)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])
        try await seedDiagnostic(harness.diagnosticsStore)

        let observer = ForegroundObserver(coordinator: harness.coordinator)
        #if canImport(UIKit) && !os(macOS)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #elseif canImport(AppKit)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #endif

        let deadline = Date().addingTimeInterval(10)
        while await harness.diagnosticsStore.count() > 0 {
            try #require(Date() < deadline, "foregrounding never drained the queue")
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)
        withExtendedLifetime(observer) {}
    }

    @Test func emptyDrainRecordsNoOutcome() async throws {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [])

        await harness.coordinator.drainIfDue()

        #expect(await harness.status.lastUploadOutcome() == nil)
    }
}

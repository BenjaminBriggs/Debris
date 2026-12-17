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
    /// The Retry-After sent with 429–599 responses.
    nonisolated(unsafe) private static var retryAfter = "0.01"
    private static let lock = NSLock()

    static func reset(
        responseCodes: [Int], gateFirstRequest: Bool = false, retryAfter: String = "0.01",
        foreignErrorBody: Data? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        self.responseCodes = responseCodes
        self.foreignErrorBody = foreignErrorBody
        self.retryAfter = retryAfter
        receivedURLs = []
        gate = gateFirstRequest ? DispatchSemaphore(value: 0) : nil
    }

    private static func currentRetryAfter() -> String {
        lock.lock()
        defer { lock.unlock() }
        return retryAfter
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

    /// When set, errors carry this instead of the server's error body.
    nonisolated(unsafe) private static var foreignErrorBody: Data?

    private static func body(for code: Int) -> Data {
        lock.lock()
        defer { lock.unlock() }
        return (200...299).contains(code) ? ackBody() : foreignErrorBody ?? refusalBody()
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
            headerFields: (429...599).contains(code) ? ["Retry-After": Self.currentRetryAfter()] : nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body(for: code))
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
        directory: URL? = nil,
        jitter: @escaping @Sendable () -> Double = { 1 },
        metricsSpread: TimeInterval = 0,
        spreadRoll: @escaping @Sendable () -> Double = { 0.5 }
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
            metricsSpread: metricsSpread,
            now: now,
            jitter: jitter,
            spreadRoll: spreadRoll
        )
        return Harness(
            coordinator: coordinator,
            diagnosticsStore: diagnosticsStore,
            metricsStore: metricsStore,
            status: status,
            directory: directory
        )
    }

    private func seedDiagnostic(
        _ store: PendingStore<CrashReport>, token: UUID? = nil
    ) async throws {
        try await store.save(
            CrashReport(
                installToken: token,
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

    private func seedMetrics(
        _ store: PendingStore<MetricsReport>, token: UUID? = nil
    ) async throws {
        try await store.save(
            MetricsReport(
                installToken: token,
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
        // diagnostic stays pending and the clock never advanced; the next
        // automatic drain waits out the backoff instead.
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

    // MARK: - One epoch per drain

    /// Both epochs used to upload milliseconds apart from one address, so
    /// timing alone linked a token to its successor.
    @Test func aDrainSendsOneTokenEpoch() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_752_000_000))
        let harness = makeHarness(interval: 3600, now: { clock.now })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202, 202, 202, 202])

        let old = UUID(), new = UUID()
        try await seedDiagnostic(harness.diagnosticsStore, token: old)
        try await Task.sleep(nanoseconds: 5_000_000)  // queue order is by save time
        try await seedDiagnostic(harness.diagnosticsStore, token: new)
        try await seedMetrics(harness.metricsStore, token: old)
        try await seedMetrics(harness.metricsStore, token: new)

        await harness.coordinator.drainIfDue()
        // The old epoch only: one diagnostics and one metrics request.
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 2)
        let diagnostics = await harness.diagnosticsStore.pendingEntries()
        let metrics = await harness.metricsStore.pendingEntries()
        #expect(diagnostics.map(\.report.installToken) == [new])
        #expect(metrics.map(\.report.installToken) == [new])

        // The new epoch waits out the interval like any other drain.
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 2)
        clock.advance(by: 3601)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 4)
        #expect(await harness.diagnosticsStore.count() == 0)
        #expect(await harness.metricsStore.count() == 0)
    }

    /// A crash a proxy won't pass stays queued after its token rotates. It
    /// must not hold back the next token's metrics for good.
    @Test func aReportAProxyRefusesDoesNotHoldBackTheNextEpoch() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_752_000_000))
        let harness = makeHarness(interval: 3600, now: { clock.now })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(
            responseCodes: [413, 202, 413], foreignErrorBody: Data("<html>".utf8))
        let old = UUID(), new = UUID()
        try await seedDiagnostic(harness.diagnosticsStore, token: old)
        try await seedMetrics(harness.metricsStore, token: new)

        // Refused by the proxy: kept, and recorded as a rejection.
        await harness.coordinator.drainIfDue()
        #expect(await harness.diagnosticsStore.count() == 1)
        #expect(await harness.metricsStore.count() == 1)
        #expect(await harness.status.lastUploadOutcome()?.category == .rejected)

        // The next drain takes the new token's metrics, and only those.
        clock.advance(by: 3601)
        await harness.coordinator.drainIfDue()
        #expect(await harness.metricsStore.count() == 0)
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 2)

        // Then the crash gets another try.
        clock.advance(by: 3601)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 3)
        #expect(await harness.diagnosticsStore.count() == 1)
    }

    // MARK: - Spread metrics

    private static let reports = "https://crash.example.com/api/v1/reports"
    private static let metrics = "https://crash.example.com/api/v1/metrics"

    /// A push notification opens an app everywhere in the same minute: its
    /// crashes may arrive together, its daily metrics needn't.
    @Test func metricsWaitTheirRandomTimeAndDiagnosticsDoNot() async throws {
        let start = Date(timeIntervalSince1970: 1_752_000_000)
        let clock = TestClock(start)
        let harness = makeHarness(interval: 86_400, now: { clock.now }, metricsSpread: 300)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202, 202, 202])
        let token = UUID()
        try await seedDiagnostic(harness.diagnosticsStore, token: token)
        try await seedMetrics(harness.metricsStore, token: token)

        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLs.map(\.absoluteString) == [Self.reports])
        #expect(await harness.metricsStore.count() == 1)
        #expect(await harness.status.deferredMetrics()
            == .init(drainDate: start, sendAfter: start.addingTimeInterval(150), token: token))

        // Not yet, and the next trigger doesn't roll again.
        clock.advance(by: 149)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)

        // Then they go, though the interval is a day and the diagnostics
        // have just used it. The relaunch stands in for a user who closed
        // the app before its metrics' turn came.
        clock.advance(by: 2)
        let relaunched = makeHarness(
            interval: 86_400, now: { clock.now }, directory: harness.directory,
            metricsSpread: 300)
        await relaunched.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLs.map(\.absoluteString)
            == [Self.reports, Self.metrics])
        #expect(await relaunched.metricsStore.count() == 0)
        #expect(await relaunched.status.deferredMetrics() == nil)
        // The clock counts from the drain they were part of.
        #expect(await relaunched.status.lastDrainDate() == start)
    }

    /// The app was closed before its metrics' turn. The next day's launch
    /// sends them, and a crash delivered a moment later still goes then.
    @Test func yesterdaysMetricsDoNotUseUpTodaysDrain() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_752_000_000))
        let harness = makeHarness(interval: 86_400, now: { clock.now }, metricsSpread: 300)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202, 202])
        let token = UUID()
        try await seedMetrics(harness.metricsStore, token: token)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 0)

        clock.advance(by: 86_400)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLs.map(\.absoluteString) == [Self.metrics])

        try await seedDiagnostic(harness.diagnosticsStore, token: token)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLs.map(\.absoluteString)
            == [Self.metrics, Self.reports])
    }

    /// Only the metrics endpoint is failing, and the token has rotated: the
    /// new token's crash takes the next drain.
    @Test func metricsThatKeepFailingDoNotHoldBackCrashes() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_752_000_000))
        let harness = makeHarness(interval: 0, now: { clock.now }, metricsSpread: 300)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [503, 202], retryAfter: "240")
        try await seedMetrics(harness.metricsStore, token: UUID())
        await harness.coordinator.drainIfDue()
        clock.advance(by: 151)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)

        try await seedDiagnostic(harness.diagnosticsStore, token: UUID())
        clock.advance(by: 241)
        await harness.coordinator.drainIfDue()
        #expect(await harness.diagnosticsStore.count() == 0)
        #expect(await harness.metricsStore.count() == 1)
    }

    /// Both MetricKit streams deliver at launch: a crash saved while the
    /// drain is putting the metrics off goes in that drain.
    @Test func aCrashSavedWhileMetricsArePutOffGoesAtOnce() async throws {
        let token = UUID()
        let harness = makeHarness(interval: 86_400, metricsSpread: 300)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202, 202], gateFirstRequest: true)
        try await seedDiagnostic(harness.diagnosticsStore, token: token)
        try await seedMetrics(harness.metricsStore, token: token)
        let drain = Task { await harness.coordinator.drainIfDue() }
        let deadline = Date().addingTimeInterval(10)
        while CoordinatorURLProtocolStub.receivedURLCount() == 0 {
            try #require(Date() < deadline, "the drain never issued a request")
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await seedDiagnostic(harness.diagnosticsStore, token: token)
        await harness.coordinator.drainIfDue()
        CoordinatorURLProtocolStub.openGate()
        await drain.value
        #expect(await harness.diagnosticsStore.count() == 0)
        #expect(await harness.metricsStore.count() == 1)
    }

    /// With nowhere to note the wait, every drain would pick a new one.
    @Test func metricsGoAtOnceWhenTheWaitCannotBeSaved() async throws {
        let harness = makeHarness(metricsSpread: 300)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])
        try await seedMetrics(harness.metricsStore, token: UUID())
        // A file where the status directory should be.
        try Data().write(to: harness.directory.appending(component: "status"))
        await harness.coordinator.drainIfDue()
        #expect(await harness.metricsStore.count() == 0)
    }

    /// The running app sends them itself when the wait is over.
    @Test func aRunningAppSendsItsMetricsWithoutAnotherTrigger() async throws {
        let harness = makeHarness(
            interval: 86_400, now: { Date() }, metricsSpread: 300, spreadRoll: { 0 })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])
        try await seedMetrics(harness.metricsStore, token: UUID())

        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 0)
        let deadline = Date().addingTimeInterval(10)
        while await harness.metricsStore.count() > 0 {
            try #require(Date() < deadline, "the metrics never went")
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(CoordinatorURLProtocolStub.receivedURLs.map(\.absoluteString) == [Self.metrics])
    }

    /// The one-epoch rule holds across the wait: until the old token's
    /// metrics have gone, nothing carrying its successor does.
    @Test func waitingMetricsKeepDrainsOnTheirEpoch() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_752_000_000))
        let harness = makeHarness(interval: 0, now: { clock.now }, metricsSpread: 300)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202, 202, 202, 202])
        let old = UUID(), new = UUID()
        try await seedDiagnostic(harness.diagnosticsStore, token: old)
        try await seedMetrics(harness.metricsStore, token: old)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)

        try await seedDiagnostic(harness.diagnosticsStore, token: new)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)

        clock.advance(by: 151)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLs.map(\.absoluteString)
            == [Self.reports, Self.metrics])
        #expect(await harness.diagnosticsStore.count() == 1)

        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 3)
        #expect(await harness.diagnosticsStore.count() == 0)
    }

    /// A full server gets them after the backoff, not a day later, and
    /// spread out again.
    @Test func metricsThatFailAreDueAgainAfterTheBackoff() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_752_000_000))
        let harness = makeHarness(interval: 86_400, now: { clock.now }, metricsSpread: 300)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [503, 202], retryAfter: "240")
        try await seedMetrics(harness.metricsStore, token: UUID())
        await harness.coordinator.drainIfDue()
        clock.advance(by: 151)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)
        #expect(await harness.metricsStore.count() == 1)

        clock.advance(by: 200)
        await harness.coordinator.drainIfDue()
        #expect(await harness.status.deferredMetrics() == nil)

        clock.advance(by: 41)
        await harness.coordinator.drainIfDue()
        #expect(await harness.status.deferredMetrics() != nil)
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)
        clock.advance(by: 151)
        await harness.coordinator.drainIfDue()
        #expect(await harness.metricsStore.count() == 0)
        #expect(await harness.status.deferredMetrics() == nil)
    }

    /// A clock set back leaves a date that may be years off.
    @Test func aWaitLongerThanTheSpreadIsIgnored() async throws {
        let start = Date(timeIntervalSince1970: 1_752_000_000)
        let harness = makeHarness(interval: 86_400, now: { start }, metricsSpread: 300)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])
        let token = UUID()
        try await seedMetrics(harness.metricsStore, token: token)
        await harness.status.setDeferredMetrics(
            .init(drainDate: start, sendAfter: start.addingTimeInterval(86_400), token: token))
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)
    }

    /// Metrics purged while they waited must not hold anything else back.
    @Test func aWaitForMetricsThatAreGoneEnds() async throws {
        let start = Date(timeIntervalSince1970: 1_752_000_000)
        let harness = makeHarness(interval: 0, now: { start }, metricsSpread: 300)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])
        await harness.status.setDeferredMetrics(
            .init(drainDate: start, sendAfter: start.addingTimeInterval(100), token: UUID()))
        try await seedDiagnostic(harness.diagnosticsStore, token: UUID())
        await harness.coordinator.drainIfDue()
        #expect(await harness.diagnosticsStore.count() == 0)
        #expect(await harness.status.deferredMetrics() == nil)
    }

    // MARK: - Redrain

    /// A crash saved while a drain ran used to wait a whole interval
    /// (24 hours by default): the second trigger was dropped.
    @Test func aReportSavedDuringADrainGoesInTheSameDrain() async throws {
        let harness = makeHarness(interval: 86_400)
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202, 202], gateFirstRequest: true)

        let token = UUID()
        try await seedDiagnostic(harness.diagnosticsStore, token: token)
        let drain = Task { await harness.coordinator.drainIfDue() }
        let deadline = Date().addingTimeInterval(10)
        while CoordinatorURLProtocolStub.receivedURLCount() == 0 {
            try #require(Date() < deadline, "the drain never issued a request")
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // A fresh crash arrives mid-drain and asks for a drain of its own.
        try await seedDiagnostic(harness.diagnosticsStore, token: token)
        await harness.coordinator.drainNow()
        CoordinatorURLProtocolStub.openGate()
        await drain.value

        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 2)
        #expect(await harness.diagnosticsStore.count() == 0)
    }

    // MARK: - Backoff

    @Test func backoffDoublesFromAMinuteAndCapsAtADay() async {
        let harness = makeHarness()
        defer { harness.cleanUp() }
        let coordinator = harness.coordinator
        #expect(await coordinator.backoff(failures: 1, retryAfter: nil) == 60)
        #expect(await coordinator.backoff(failures: 2, retryAfter: nil) == 120)
        #expect(await coordinator.backoff(failures: 5, retryAfter: nil) == 960)
        #expect(await coordinator.backoff(failures: 40, retryAfter: nil) == 86_400)
        // The server's Retry-After wins when it is longer, within the cap.
        #expect(await coordinator.backoff(failures: 1, retryAfter: 3_600) == 3_600)
        #expect(await coordinator.backoff(failures: 1, retryAfter: 900_000) == 86_400)
    }

    /// A transient failure used to leave nothing behind, so every foreground
    /// resent the whole queue into the outage.
    @Test func transientFailureBacksOffAutomaticDrains() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_752_000_000))
        let harness = makeHarness(interval: 0, now: { clock.now })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [503, 503, 503, 503, 503, 503, 202])

        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 3)
        #expect(await harness.status.notBeforeDate() == clock.now.addingTimeInterval(60))

        // Inside the backoff: nothing is sent, even with a zero interval.
        clock.advance(by: 59)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 3)

        // The second failure in a row doubles it.
        clock.advance(by: 2)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 6)
        #expect(await harness.status.consecutiveTransientFailures() == 2)
        #expect(await harness.status.notBeforeDate() == clock.now.addingTimeInterval(120))

        // Success clears the backoff.
        clock.advance(by: 121)
        await harness.coordinator.drainIfDue()
        #expect(await harness.diagnosticsStore.count() == 0)
        #expect(await harness.status.notBeforeDate() == nil)
        #expect(await harness.status.consecutiveTransientFailures() == 0)
    }

    /// The quota 429 asks clients to come back at midnight UTC. Retry-After
    /// used to be capped at 30 s and forgotten; now one request learns it
    /// and the drain persists it.
    @Test func longRetryAfterEndsTheDrainAndIsPersisted() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: 1_752_000_000))
        let harness = makeHarness(interval: 0, now: { clock.now })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [429, 202], retryAfter: "7200")

        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1, "no in-request retries")
        #expect(await harness.status.notBeforeDate() == clock.now.addingTimeInterval(7200))

        clock.advance(by: 3600)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)

        clock.advance(by: 3601)
        await harness.coordinator.drainIfDue()
        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 2)
        #expect(await harness.diagnosticsStore.count() == 0)
    }

    /// A stored date beyond the longest backoff means the clock went
    /// backwards since it was written; it must not stall uploads for good.
    @Test func notBeforeBeyondTheCapIsIgnored() async throws {
        let start = Date(timeIntervalSince1970: 1_752_000_000)
        let harness = makeHarness(interval: 0, now: { start })
        defer { harness.cleanUp() }
        CoordinatorURLProtocolStub.reset(responseCodes: [202])

        await harness.status.recordDrainOutcome(
            DebrisUploadOutcome(category: .transientFailure, statusCode: 503, date: start),
            advancingClock: false,
            notBefore: start.addingTimeInterval(30 * 86_400))
        try await seedDiagnostic(harness.diagnosticsStore)
        await harness.coordinator.drainIfDue()

        #expect(CoordinatorURLProtocolStub.receivedURLCount() == 1)
        #expect(await harness.diagnosticsStore.count() == 0)
    }
}

/// A settable clock for tests that move time between drains.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        date = date.addingTimeInterval(seconds)
    }
}

import DebrisModels
import Foundation
import Testing

@testable import Debris

@Suite struct StatusStoreTests {
    private func makeStore() -> (StatusStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "debris-status-tests-\(UUID().uuidString)")
        return (StatusStore(directory: directory), directory)
    }

    private func makeMetricsReport() -> MetricsReport {
        MetricsReport(
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            appBundleID: "com.example.demo",
            appVersion: "1.2.0",
            metrics: MetricsPayload(
                hangTime: HistogramPayload(buckets: [
                    HistogramPayload.Bucket(lower: 0, upper: 1, count: 3)
                ]),
                foregroundTermination: ForegroundTerminationCounts(
                    normalTerminationCount: 40,
                    memoryLimitTerminationCount: 1,
                    badAccessTerminationCount: 2,
                    abnormalTerminationCount: 3,
                    illegalInstructionTerminationCount: 0,
                    watchdogTerminationCount: 1
                )
            )
        )
    }

    @Test func emptyStoreReturnsNil() async {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(await store.latestMetrics() == nil)
        #expect(await store.lastSuccessfulUploadDate() == nil)
    }

    @Test func latestMetricsRoundTripsAndOverwrites() async {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = makeMetricsReport()
        await store.saveLatestMetrics(first)
        #expect(await store.latestMetrics() == first)

        var second = makeMetricsReport()
        second.appVersion = "1.3.0"
        await store.saveLatestMetrics(second)
        #expect(await store.latestMetrics() == second)
    }

    @Test func uploadDatePersistsAcrossStoreRecreation() async {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let date = Date(timeIntervalSince1970: 1_752_000_000)
        let outcome = DebrisUploadOutcome(category: .accepted, date: date)
        await store.recordDrainOutcome(outcome, advancingClock: true)

        // A relaunch reads the same file through a fresh actor.
        let relaunched = StatusStore(directory: directory)
        #expect(await relaunched.lastSuccessfulUploadDate() == date)
        #expect(await relaunched.lastDrainDate() == date)
        #expect(await relaunched.lastUploadOutcome() == outcome)
    }

    /// The fix-first bug: a rejected drain must advance the throttle clock
    /// (retrying can't help) without ever claiming a successful upload.
    @Test func rejectionAdvancesClockButNotSuccessDate() async {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let accepted = Date(timeIntervalSince1970: 1_752_000_000)
        await store.recordDrainOutcome(
            DebrisUploadOutcome(category: .accepted, date: accepted), advancingClock: true)

        let rejected = accepted.addingTimeInterval(3600)
        await store.recordDrainOutcome(
            DebrisUploadOutcome(category: .rejected, statusCode: 401, date: rejected),
            advancingClock: true)

        #expect(await store.lastDrainDate() == rejected)
        // The earlier genuine success is preserved, not overwritten.
        #expect(await store.lastSuccessfulUploadDate() == accepted)
        #expect(await store.lastUploadOutcome() == DebrisUploadOutcome(
            category: .rejected, statusCode: 401, date: rejected))
    }

    @Test func transientFailureLeavesClockAlone() async {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let date = Date(timeIntervalSince1970: 1_752_000_000)
        await store.recordDrainOutcome(
            DebrisUploadOutcome(category: .transientFailure, statusCode: 503, date: date),
            advancingClock: false)

        #expect(await store.lastDrainDate() == nil)
        #expect(await store.lastSuccessfulUploadDate() == nil)
        #expect(await store.lastUploadOutcome()?.category == .transientFailure)
    }

    /// State files written before the clock/success split carry only
    /// `lastSuccessfulUploadDate`; the clock falls back to it so an SDK
    /// update doesn't reset the upload throttle.
    @Test func legacyStateFileSeedsClockFromSuccessDate() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"lastSuccessfulUploadDate":"2026-07-08T12:00:00.000Z"}"#.utf8)
            .write(to: directory.appending(component: "upload-state.json"))

        #expect(await store.lastDrainDate() != nil)
        #expect(await store.lastSuccessfulUploadDate() != nil)
        #expect(await store.lastUploadOutcome() == nil)
    }

    /// The debug UI's outcome row text (DebrisStatusView renders exactly
    /// this label).
    @Test func uploadOutcomeDisplayLabels() {
        let date = Date(timeIntervalSince1970: 1_752_000_000)
        #expect(DebrisUploadOutcome(category: .accepted, date: date)
            .displayLabel == "Accepted")
        #expect(DebrisUploadOutcome(category: .rejected, statusCode: 401, date: date)
            .displayLabel == "Rejected (HTTP 401)")
        #expect(DebrisUploadOutcome(category: .rejected, date: date)
            .displayLabel == "Rejected")
        #expect(DebrisUploadOutcome(category: .transientFailure, statusCode: 503, date: date)
            .displayLabel == "Failed (HTTP 503) — will retry")
        #expect(DebrisUploadOutcome(category: .transientFailure, date: date)
            .displayLabel == "Failed — will retry")
    }

    @Test func corruptFilesReadAsNil() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: directory.appending(component: "upload-state.json"))
        try Data("garbage".utf8).write(to: directory.appending(component: "latest-metrics.json"))

        #expect(await store.lastSuccessfulUploadDate() == nil)
        #expect(await store.latestMetrics() == nil)
    }
}

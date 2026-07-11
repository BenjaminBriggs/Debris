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
        await store.recordSuccessfulUpload(date)

        // A relaunch reads the same file through a fresh actor.
        let relaunched = StatusStore(directory: directory)
        #expect(await relaunched.lastSuccessfulUploadDate() == date)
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

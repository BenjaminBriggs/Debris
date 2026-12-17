import DebrisModels
import Foundation
import Testing

@testable import Debris

@Suite struct PendingReportStoreTests {
    private func makeStore() -> (PendingReportStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "debris-tests-\(UUID().uuidString)")
        return (PendingReportStore(directory: directory), directory)
    }

    private func makeReport(reportID: UUID = UUID()) -> CrashReport {
        CrashReport(
            reportID: reportID,
            appBundleID: "com.example.demo",
            appVersion: "1.2.0",
            buildNumber: "42",
            osVersion: "iPhone OS 18.5 (22F76)",
            deviceModel: "iPhone15,3",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [Diagnostic(kind: .crash, signal: 11, callStackTree: CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:]))]
        )
    }

    @Test func savedReportsRoundTrip() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let report = makeReport()
        try await store.save(report)
        let pending = await store.pendingReports()
        #expect(pending == [report])
    }

    @Test func removeDeletesFiles() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let report = makeReport()
        try await store.save(report)
        await store.remove(reportIDs: [report.reportID])
        let pending = await store.pendingReports()
        #expect(pending.isEmpty)
    }

    @Test func movedReportsGoBehindTheRestUnchanged() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let reports = [makeReport(), makeReport(), makeReport()]
        for report in reports { try await store.save(report) }
        await store.moveToBack(reportIDs: [reports[0].reportID, UUID()])

        #expect(await store.pendingReports() == [reports[1], reports[2], reports[0]])
        // A report saved later still goes behind it, and it can be removed.
        let later = makeReport()
        try await store.save(later)
        await store.remove(reportIDs: [reports[0].reportID])
        #expect(await store.pendingReports() == [reports[1], reports[2], later])
    }

    @Test func corruptFilesAreDiscarded() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        try await store.save(makeReport())
        let corrupt = directory.appending(component: "\(UUID().uuidString).json")
        try Data("garbage".utf8).write(to: corrupt)

        let pending = await store.pendingReports()
        #expect(pending.count == 1)
        #expect(FileManager.default.fileExists(atPath: corrupt.path) == false)
    }

    /// With protection-until-first-unlock, a launch before the first unlock
    /// can't read the queue; deleting what it can't read wiped it.
    @Test func unreadableFilesAreSkippedNotDeleted() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let readable = makeReport()
        try await store.save(makeReport())
        try await store.save(readable)
        let locked = try #require(
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
                .first
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }

        #expect(await store.pendingReports() == [readable])
        #expect(FileManager.default.fileExists(atPath: locked.path))
        #expect(await store.count() == 2)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path)
        #expect(await store.pendingReports().count == 2)
    }

    @Test func overflowByBytesEvictsOldest() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "debris-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = try CrashReportCoding.encoder().encode(makeReport()).count
        // Room for three reports' bytes, far under the count cap.
        let store = PendingStore<CrashReport>(
            directory: directory, id: { $0.reportID }, maxPending: 100, maxBytes: probe * 3 + probe / 2
        )
        var saved: [CrashReport] = []
        for _ in 0..<5 {
            let report = makeReport()
            saved.append(report)
            try await store.save(report)
        }
        #expect(await store.pendingReports().map(\.reportID) == saved.suffix(3).map(\.reportID))
    }

    @Test func overflowEvictsOldest() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        var reports: [CrashReport] = []
        for _ in 0..<(PendingReportStore.maxPendingReports + 5) {
            let report = makeReport()
            reports.append(report)
            try await store.save(report)
        }

        let pending = await store.pendingReports()
        #expect(pending.count == PendingReportStore.maxPendingReports)
        // The first five saved (oldest) are gone.
        let pendingIDs = Set(pending.map(\.reportID))
        for evicted in reports.prefix(5) {
            #expect(pendingIDs.contains(evicted.reportID) == false)
        }
    }

    @Test func countMatchesPendingFiles() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(await store.count() == 0)
        try await store.save(makeReport())
        try await store.save(makeReport())
        #expect(await store.count() == 2)
    }
}

/// The same disk queue, instantiated for the metrics wire type.
@Suite struct PendingMetricsStoreTests {
    private func makeStore() -> (PendingStore<MetricsReport>, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "debris-metrics-store-tests-\(UUID().uuidString)")
        return (PendingStore<MetricsReport>(directory: directory), directory)
    }

    private func makeReport(reportID: UUID = UUID()) -> MetricsReport {
        MetricsReport(
            reportID: reportID,
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            appBundleID: "com.example.demo",
            metrics: MetricsPayload(
                hangTime: HistogramPayload(buckets: [
                    HistogramPayload.Bucket(lower: 0, upper: 1, count: 3)
                ])
            )
        )
    }

    @Test func savedReportsRoundTrip() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let report = makeReport()
        try await store.save(report)
        let pending = await store.pendingReports()
        #expect(pending == [report])
        #expect(await store.count() == 1)
    }

    @Test func removeDeletesFiles() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let report = makeReport()
        try await store.save(report)
        await store.remove(reportIDs: [report.reportID])
        #expect(await store.count() == 0)
    }

    @Test func metricsCapIs30() async throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(store.maxPending == 30)
        for _ in 0..<35 {
            try await store.save(makeReport())
        }
        #expect(await store.count() == 30)
    }
}

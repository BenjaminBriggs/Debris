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
            diagnostics: [Diagnostic(kind: .crash, signal: 11, callStackTree: .object([:]))]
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
}

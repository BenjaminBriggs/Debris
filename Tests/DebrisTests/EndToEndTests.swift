import DebrisModels
import Foundation
import Testing

@testable import Debris

/// The SDK's real uploader against a running Debris server, over a real
/// URLSession. The "End to end" CI job starts DebrisServer on Postgres,
/// registers `com.example.demo` (the app every fixture is for) and sets:
///
/// - `DEBRIS_E2E_BASE_URL`: the server, e.g. `http://127.0.0.1:8080`
/// - `DEBRIS_E2E_INGEST_KEY`: the app's ingest key
///
/// Without them the suite is skipped. It sends the contract's fixtures
/// (`Spec/fixtures`) through `BatchUploader`, then proves the server stored
/// what it acknowledged: the same body sent again must come back with every
/// row counted as a duplicate. Re-running against the same server is fine.
@Suite(.serialized, .enabled(if: EndToEnd.isConfigured))
struct EndToEndTests {
    @Test func everyDiagnosticFixtureIsDeliveredAndStored() async throws {
        let entries = try EndToEnd.validFixtures(for: "POST /api/v1/reports")
        #expect(entries.isEmpty == false)
        for entry in entries {
            let body = try EndToEnd.fixture(entry.file)
            let reports = try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: body).reports
            let directory = EndToEnd.temporaryDirectory()
            defer { EndToEnd.remove(directory) }
            let store = PendingReportStore(directory: directory)
            for report in reports { try await store.save(report) }

            let result = await ReportUploader(configuration: EndToEnd.configuration(), store: store).flush()

            #expect(result == FlushResult(outcome: .allAccepted), "\(entry.file)")
            #expect(await store.pendingReports().isEmpty, "\(entry.file)")
            try await EndToEnd.expectStored(body, at: "api/v1/reports", rows: entry.rows, entry.file)
        }
    }

    @Test func everyMetricsFixtureIsDeliveredAndStored() async throws {
        let entries = try EndToEnd.validFixtures(for: "POST /api/v1/metrics")
        #expect(entries.isEmpty == false)
        for entry in entries {
            let body = try EndToEnd.fixture(entry.file)
            let reports = try CrashReportCoding.decoder().decode(MetricsSubmission.self, from: body).reports
            let directory = EndToEnd.temporaryDirectory()
            defer { EndToEnd.remove(directory) }
            let store = PendingStore<MetricsReport>(directory: directory)
            for report in reports { try await store.save(report) }

            // The metrics URL is derived from the reports endpoint, as in an app.
            let uploader = BatchUploader<MetricsReport>(configuration: EndToEnd.configuration(), store: store)
            let result = await uploader.flush()

            #expect(result == FlushResult(outcome: .allAccepted), "\(entry.file)")
            #expect(await store.pendingReports().isEmpty, "\(entry.file)")
            try await EndToEnd.expectStored(body, at: "api/v1/metrics", rows: entry.rows, entry.file)
        }
    }

    /// One report the server can never accept (U+0000, a 422) shares a batch
    /// with a good one: the SDK splits the batch, delivers the good report
    /// and deletes only the bad one.
    @Test func aBadReportIsDeletedAloneAndItsBatchMateDelivered() async throws {
        var good = try EndToEnd.reports(in: "reports/minimal.json")[0]
        good.reportID = UUID()  // new to the server on every run
        let bad = try EndToEnd.reports(in: "invalid/reports-nul-in-string.json")[0]
        good.installToken = bad.installToken  // one batch: the SDK never mixes tokens
        let directory = EndToEnd.temporaryDirectory()
        defer { EndToEnd.remove(directory) }
        let store = PendingReportStore(directory: directory)
        try await store.save(good)
        try await store.save(bad)

        let result = await ReportUploader(configuration: EndToEnd.configuration(), store: store).flush()

        #expect(result.outcome == .allAccepted)
        #expect(result.hadRejection)
        #expect(result.rejectionStatusCode == 422)
        #expect(await store.pendingReports().isEmpty)
        let replay = try CrashReportCoding.encoder().encode(CrashReportSubmission(reports: [good]))
        try await EndToEnd.expectStored(replay, at: "api/v1/reports", rows: 1, "the good report")
    }

    /// A wrong key is a configuration problem: the server's 401 stops the
    /// drain and every report stays queued.
    @Test func aWrongKeyKeepsTheQueue() async throws {
        let reports = try EndToEnd.reports(in: "reports/crash.json")
        let directory = EndToEnd.temporaryDirectory()
        defer { EndToEnd.remove(directory) }
        let store = PendingReportStore(directory: directory)
        for report in reports { try await store.save(report) }

        let configuration = DebrisConfiguration(endpoint: EndToEnd.reportsEndpoint, apiKey: "dbr_not-a-key")
        let result = await ReportUploader(configuration: configuration, store: store).flush()

        #expect(result.outcome == .refused)
        #expect(result.rejectionStatusCode == 401)
        #expect(await store.pendingReports().count == reports.count)
    }

    /// The ingest key is good but the report is another app's: a 403, which
    /// also keeps the queue.
    @Test func anotherAppsReportKeepsTheQueue() async throws {
        let reports = try EndToEnd.reports(in: "invalid/reports-bundle-mismatch.json")
        let directory = EndToEnd.temporaryDirectory()
        defer { EndToEnd.remove(directory) }
        let store = PendingReportStore(directory: directory)
        for report in reports { try await store.save(report) }

        let result = await ReportUploader(configuration: EndToEnd.configuration(), store: store).flush()

        #expect(result.outcome == .refused)
        #expect(result.rejectionStatusCode == 403)
        #expect(await store.pendingReports().count == reports.count)
    }
}

enum EndToEnd {
    private static let environment = ProcessInfo.processInfo.environment

    static var isConfigured: Bool { baseURL != nil && ingestKey != nil }

    static var baseURL: URL? {
        environment["DEBRIS_E2E_BASE_URL"].flatMap(URL.init(string:))
    }

    static var ingestKey: String? { environment["DEBRIS_E2E_INGEST_KEY"] }

    static var reportsEndpoint: URL { baseURL!.appending(path: "api/v1/reports") }

    static func configuration() -> DebrisConfiguration {
        DebrisConfiguration(endpoint: reportsEndpoint, apiKey: ingestKey!)
    }

    /// The repository's `Spec/fixtures`, found from this file.
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // DebrisTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // the repository
        .appending(path: "Spec/fixtures")

    static func fixture(_ file: String) throws -> Data {
        try Data(contentsOf: fixtures.appending(path: file))
    }

    static func reports(in file: String) throws -> [CrashReport] {
        try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: fixture(file)).reports
    }

    struct Entry: Decodable {
        var file: String
        var request: String
        var status: Int
        var response: [String: Int]?

        /// The rows a first delivery stores.
        var rows: Int { response?["accepted"] ?? 0 }
    }

    static func validFixtures(for request: String) throws -> [Entry] {
        struct Manifest: Decodable { var fixtures: [Entry] }
        let manifest = try JSONDecoder().decode(Manifest.self, from: fixture("manifest.json"))
        return manifest.fixtures.filter { $0.request == request && (200..<300).contains($0.status) }
    }

    /// Sends `body` again, straight to the server, and expects every one of
    /// its `rows` back as a duplicate: proof the first delivery was stored.
    static func expectStored(
        _ body: Data, at path: String, rows: Int, _ what: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        var request = URLRequest(url: baseURL!.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(ingestKey!, forHTTPHeaderField: "X-API-Key")
        request.httpBody = body
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        let answer = try? JSONDecoder().decode([String: Int].self, from: data)
        #expect(status == 202, "\(what): \(String(decoding: data, as: UTF8.self))", sourceLocation: sourceLocation)
        #expect(answer == ["accepted": 0, "duplicates": rows], "\(what)", sourceLocation: sourceLocation)
    }

    /// A fresh queue directory; `remove` it when the test is done.
    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(component: "debris-e2e-\(UUID().uuidString)")
    }

    static func remove(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }
}

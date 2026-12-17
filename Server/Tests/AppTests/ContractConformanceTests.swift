import Fluent
import Foundation
import XCTVapor

@testable import App

/// DebrisServer against the published wire contract in `Spec/`.
///
/// Every fixture in `Spec/fixtures/manifest.json` is posted with the app's
/// key and must get the manifest's status; a valid one must get its
/// `response`, then its `replay` when it comes again. A refused body must
/// store no report, metrics or symbol row, and its answer must carry the
/// `Error` body, without which the SDK keeps the report. Bodies go up
/// uncompressed:
/// `debris-symbols` gzips its uploads, but the HTTP server inflates them
/// before routing, which these in-memory requests don't pass through.
/// The SDK's `ContractFixtureTests` prove the valid fixtures
/// are byte for byte what the SDK sends, so between them the two suites hold
/// both ends to one contract, and a change to either side fails in the pull
/// request that makes it.
final class ContractConformanceTests: XCTestCase {
    var app: Application!
    var registeredApp: AppModel!

    override func setUp() async throws {
        app = try await Application.make(.testing)
        try await configure(app)
        try await app.autoRevert()
        try await app.autoMigrate()

        // Every fixture is for this app (the manifest's `about`).
        registeredApp = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registeredApp.create(on: app.db)
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
    }

    func testEveryFixtureGetsTheManifestsAnswer() async throws {
        let manifest = try Manifest.load()
        let refused = manifest.fixtures.filter { !$0.succeeds }
        let valid = manifest.fixtures.filter(\.succeeds)
        XCTAssertGreaterThan(refused.count, 0)
        XCTAssertGreaterThan(valid.count, 0)

        // Refused bodies first, into empty tables. Several reuse a valid
        // fixture's IDs, so after the valid ones a wrongly stored row would
        // hide behind the duplicate it makes.
        for entry in refused {
            try await send(entry, expecting: entry.response)
        }
        try await assertStoredRows(reports: 0, metrics: 0, symbolMaps: 0)

        for entry in valid {
            try await send(entry, expecting: entry.response)
        }
        try await assertStoredRows(matchAcceptedIn: manifest)
    }

    func testReplaysGetTheManifestsReplayAnswer() async throws {
        let manifest = try Manifest.load()
        let valid = manifest.fixtures.filter(\.succeeds)
        XCTAssertGreaterThan(valid.count, 0)
        for entry in valid {
            try await send(entry, expecting: entry.response)
        }
        for entry in valid {
            XCTAssertNotNil(entry.replay, "\(entry.file) has no replay in the manifest")
            try await send(entry, expecting: entry.replay)
        }
        // A replay stores nothing new.
        try await assertStoredRows(matchAcceptedIn: manifest)
    }

    /// A body over the limit never reaches a controller, but its 413 must
    /// still read as the server's own.
    func testBodyOver5MBIsRefusedWithTheErrorBody() async throws {
        // In-memory test requests arrive pre-collected, which skips the
        // collect cap, so this one goes to a live server.
        var body = ByteBuffer()
        body.writeRepeatingByte(UInt8(ascii: "a"), count: 5 * 1024 * 1024 + 1)
        let live = try app.testable(method: .running)
        for path in ["/api/v1/reports", "/api/v1/metrics"] {
            try await live.test(.POST, path, beforeRequest: { req in
                req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.apiKey)
                req.headers.contentType = .json
                req.body = body
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .payloadTooLarge, path)
                Self.assertRefusal(res.body, path)
            })
        }
    }

    // MARK: - Helpers

    /// The SDK deletes a report on a 400, 413 or 422 only when the body is
    /// the contract's `Error`; anything else could be a proxy's answer.
    private static func assertRefusal(
        _ body: ByteBuffer, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        struct Refusal: Decodable {
            var error: Bool
            var reason: String
        }
        let refusal = try? JSONDecoder().decode(Refusal.self, from: Data(body.string.utf8))
        XCTAssertEqual(refusal?.error, true, "\(what) answered \(body.string)", file: file, line: line)
    }

    private func send(
        _ entry: Manifest.Entry,
        expecting answer: [String: Int]?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let parts = entry.request.split(separator: " ", maxSplits: 1).map(String.init)
        XCTAssertEqual(parts.first, "POST", "\(entry.file): every contract request is a POST", file: file, line: line)
        let path = try XCTUnwrap(parts.last)
        let body = try Data(contentsOf: Manifest.fixtures.appendingPathComponent(entry.file))
        let key = path == "/api/v1/symbols" ? registeredApp.symbolsKey : registeredApp.apiKey

        try await app.test(.POST, path, beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: key)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(
                res.status.code, entry.status,
                "\(entry.file) (\(entry.why)) answered \(res.body.string)",
                file: file, line: line
            )
            if !entry.succeeds {
                Self.assertRefusal(res.body, entry.file, file: file, line: line)
            }
            guard let answer else { return }
            let decoded = try? JSONDecoder().decode([String: Int].self, from: Data(res.body.string.utf8))
            XCTAssertEqual(decoded, answer, "\(entry.file) answered \(res.body.string)", file: file, line: line)
        })
    }

    /// The tables hold exactly the rows the valid fixtures' answers counted.
    private func assertStoredRows(
        matchAcceptedIn manifest: Manifest,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        func accepted(_ request: String) -> Int {
            manifest.fixtures
                .filter { $0.request == request && $0.succeeds }
                .reduce(0) { $0 + ($1.response?["accepted"] ?? 0) }
        }
        try await assertStoredRows(
            reports: accepted("POST /api/v1/reports"),
            metrics: accepted("POST /api/v1/metrics"),
            symbolMaps: accepted("POST /api/v1/symbols"),
            file: file, line: line
        )
    }

    private func assertStoredRows(
        reports: Int,
        metrics: Int,
        symbolMaps: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let crashRows = try await CrashReportModel.query(on: app.db).count()
        let metricsRows = try await MetricsReportModel.query(on: app.db).count()
        let symbolRows = try await SymbolMapModel.query(on: app.db).count()
        XCTAssertEqual(crashRows, reports, "diagnostic rows", file: file, line: line)
        XCTAssertEqual(metricsRows, metrics, "metrics rows", file: file, line: line)
        XCTAssertEqual(symbolRows, symbolMaps, "symbol maps", file: file, line: line)
    }
}

/// `Spec/fixtures/manifest.json`, the fields these tests use.
struct Manifest: Decodable {
    struct Entry: Decodable {
        var file: String
        var request: String
        var status: UInt
        var response: [String: Int]?
        var replay: [String: Int]?
        var why: String

        var succeeds: Bool { (200..<300).contains(status) }
    }

    var fixtures: [Entry]

    /// The repository's `Spec/fixtures`, found from this file: the server's
    /// tests always run from a checkout of the whole repository.
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // AppTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // Server
        .deletingLastPathComponent()  // the repository
        .appendingPathComponent("Spec/fixtures")

    static func load() throws -> Manifest {
        let data = try Data(contentsOf: fixtures.appendingPathComponent("manifest.json"))
        return try JSONDecoder().decode(Manifest.self, from: data)
    }
}

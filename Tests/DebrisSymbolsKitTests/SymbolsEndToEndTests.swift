import Foundation
import Testing

@testable import DebrisSymbolsKit

#if os(macOS)

/// `debris-symbols`' real uploader (gzip, retries) against a running Debris
/// server. Set by the "End to end" CI job, skipped without:
///
/// - `DEBRIS_E2E_BASE_URL`: the server, e.g. `http://127.0.0.1:8080`
/// - `DEBRIS_E2E_SYMBOLS_KEY`: the symbols key of `com.example.demo`
/// - `DEBRIS_E2E_INGEST_KEY`: its ingest key, which must not upload symbols
@Suite(.serialized, .enabled(if: SymbolsEndToEnd.isConfigured))
struct SymbolsEndToEndTests {
    @Test func theFixtureUploadIsStoredAndAReplayReplacesIt() async throws {
        let payload = try SymbolsEndToEnd.payload("symbols/upload.json")
        let baseURL = try #require(SymbolsEndToEnd.baseURL)
        let key = try #require(SymbolsEndToEnd.symbolsKey)

        let first = try await Uploader.upload(payload, to: baseURL, apiKey: key)
        // New to the server, or (on a re-run) replacing the identical map.
        #expect(first.accepted + first.updated == 1)
        #expect(first.kept == 0)

        let replay = try await Uploader.upload(payload, to: baseURL, apiKey: key)
        #expect(replay == Uploader.Result(accepted: 0, updated: 1, kept: 0))
    }

    @Test func theIngestKeyCannotUploadSymbols() async throws {
        let payload = try SymbolsEndToEnd.payload("symbols/upload.json")
        let baseURL = try #require(SymbolsEndToEnd.baseURL)
        let ingestKey = try #require(SymbolsEndToEnd.ingestKey)

        let failure = await #expect(throws: Uploader.Failure.self) {
            try await Uploader.upload(payload, to: baseURL, apiKey: ingestKey)
        }
        #expect(failure?.status == 401)
    }
}

enum SymbolsEndToEnd {
    private static let environment = ProcessInfo.processInfo.environment

    static var isConfigured: Bool { baseURL != nil && symbolsKey != nil && ingestKey != nil }
    static var baseURL: URL? { environment["DEBRIS_E2E_BASE_URL"].flatMap(URL.init(string:)) }
    static var symbolsKey: String? { environment["DEBRIS_E2E_SYMBOLS_KEY"] }
    static var ingestKey: String? { environment["DEBRIS_E2E_INGEST_KEY"] }

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // DebrisSymbolsKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // the repository
        .appending(path: "Spec/fixtures")

    static func payload(_ file: String) throws -> SymbolUploadPayload {
        try JSONDecoder().decode(SymbolUploadPayload.self, from: Data(contentsOf: fixtures.appending(path: file)))
    }
}
#endif

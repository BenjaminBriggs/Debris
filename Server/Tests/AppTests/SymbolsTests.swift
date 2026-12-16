import DebrisModels
import Fluent
import SQLKit
import XCTVapor

@testable import App

final class SymbolsTests: XCTestCase {
    var app: Application!
    var registeredApp: AppModel!

    override func setUp() async throws {
        app = try await Application.make(.testing)
        try await configure(app)
        try await app.autoRevert()
        try await app.autoMigrate()

        registeredApp = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registeredApp.create(on: app.db)
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
    }

    // MARK: - Helpers

    /// Builds the raw JSON contract by hand — the point of these tests is that
    /// the server implements the wire contract independently of any client.
    func submissionJSON(
        schemaVersion: Int = 1,
        appVersion: String = "1.2.0",
        buildNumber: String = "42",
        maps: [(uuid: String, name: String, symbols: [(UInt64, String)])]
    ) -> String {
        // Explicit types: with SQLKit imported, an unannotated literal here can
        // be inferred as SQLQueryString via its joined(separator:) overload.
        let mapsJSON: String = maps.map { map -> String in
            let symbols: String = map.symbols
                .map { pair -> String in "[\(pair.0), \(escaped(pair.1))]" }
                .joined(separator: ",")
            return """
            {"binaryUUID": \(escaped(map.uuid)), "binaryName": \(escaped(map.name)), "symbols": [\(symbols)]}
            """
        }.joined(separator: ",")
        return """
        {"schemaVersion": \(schemaVersion), "appVersion": \(escaped(appVersion)), \
        "buildNumber": \(escaped(buildNumber)), "symbolMaps": [\(mapsJSON)]}
        """
    }

    func escaped(_ string: String) -> String {
        String(decoding: try! JSONEncoder().encode(string), as: UTF8.self)
    }

    func post(
        _ json: String,
        apiKey: String?,
        file: StaticString = #filePath,
        line: UInt = #line,
        verify: (XCTHTTPResponse) throws -> Void
    ) async throws {
        try await app.test(.POST, "/api/v1/symbols", beforeRequest: { req in
            if let apiKey {
                req.headers.replaceOrAdd(name: "X-API-Key", value: apiKey)
            }
            req.headers.contentType = .json
            req.body = ByteBuffer(string: json)
        }, afterResponse: { res async throws in
            try verify(res)
        })
    }

    static let uuidA = "9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB"
    static let uuidB = "1B4D9B1F-3F0A-3E9B-8E4C-6C0A1F5C2D77"

    // MARK: - Auth

    func testMissingAPIKeyIs401() async throws {
        let json = submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "_main")])])
        try await post(json, apiKey: nil) { res in
            XCTAssertEqual(res.status, .unauthorized)
        }
    }

    func testUnknownAPIKeyIs401() async throws {
        let json = submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "_main")])])
        try await post(json, apiKey: "dbrs_wrong") { res in
            XCTAssertEqual(res.status, .unauthorized)
        }
    }

    /// The trust boundary this endpoint exists behind: the bundled ingest key
    /// is public (anyone can extract it from a shipping IPA) and must never
    /// authorize rewriting the symbol names the team reads during triage.
    func testBundledIngestKeyCannotUploadSymbols() async throws {
        let json = submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "_main")])])
        try await post(json, apiKey: registeredApp.apiKey) { res in
            XCTAssertEqual(res.status, .unauthorized)
        }
        let count = try await SymbolMapModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    /// And the reverse: the CI-side symbols key is not an ingest key.
    func testSymbolsKeyCannotIngestReports() async throws {
        let body = try CrashReportCoding.encoder().encode(TestFixtures.submission())
        try await app.test(.POST, "/api/v1/reports", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.symbolsKey)
            req.headers.contentType = .json
            req.body = ByteBuffer(data: body)
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .unauthorized)
        })
    }

    /// Apps registered before the split have no symbols key: default deny
    /// until one is rotated into existence, at which point uploads work and
    /// the previous (nonexistent) key situation cannot be replayed.
    func testPreSplitAppDeniedUntilSymbolsKeyRotated() async throws {
        guard let sql = app.db as? SQLDatabase else { return XCTFail("SQL database required") }
        try await sql.raw(
            "UPDATE apps SET symbols_key_digest = NULL WHERE id = \(bind: registeredApp.id!)"
        ).run()

        let json = submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "_main")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unauthorized)
        }

        let reloaded = try await AppModel.find(registeredApp.id, on: app.db)!
        try await AppRegistration.rotateSymbolsKey(for: reloaded, on: app.db)
        try await post(json, apiKey: reloaded.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
        }
    }

    // MARK: - Happy path

    func testUploadPersistsSymbolMaps() async throws {
        let json = submissionJSON(maps: [
            (Self.uuidA, "MyApp", [(0, "_main"), (1888, "$s5MyApp4blowyyF")]),
            (Self.uuidB, "MyKit", [(16, "_kit_start")]),
        ])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
            let body = try res.content.decode(SymbolsController.SymbolsResponse.self)
            XCTAssertEqual(body.accepted, 2)
            XCTAssertEqual(body.updated, 0)
        }

        let stored = try await SymbolMapModel.query(on: app.db).sort(\.$binaryName).all()
        XCTAssertEqual(stored.count, 2)
        let mine = stored[0]
        XCTAssertEqual(mine.binaryName, "MyApp")
        XCTAssertEqual(mine.binaryUUID, Self.uuidA)
        XCTAssertEqual(mine.appVersion, "1.2.0")
        XCTAssertEqual(mine.buildNumber, "42")
        XCTAssertEqual(mine.$app.id, registeredApp.id)
        XCTAssertEqual(mine.symbols, [
            SymbolEntry(offset: 0, name: "_main"),
            SymbolEntry(offset: 1888, name: "$s5MyApp4blowyyF"),
        ])

        // It must land as a jsonb array, not a jsonb-wrapped JSON string.
        struct TypeRow: Codable { let t: String }
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        let row = try await sql.raw("SELECT jsonb_typeof(symbols) AS t FROM symbol_maps LIMIT 1")
            .first(decoding: TypeRow.self)
        XCTAssertEqual(row?.t, "array")
    }

    func testUploadStampsReleaseDateOnceAndManualWins() async throws {
        let json = submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "_main")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
        }
        let markers = try await ReleaseMarkerModel.query(on: app.db).all()
        XCTAssertEqual(markers.count, 1)
        XCTAssertEqual(markers.first?.appVersion, "1.2.0")
        XCTAssertEqual(markers.first?.source, "symbols")

        // A manual date overrides, and a later re-upload never claws it back.
        // Midnight UTC, matching the DATE column's round-trip.
        let manualDate = try Date(
            "2026-07-01", strategy: Date.ISO8601FormatStyle(dateSeparator: .dash).year().month().day()
        )
        try await ReleaseMarkers.setManual(
            appID: registeredApp.id!, appVersion: "1.2.0", releasedOn: manualDate, on: app.db
        )
        let reupload = submissionJSON(maps: [(Self.uuidB, "MyKit", [(0, "_kit")])])
        try await post(reupload, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
        }
        let after = try await ReleaseMarkerModel.query(on: app.db).all()
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.source, "manual")
        XCTAssertEqual(after.first?.releasedOn, manualDate)
    }

    func testLowercaseUUIDIsNormalized() async throws {
        let json = submissionJSON(maps: [(Self.uuidA.lowercased(), "MyApp", [(0, "_main")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
        }
        let stored = try await SymbolMapModel.query(on: app.db).first()
        XCTAssertEqual(stored?.binaryUUID, Self.uuidA)
    }

    // MARK: - Idempotent upsert

    func testReuploadReplacesRow() async throws {
        let first = submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "_old")])])
        try await post(first, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
        }
        let second = submissionJSON(
            appVersion: "1.3.0", buildNumber: "43",
            maps: [(Self.uuidA, "MyAppRenamed", [(0, "_new"), (64, "_other")])]
        )
        try await post(second, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
            let body = try res.content.decode(SymbolsController.SymbolsResponse.self)
            XCTAssertEqual(body.accepted, 0)
            XCTAssertEqual(body.updated, 1)
        }

        let stored = try await SymbolMapModel.query(on: app.db).all()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0].binaryName, "MyAppRenamed")
        XCTAssertEqual(stored[0].appVersion, "1.3.0")
        XCTAssertEqual(stored[0].buildNumber, "43")
        XCTAssertEqual(stored[0].symbols, [
            SymbolEntry(offset: 0, name: "_new"),
            SymbolEntry(offset: 64, name: "_other"),
        ])
    }

    func testDifferentUUIDAddsSecondRow() async throws {
        try await post(
            submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "_main")])]),
            apiKey: registeredApp.symbolsKey
        ) { res in
            XCTAssertEqual(res.status, .ok)
        }
        try await post(
            submissionJSON(maps: [(Self.uuidB, "MyKit", [(0, "_start")])]),
            apiKey: registeredApp.symbolsKey
        ) { res in
            XCTAssertEqual(res.status, .ok)
            let body = try res.content.decode(SymbolsController.SymbolsResponse.self)
            XCTAssertEqual(body.accepted, 1)
            XCTAssertEqual(body.updated, 0)
        }
        let count = try await SymbolMapModel.query(on: app.db).count()
        XCTAssertEqual(count, 2)
    }

    func testMixedInsertAndUpdateCounts() async throws {
        try await post(
            submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "_main")])]),
            apiKey: registeredApp.symbolsKey
        ) { res in
            XCTAssertEqual(res.status, .ok)
        }
        let mixed = submissionJSON(maps: [
            (Self.uuidA, "MyApp", [(0, "_main2")]),
            (Self.uuidB, "MyKit", [(0, "_start")]),
        ])
        try await post(mixed, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
            let body = try res.content.decode(SymbolsController.SymbolsResponse.self)
            XCTAssertEqual(body.accepted, 1)
            XCTAssertEqual(body.updated, 1)
        }
    }

    // MARK: - Isolation

    func testSameBinaryUUIDUnderTwoAppsCoexists() async throws {
        let otherApp = AppModel(name: "Other", bundleID: "com.example.other")
        try await otherApp.create(on: app.db)

        let json = submissionJSON(maps: [(Self.uuidA, "Shared", [(0, "_main")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
        }
        try await post(json, apiKey: otherApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
            let body = try res.content.decode(SymbolsController.SymbolsResponse.self)
            XCTAssertEqual(body.accepted, 1)
            XCTAssertEqual(body.updated, 0)
        }
        let count = try await SymbolMapModel.query(on: app.db).count()
        XCTAssertEqual(count, 2)
    }

    // MARK: - Rejections

    func testUnsupportedSchemaVersionIs422() async throws {
        let json = submissionJSON(schemaVersion: 99, maps: [(Self.uuidA, "MyApp", [(0, "_main")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testEmptySymbolMapsIs422() async throws {
        try await post(submissionJSON(maps: []), apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testTooManySymbolMapsIs422() async throws {
        let maps = (0...SymbolsController.maxSymbolMapsPerUpload).map { index in
            (UUID().uuidString, "Binary\(index)", [(UInt64(0), "_main")])
        }
        try await post(submissionJSON(maps: maps), apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testTooManySymbolsInOneMapIs422() async throws {
        let symbols: String = (0...SymbolsController.maxSymbolsPerMap)
            .map { index -> String in "[\(index), \"s\"]" }
            .joined(separator: ",")
        let json = """
        {"schemaVersion": 1, "appVersion": "1.0", "buildNumber": "1", "symbolMaps": \
        [{"binaryUUID": "\(Self.uuidA)", "binaryName": "MyApp", "symbols": [\(symbols)]}]}
        """
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        let count = try await SymbolMapModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testMalformedUUIDIs422() async throws {
        let json = submissionJSON(maps: [("not-a-uuid", "MyApp", [(0, "_main")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testDescendingOffsetsIs422() async throws {
        let json = submissionJSON(maps: [(Self.uuidA, "MyApp", [(100, "_b"), (50, "_a")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testEqualOffsetsIs422() async throws {
        let json = submissionJSON(maps: [(Self.uuidA, "MyApp", [(100, "_a"), (100, "_b")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testDuplicateUUIDInBatchIs422() async throws {
        // Same UUID in different casings still collides after normalization.
        let json = submissionJSON(maps: [
            (Self.uuidA, "MyApp", [(0, "_main")]),
            (Self.uuidA.lowercased(), "MyApp2", [(0, "_other")]),
        ])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
        let count = try await SymbolMapModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    /// Postgres refuses U+0000 in text; the guard answers 422 before the
    /// insert can fail with a 500 the CLI would retry.
    func testNULInAnyStringIs422() async throws {
        let bodies = [
            submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "_ma\u{0}in")])]),
            submissionJSON(maps: [(Self.uuidA, "My\u{0}App", [(0, "_main")])]),
            submissionJSON(appVersion: "1.2.0\u{0}", maps: [(Self.uuidA, "MyApp", [(0, "_main")])]),
        ]
        for json in bodies {
            try await post(json, apiKey: registeredApp.symbolsKey) { res in
                XCTAssertEqual(res.status, .unprocessableEntity)
            }
        }
        let count = try await SymbolMapModel.query(on: app.db).count()
        XCTAssertEqual(count, 0)
    }

    func testEmptySymbolNameIs422() async throws {
        let json = submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, "")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    /// One SwiftUI specialization can demangle past the cap; failing the
    /// whole upload (and the CI build) for it helped nobody.
    func testOverlongSymbolNameIsTruncated() async throws {
        let name = String(repeating: "x", count: SymbolsController.maxSymbolNameLength + 1)
        let json = submissionJSON(maps: [(Self.uuidA, "MyApp", [(0, name), (8, "_next")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
        }
        let stored = try await SymbolMapModel.query(on: app.db).first()
        XCTAssertEqual(stored?.symbols.first?.name.count, SymbolsController.maxSymbolNameLength)
        XCTAssertEqual(stored?.symbols.last?.name, "_next")
    }

    func testEmptyBinaryNameIs422() async throws {
        let json = submissionJSON(maps: [(Self.uuidA, "", [(0, "_main")])])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testOverlongAppVersionIs422() async throws {
        let json = submissionJSON(
            appVersion: String(repeating: "1", count: SymbolsController.maxVersionLength + 1),
            maps: [(Self.uuidA, "MyApp", [(0, "_main")])]
        )
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .unprocessableEntity)
        }
    }

    func testGarbageBodyIs400() async throws {
        try await post("not json", apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .badRequest)
        }
    }

    func testFloatOffsetIs400() async throws {
        // Offsets are exact integers; a float must not decode as UInt64.
        let json = """
        {"schemaVersion": 1, "appVersion": "1.0", "buildNumber": "1", "symbolMaps": \
        [{"binaryUUID": "\(Self.uuidA)", "binaryName": "MyApp", "symbols": [[1.5, "_main"]]}]}
        """
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .badRequest)
        }
    }

    func testBodyOver50MBIs413() async throws {
        // In-memory test requests arrive pre-collected, which skips the route's
        // collect cap — run this one over a live server so the body streams.
        var body = ByteBuffer()
        body.writeRepeatingByte(UInt8(ascii: "a"), count: 50 * 1024 * 1024 + 1)
        try await app.testable(method: .running).test(.POST, "/api/v1/symbols", beforeRequest: { req in
            req.headers.replaceOrAdd(name: "X-API-Key", value: registeredApp.symbolsKey)
            req.headers.contentType = .json
            req.body = body
        }, afterResponse: { res async in
            XCTAssertEqual(res.status, .payloadTooLarge)
        })
    }

    // MARK: - Exact integer offsets

    func testHugeOffsetsSurviveExactly() async throws {
        // UInt64.max and 2^53 + 1 must round-trip without passing through a
        // Double anywhere (JSON decode → jsonb numeric → decode).
        let justPastDoublePrecision: UInt64 = 9_007_199_254_740_993 // 2^53 + 1
        let json = submissionJSON(maps: [
            (Self.uuidA, "MyApp", [(justPastDoublePrecision, "_edge"), (UInt64.max, "_max")])
        ])
        try await post(json, apiKey: registeredApp.symbolsKey) { res in
            XCTAssertEqual(res.status, .ok)
        }

        let stored = try await SymbolMapModel.query(on: app.db).first()
        XCTAssertEqual(stored?.symbols, [
            SymbolEntry(offset: justPastDoublePrecision, name: "_edge"),
            SymbolEntry(offset: UInt64.max, name: "_max"),
        ])

        // And the Symbolicator's raw-SQL path decodes them exactly too.
        let symbolicator = try await Symbolicator.load(
            appID: registeredApp.id!, binaryUUIDs: [Self.uuidA], on: app.db
        )
        XCTAssertEqual(symbolicator.symbol(binaryUUID: Self.uuidA, offset: UInt64.max), "_max")
        XCTAssertEqual(
            symbolicator.symbol(binaryUUID: Self.uuidA, offset: UInt64.max - 1), "_edge"
        )
        XCTAssertEqual(
            symbolicator.symbol(binaryUUID: Self.uuidA, offset: justPastDoublePrecision), "_edge"
        )
        XCTAssertNil(
            symbolicator.symbol(binaryUUID: Self.uuidA, offset: justPastDoublePrecision - 1)
        )
    }
}

final class SymbolicatorTests: XCTestCase {
    var app: Application!
    var registeredApp: AppModel!

    override func setUp() async throws {
        app = try await Application.make(.testing)
        try await configure(app)
        try await app.autoRevert()
        try await app.autoMigrate()
        registeredApp = AppModel(name: "Demo", bundleID: "com.example.demo")
        try await registeredApp.create(on: app.db)
    }

    override func tearDown() async throws {
        try await app.asyncShutdown()
        app = nil
    }

    func insertMap(uuid: String, appID: UUID, symbolsJSON: String) async throws {
        let sql = try XCTUnwrap(app.db as? SQLDatabase)
        try await sql.raw(
            """
            INSERT INTO symbol_maps
                (id, app_id, binary_uuid, binary_name, app_version, build_number, symbols, created_on)
            VALUES (\(bind: UUID()), \(bind: appID), \(bind: uuid), 'Bin', '1.0', '1',
                    \(unsafeRaw: "'\(symbolsJSON)'::jsonb"), CURRENT_DATE)
            """
        ).run()
    }

    func testNearestPrecedingLookup() async throws {
        let uuid = "9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB"
        try await insertMap(
            uuid: uuid, appID: registeredApp.id!,
            symbolsJSON: #"[[100, "_first"], [200, "_second"], [300, "_third"]]"#
        )
        let symbolicator = try await Symbolicator.load(
            appID: registeredApp.id!, binaryUUIDs: [uuid], on: app.db
        )
        XCTAssertNil(symbolicator.symbol(binaryUUID: uuid, offset: 99))
        XCTAssertEqual(symbolicator.symbol(binaryUUID: uuid, offset: 100), "_first")
        XCTAssertEqual(symbolicator.symbol(binaryUUID: uuid, offset: 199), "_first")
        XCTAssertEqual(symbolicator.symbol(binaryUUID: uuid, offset: 200), "_second")
        XCTAssertEqual(symbolicator.symbol(binaryUUID: uuid, offset: 250), "_second")
        // Past the last symbol still resolves to the last symbol.
        XCTAssertEqual(symbolicator.symbol(binaryUUID: uuid, offset: 999_999), "_third")
        // Unknown UUID and unparseable UUID return nil.
        XCTAssertNil(symbolicator.symbol(binaryUUID: UUID().uuidString, offset: 100))
        XCTAssertNil(symbolicator.symbol(binaryUUID: "garbage", offset: 100))
    }

    func testAppScopingAndCorruptMapAreAbsent() async throws {
        let uuid = "9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB"
        let corrupt = "1B4D9B1F-3F0A-3E9B-8E4C-6C0A1F5C2D77"
        let otherApp = AppModel(name: "Other", bundleID: "com.example.other")
        try await otherApp.create(on: app.db)

        // Map belongs to the other app: must not resolve for this app.
        try await insertMap(uuid: uuid, appID: otherApp.id!, symbolsJSON: #"[[0, "_main"]]"#)
        // Structurally-wrong stored JSON: skipped, never fatal.
        try await insertMap(
            uuid: corrupt, appID: registeredApp.id!, symbolsJSON: #"{"not": "an array"}"#
        )

        let symbolicator = try await Symbolicator.load(
            appID: registeredApp.id!, binaryUUIDs: [uuid, corrupt], on: app.db
        )
        XCTAssertNil(symbolicator.symbol(binaryUUID: uuid, offset: 0))
        XCTAssertNil(symbolicator.symbol(binaryUUID: corrupt, offset: 0))
    }
}

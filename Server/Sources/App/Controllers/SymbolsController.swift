import Fluent
import FluentPostgresDriver
import SQLKit
import Vapor

/// Symbol-map upload for server-side symbolication. The contract is JSON-only
/// and implemented independently on both sides (no shared DebrisModels type):
/// `debris-symbols` in the Debris package produces the payload from dSYMs on
/// the developer's Mac; this endpoint stores one row per binary UUID and the
/// dashboard applies the maps lazily when rendering crash detail.
struct SymbolsController: RouteCollection {
    static let maxSymbolMapsPerUpload = 64
    static let maxSymbolsPerMap = 500_000
    static let maxSymbolNameLength = 4096
    static let maxBinaryNameLength = 256
    static let maxVersionLength = 64
    static let currentSchemaVersion = 1

    func boot(routes: RoutesBuilder) throws {
        let api = routes.grouped("api", "v1")
        // Symbol maps are far bigger than crash batches: raise the body cap to
        // 50 MB for this route only (the global default stays 5 MB).
        // Symbols-key auth, NOT the bundled ingest key: symbols come from
        // CI/developer machines, and a key extracted from a shipping IPA must
        // not be able to rewrite the names the team reads during triage.
        api.grouped(SymbolsKeyAuthenticator())
            .on(.POST, "symbols", body: .collect(maxSize: "50mb"), use: upload)
    }

    // MARK: - Wire contract (v1)

    struct SymbolUploadSubmission: Codable {
        var schemaVersion: Int
        var appVersion: String
        var buildNumber: String
        var symbolMaps: [SymbolMapUpload]
    }

    struct SymbolMapUpload: Codable {
        var binaryUUID: String
        var binaryName: String
        /// Two-element arrays `[offsetIntoTextSegment, symbolName]`, strictly
        /// ascending by offset. Decoded via `SymbolEntry`'s unkeyed container
        /// so offsets stay exact `UInt64`s (never `Double`).
        var symbols: [SymbolEntry]
        /// End of the `__TEXT,__text` section on the same basis as the
        /// offsets; optional (older clients don't send it).
        var textSectionEnd: UInt64?
    }

    /// `kept`: maps not replaced because the stored map for that UUID has
    /// more symbols (see `ingest`). A client may split one build's maps
    /// across several requests; each is answered on its own.
    struct SymbolsResponse: Content {
        let accepted: Int
        let updated: Int
        let kept: Int
    }

    struct IngestResult {
        let response: SymbolsResponse
        /// UUIDs inserted or replaced — what cached decodes must drop.
        let changedUUIDs: [String]
    }

    @Sendable
    func upload(_ req: Request) async throws -> Response {
        guard let app = req.authenticatedApp else {
            throw Abort(.unauthorized)
        }
        var body = req.body.data ?? ByteBuffer()
        let data = body.readData(length: body.readableBytes) ?? Data()
        let db = req.db
        let result = try await SymbolUploadGate.shared.withPermit {
            try await Self.ingestDetailed(data: data, appID: app.id, on: db)
        }
        // Only the UUIDs this upload wrote change what pages render.
        await req.application.symbolicationCache.invalidate(
            appID: app.id, binaryUUIDs: result.changedUUIDs)
        // A leaked symbols key could otherwise rewrite the names the team
        // reads during triage without a trace.
        if result.response.updated > 0 {
            try await AdminEvents.record(
                actor: "symbols key", action: "app.symbols-replace",
                target: "\(app.bundleID): \(result.response.updated) replaced", on: db
            )
        }

        let response = Response(status: .ok)
        try response.content.encode(result.response)
        return response
    }

    /// Decode → validate → upsert → stamp release marker, shared by the API
    /// endpoint and the dashboard upload form.
    static func ingest(
        data: Data, appID: UUID, on db: Database
    ) async throws -> SymbolsResponse {
        try await ingestDetailed(data: data, appID: appID, on: db).response
    }

    static func ingestDetailed(
        data: Data, appID: UUID, on db: Database
    ) async throws -> IngestResult {
        let submission: SymbolUploadSubmission
        do {
            submission = try JSONDecoder().decode(SymbolUploadSubmission.self, from: data)
        } catch {
            throw Abort(
                .badRequest,
                reason: "Body is not a valid SymbolUploadSubmission"
            )
        }

        guard submission.schemaVersion == Self.currentSchemaVersion else {
            throw Abort(
                .unprocessableEntity,
                reason: "Unsupported schemaVersion \(submission.schemaVersion)"
            )
        }
        guard submission.symbolMaps.isEmpty == false else {
            throw Abort(
                .unprocessableEntity,
                reason: "Empty symbolMaps"
            )
        }
        guard submission.symbolMaps.count <= Self.maxSymbolMapsPerUpload else {
            throw Abort(
                .unprocessableEntity,
                reason: "Upload exceeds \(Self.maxSymbolMapsPerUpload) symbol maps"
            )
        }
        // Postgres refuses U+0000 in text, so the insert would fail and
        // answer 500, which debris-symbols retries as if it were transient.
        guard IngestGuards.containsNUL(data) == false else {
            throw Abort(
                .unprocessableEntity,
                reason: "Strings must not contain U+0000"
            )
        }
        guard
            (1...Self.maxVersionLength).contains(submission.appVersion.count),
            (1...Self.maxVersionLength).contains(submission.buildNumber.count)
        else {
            throw Abort(
                .unprocessableEntity,
                reason: "appVersion and buildNumber must be 1...\(Self.maxVersionLength) chars"
            )
        }

        // Normalize each binaryUUID through Foundation.UUID so stored values
        // match MetricKit's binaryUUID after the same normalization.
        var seenUUIDs = Set<String>()
        var maps: [(binaryUUID: String, binaryName: String, symbols: [SymbolEntry], textEnd: Int64?)] = []
        for map in submission.symbolMaps {
            guard let parsed = UUID(uuidString: map.binaryUUID) else {
                throw Abort(
                    .unprocessableEntity,
                    reason: "Unparseable binaryUUID \(map.binaryUUID)"
                )
            }
            let uuid = parsed.uuidString
            guard seenUUIDs.insert(uuid).inserted else {
                throw Abort(
                    .unprocessableEntity,
                    reason: "Duplicate binaryUUID \(uuid) in request"
                )
            }
            guard (1...Self.maxBinaryNameLength).contains(map.binaryName.count) else {
                throw Abort(
                    .unprocessableEntity,
                    reason: "binaryName must be 1...\(Self.maxBinaryNameLength) chars"
                )
            }
            guard map.symbols.count <= Self.maxSymbolsPerMap else {
                throw Abort(
                    .unprocessableEntity,
                    reason: "Map exceeds \(Self.maxSymbolsPerMap) symbols"
                )
            }
            guard map.symbols.allSatisfy({ $0.name.isEmpty == false }) else {
                throw Abort(.unprocessableEntity, reason: "Symbol names must not be empty")
            }
            guard Self.strictlyAscending(map.symbols) else {
                throw Abort(
                    .unprocessableEntity,
                    reason: "Symbol offsets must be strictly ascending"
                )
            }
            var textEnd: Int64?
            if let end = map.textSectionEnd {
                guard let stored = Int64(exactly: end) else {
                    throw Abort(.unprocessableEntity, reason: "textSectionEnd out of range")
                }
                textEnd = stored
            }
            // One SwiftUI specialization can demangle past any sane length;
            // a too-long name truncates instead of failing the whole upload.
            let symbols = map.symbols.map { symbol in
                symbol.name.count <= Self.maxSymbolNameLength
                    ? symbol
                    : SymbolEntry(offset: symbol.offset, name: String(symbol.name.prefix(Self.maxSymbolNameLength)))
            }
            maps.append((uuid, map.binaryName, symbols, textEnd))
        }

        let validatedMaps = maps
        let createdOn = UTCDay.today()

        // One upsert statement. Re-uploading a binary UUID replaces its row
        // only when the new map has at least as many symbols: a stripped
        // binary's map (a handful of exports) uploaded after the dSYM's — or
        // by a leaked symbols key — would otherwise turn every frame into
        // `main`. Rows the WHERE skips aren't RETURNed; `(xmax = 0)`
        // distinguishes fresh inserts from replacements.
        let encoder = JSONEncoder()
        let rows = try validatedMaps.map { map -> any SQLExpression in
            let symbolsJSON = String(decoding: try encoder.encode(map.symbols), as: UTF8.self)
            let textEnd: any SQLExpression = map.textEnd.map { SQLBind($0) } ?? SQLLiteral.null
            return SQLGroupExpression([
                SQLBind(UUID()), SQLBind(appID), SQLBind(map.binaryUUID), SQLBind(map.binaryName),
                SQLBind(submission.appVersion), SQLBind(submission.buildNumber),
                SQLJSONB(json: symbolsJSON), SQLBind(createdOn), textEnd,
            ])
        }
        guard let sql = db as? SQLDatabase else {
            throw Abort(.internalServerError)
        }
        struct UpsertRow: Decodable {
            let binaryUUID: String
            let inserted: Bool
            enum CodingKeys: String, CodingKey {
                case binaryUUID = "binary_uuid"
                case inserted
            }
        }
        let written = try await sql.raw(
            """
            INSERT INTO symbol_maps
                (id, app_id, binary_uuid, binary_name, app_version, build_number,
                 symbols, created_on, text_section_end)
            VALUES \(SQLList(rows))
            ON CONFLICT (app_id, binary_uuid) DO UPDATE SET
                binary_name = EXCLUDED.binary_name,
                app_version = EXCLUDED.app_version,
                build_number = EXCLUDED.build_number,
                symbols = EXCLUDED.symbols,
                created_on = EXCLUDED.created_on,
                text_section_end = EXCLUDED.text_section_end
            WHERE (CASE jsonb_typeof(symbol_maps.symbols)
                       WHEN 'array' THEN jsonb_array_length(symbol_maps.symbols) ELSE 0 END)
                  <= jsonb_array_length(EXCLUDED.symbols)
            RETURNING binary_uuid, (xmax = 0) AS inserted
            """
        ).all(decoding: UpsertRow.self)

        // The first symbols upload for a version marks its release date — CI
        // runs debris-symbols at release time (roadmap: adoption/release date).
        try await ReleaseMarkers.stampFromSymbols(
            appID: appID, appVersion: submission.appVersion, on: db
        )

        let accepted = written.count(where: \.inserted)
        return IngestResult(
            response: SymbolsResponse(
                accepted: accepted,
                updated: written.count - accepted,
                kept: validatedMaps.count - written.count
            ),
            changedUUIDs: written.map(\.binaryUUID)
        )
    }

    // MARK: - Validation

    private static func strictlyAscending(_ symbols: [SymbolEntry]) -> Bool {
        var previous: UInt64?
        for symbol in symbols {
            if let previous, symbol.offset <= previous {
                return false
            }
            previous = symbol.offset
        }
        return true
    }

}

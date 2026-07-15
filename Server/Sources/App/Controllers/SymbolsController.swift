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
    }

    struct SymbolsResponse: Content {
        let accepted: Int
        let updated: Int
    }

    @Sendable
    func upload(_ req: Request) async throws -> Response {
        guard let app = req.authenticatedApp else {
            throw Abort(.unauthorized)
        }
        var body = req.body.data ?? ByteBuffer()
        let data = body.readData(length: body.readableBytes) ?? Data()
        let result = try await Self.ingest(data: data, appID: app.id, on: req.db)
        // New maps change what every affected crash page should render.
        await req.application.symbolicationCache.bumpGeneration()

        let response = Response(status: .ok)
        try response.content.encode(result)
        return response
    }

    /// Decode → validate → upsert → stamp release marker, shared by the API
    /// endpoint and the dashboard upload form.
    static func ingest(
        data: Data, appID: UUID, on db: Database
    ) async throws -> SymbolsResponse {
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
        var maps: [(binaryUUID: String, binaryName: String, symbols: [SymbolEntry])] = []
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
            guard map.symbols.allSatisfy({
                $0.name.isEmpty == false && $0.name.count <= Self.maxSymbolNameLength
            }) else {
                throw Abort(
                    .unprocessableEntity,
                    reason: "Symbol names must be 1...\(Self.maxSymbolNameLength) chars"
                )
            }
            guard Self.strictlyAscending(map.symbols) else {
                throw Abort(
                    .unprocessableEntity,
                    reason: "Symbol offsets must be strictly ascending"
                )
            }
            maps.append((uuid, map.binaryName, map.symbols))
        }

        let validatedMaps = maps
        let createdOn = Calendar(identifier: .gregorian).startOfDay(for: Date())

        // One transactional multi-row upsert (ingest idiom). Re-uploading a
        // binary UUID replaces its row; `RETURNING (xmax = 0) AS inserted`
        // distinguishes fresh inserts from replacements.
        let insertedFlags = try await db.transaction { database -> [Bool] in
            guard let sql = database as? SQLDatabase else {
                throw Abort(.internalServerError)
            }
            let encoder = JSONEncoder()
            var insert = sql.insert(into: "symbol_maps").columns(Self.insertColumns)
            for map in validatedMaps {
                let symbolsJSON = String(decoding: try encoder.encode(map.symbols), as: UTF8.self)
                insert = insert.values([
                    SQLBind(UUID()),
                    SQLBind(appID),
                    SQLBind(map.binaryUUID),
                    SQLBind(map.binaryName),
                    SQLBind(submission.appVersion),
                    SQLBind(submission.buildNumber),
                    SQLJSONB(json: symbolsJSON),
                    SQLBind(createdOn),
                ])
            }
            let rows = try await insert
                .onConflict(with: ["app_id", "binary_uuid"]) { update in
                    update
                        .set(excludedValueOf: "binary_name")
                        .set(excludedValueOf: "app_version")
                        .set(excludedValueOf: "build_number")
                        .set(excludedValueOf: "symbols")
                        .set(excludedValueOf: "created_on")
                }
                .returning(SQLRaw("(xmax = 0) AS inserted"))
                .all()
            return try rows.map { try $0.decode(column: "inserted", as: Bool.self) }
        }

        // The first symbols upload for a version marks its release date — CI
        // runs debris-symbols at release time (roadmap: adoption/release date).
        try await ReleaseMarkers.stampFromSymbols(
            appID: appID, appVersion: submission.appVersion, on: db
        )

        let accepted = insertedFlags.count(where: { $0 })
        return SymbolsResponse(
            accepted: accepted,
            updated: insertedFlags.count - accepted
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

    // MARK: - Raw insert

    private static let insertColumns = [
        "id", "app_id", "binary_uuid", "binary_name",
        "app_version", "build_number", "symbols", "created_on",
    ]
}

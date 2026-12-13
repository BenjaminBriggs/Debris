import Fluent
import Foundation
import SQLKit

/// One binary's decoded symbol map, ready for lookups.
struct LoadedSymbolMap: Sendable {
    /// Ascending by offset.
    let symbols: [SymbolEntry]
    /// End of the `__TEXT,__text` section, on the same basis as the symbol
    /// offsets, when the uploader knew it. An offset at or past it is
    /// outside every function, so it resolves to nothing rather than to the
    /// last symbol.
    let textSectionEnd: UInt64?

    /// Rough resident size, for the cache's byte budget.
    var bytes: Int {
        symbols.reduce(64) { $0 + 40 + $1.name.utf8.count }
    }

    /// Nearest-preceding lookup: the symbol with the largest start offset
    /// `<= offset`; nil before the first symbol or at/after the text end.
    func symbol(at offset: UInt64) -> String? {
        if let textSectionEnd, offset >= textSectionEnd { return nil }
        guard let first = symbols.first, offset >= first.offset else { return nil }
        var low = 0
        var high = symbols.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if symbols[mid].offset <= offset {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return symbols[low].name
    }
}

/// Symbol lookup for crash detail over the maps one crash needs: resolves
/// each frame offset to the nearest preceding symbol start. Nothing is
/// precomputed at ingest; unsymbolicated frames fall back to the raw
/// binary+offset rendering.
struct Symbolicator {
    /// Normalized binary UUID → map.
    private let maps: [String: LoadedSymbolMap]

    init(maps: [String: LoadedSymbolMap]) {
        self.maps = maps
    }

    /// Loads the maps for the given UUIDs in one query, uncached (the
    /// `SymbolicationCache` sits in front of this for pages).
    static func load(appID: UUID, binaryUUIDs: Set<String>, on db: Database) async throws -> Symbolicator {
        Symbolicator(maps: try await loadMaps(appID: appID, binaryUUIDs: Array(binaryUUIDs), on: db))
    }

    /// The stored maps among `binaryUUIDs`, keyed by normalized UUID. A map
    /// whose jsonb doesn't decode is treated as absent (logged, never fatal)
    /// so a corrupt row can't break the crash-detail page.
    static func loadMaps(
        appID: UUID, binaryUUIDs: [String], on db: Database
    ) async throws -> [String: LoadedSymbolMap] {
        let normalized = Set(binaryUUIDs.compactMap { UUID(uuidString: $0)?.uuidString })
        guard normalized.isEmpty == false, let sql = db as? SQLDatabase else { return [:] }

        struct Row: Codable {
            let binaryUUID: String
            let symbolsJSON: String
            let textSectionEnd: Int64?

            enum CodingKeys: String, CodingKey {
                case binaryUUID = "binary_uuid"
                case symbolsJSON = "symbols_json"
                case textSectionEnd = "text_section_end"
            }
        }
        // symbols::text keeps the decode out of Fluent's row decoding, so one
        // corrupt map is skippable instead of failing the whole fetch.
        let rows = try await sql.raw(
            """
            SELECT binary_uuid, symbols::text AS symbols_json, text_section_end
            FROM symbol_maps
            WHERE app_id = \(bind: appID) AND binary_uuid IN (\(binds: Array(normalized)))
            """
        ).all(decoding: Row.self)

        let decoder = JSONDecoder()
        var maps: [String: LoadedSymbolMap] = [:]
        for row in rows {
            do {
                let entries = try decoder.decode([SymbolEntry].self, from: Data(row.symbolsJSON.utf8))
                maps[row.binaryUUID] = LoadedSymbolMap(
                    symbols: entries.sorted { $0.offset < $1.offset },
                    textSectionEnd: row.textSectionEnd.flatMap(UInt64.init(exactly:))
                )
            } catch {
                db.logger.warning("Skipping undecodable symbol map for binary \(row.binaryUUID)")
            }
        }
        return maps
    }

    /// Whether a map is loaded for the UUID.
    func hasMap(binaryUUID: String) -> Bool {
        guard let key = UUID(uuidString: binaryUUID)?.uuidString else { return false }
        return maps[key] != nil
    }

    /// Nearest-preceding lookup (see `LoadedSymbolMap.symbol(at:)`); nil for
    /// an unknown/unparseable UUID or a missing map.
    func symbol(binaryUUID: String, offset: UInt64) -> String? {
        guard let key = UUID(uuidString: binaryUUID)?.uuidString else { return nil }
        return maps[key]?.symbol(at: offset)
    }
}

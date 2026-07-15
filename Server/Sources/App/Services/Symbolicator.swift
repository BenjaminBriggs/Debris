import Fluent
import Foundation
import SQLKit

/// Per-request symbol lookup for crash detail: loads only the symbol maps
/// whose binary UUIDs actually appear in the crash being rendered, then
/// resolves each frame offset to the nearest preceding symbol start. Nothing
/// is precomputed at ingest; unsymbolicated frames fall back to today's
/// binary+offset rendering.
struct Symbolicator {
    /// Normalized binary UUID → symbols sorted ascending by offset.
    private let maps: [String: [(offset: UInt64, name: String)]]

    private init(maps: [String: [(offset: UInt64, name: String)]]) {
        self.maps = maps
    }

    /// Loads the maps for the given UUIDs in one query. A stored map whose
    /// jsonb doesn't decode is treated as absent (logged, never fatal) so a
    /// corrupt row can't break the crash-detail page.
    static func load(appID: UUID, binaryUUIDs: Set<String>, on db: Database) async throws -> Symbolicator {
        let normalized = Set(binaryUUIDs.compactMap { UUID(uuidString: $0)?.uuidString })
        guard normalized.isEmpty == false, let sql = db as? SQLDatabase else {
            return Symbolicator(maps: [:])
        }

        struct Row: Codable {
            let binaryUUID: String
            let symbolsJSON: String

            enum CodingKeys: String, CodingKey {
                case binaryUUID = "binary_uuid"
                case symbolsJSON = "symbols_json"
            }
        }
        // symbols::text keeps the decode out of Fluent's row decoding, so one
        // corrupt map is skippable instead of failing the whole fetch.
        let rows = try await sql.raw(
            """
            SELECT binary_uuid, symbols::text AS symbols_json
            FROM symbol_maps
            WHERE app_id = \(bind: appID) AND binary_uuid IN (\(binds: Array(normalized)))
            """
        ).all(decoding: Row.self)

        let decoder = JSONDecoder()
        var maps: [String: [(offset: UInt64, name: String)]] = [:]
        for row in rows {
            do {
                let entries = try decoder.decode([SymbolEntry].self, from: Data(row.symbolsJSON.utf8))
                maps[row.binaryUUID] = entries
                    .map { (offset: $0.offset, name: $0.name) }
                    .sorted { $0.offset < $1.offset }
            } catch {
                db.logger.warning("Skipping undecodable symbol map for binary \(row.binaryUUID)")
            }
        }
        return Symbolicator(maps: maps)
    }

    /// Whether a map is loaded for the UUID — crash detail uses this to name
    /// exactly which of the crash's binaries lack uploaded symbol maps.
    func hasMap(binaryUUID: String) -> Bool {
        guard let key = UUID(uuidString: binaryUUID)?.uuidString else { return false }
        return maps[key] != nil
    }

    /// Nearest-preceding lookup: the symbol with the largest start offset
    /// `<= offset`. Offsets past the last symbol resolve to the last symbol
    /// (nearest-preceding by definition); nil for an unknown/unparseable UUID,
    /// a missing map, or an offset before the first symbol.
    func symbol(binaryUUID: String, offset: UInt64) -> String? {
        guard
            let key = UUID(uuidString: binaryUUID)?.uuidString,
            let symbols = maps[key],
            let first = symbols.first, offset >= first.offset
        else {
            return nil
        }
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

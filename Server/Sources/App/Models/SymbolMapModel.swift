import Fluent
import Vapor

/// One binary's symbol map, uploaded by `debris-symbols` and keyed by the
/// Mach-O UUID that MetricKit reports per frame. `created_on` is deliberately
/// day-coarse (privacy invariant: no sub-day timestamps anywhere), and the
/// payload contains only build artifacts — UUIDs, offsets, symbol names —
/// nothing user-identifying.
final class SymbolMapModel: Model, @unchecked Sendable {
    static let schema = "symbol_maps"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "app_id")
    var app: AppModel

    /// Canonical uppercase dashed UUID string (`Foundation.UUID().uuidString`),
    /// matching MetricKit's `binaryUUID` after the same normalization.
    @Field(key: "binary_uuid")
    var binaryUUID: String

    @Field(key: "binary_name")
    var binaryName: String

    @Field(key: "app_version")
    var appVersion: String

    @Field(key: "build_number")
    var buildNumber: String

    /// Sorted ascending by offset; stored as a jsonb array of [offset, name].
    @Field(key: "symbols")
    var symbols: [SymbolEntry]

    @Field(key: "created_on")
    var createdOn: Date

    init() {}
}

/// One symbol: its offset into the binary's `__TEXT` segment plus its name.
/// Codes as a two-element array `[offset, name]` — the wire and jsonb form.
/// The offset is decoded as `UInt64` from an unkeyed container so exact
/// integers above 2^53 never pass through a `Double`.
struct SymbolEntry: Codable, Equatable, Sendable {
    let offset: UInt64
    let name: String

    init(offset: UInt64, name: String) {
        self.offset = offset
        self.name = name
    }

    init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        self.offset = try container.decode(UInt64.self)
        self.name = try container.decode(String.self)
        guard container.isAtEnd else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Symbol entry must be exactly [offset, name]"
            ))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(offset)
        try container.encode(name)
    }
}

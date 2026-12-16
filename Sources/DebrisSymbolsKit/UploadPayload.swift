import Foundation

/// Local `Codable` types mirroring the `POST /api/v1/symbols` contract.
///
/// The contract is implemented independently on both sides (CLI and server) —
/// there is deliberately no shared Swift type in `DebrisModels`.
public struct SymbolUploadPayload: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var appVersion: String
    public var buildNumber: String
    public var symbolMaps: [SymbolMap]

    public init(
        schemaVersion: Int = SymbolUploadLimits.schemaVersion,
        appVersion: String,
        buildNumber: String,
        symbolMaps: [SymbolMap]
    ) {
        self.schemaVersion = schemaVersion
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.symbolMaps = symbolMaps
    }
}

/// One binary slice's symbols, keyed by the slice's Mach-O UUID.
public struct SymbolMap: Codable, Equatable, Sendable {
    /// Canonical dashed UUID string, uppercase — matches MetricKit's
    /// `binaryUUID` after `Foundation.UUID` normalization on the server.
    public var binaryUUID: String
    public var binaryName: String
    /// Strictly ascending by offset.
    public var symbols: [Symbol]
    /// End of `__TEXT,__text`, on the same vmaddr-relative basis as the
    /// offsets: the server resolves nothing at or past it, instead of
    /// naming every out-of-range frame after the last symbol. Omitted from
    /// the wire when unknown.
    public var textSectionEnd: UInt64?

    public init(binaryUUID: String, binaryName: String, symbols: [Symbol], textSectionEnd: UInt64? = nil) {
        self.binaryUUID = binaryUUID
        self.binaryName = binaryName
        self.symbols = symbols
        self.textSectionEnd = textSectionEnd
    }
}

/// One symbol, serialized as a two-element JSON array `[offset, name]`.
///
/// The offset is encoded via an unkeyed container as `UInt64` so it serializes
/// as an exact JSON integer — offsets can exceed 2^53, where `Double` would
/// lose precision.
public struct Symbol: Codable, Equatable, Sendable {
    /// Offset into the binary's `__TEXT` segment, matching MetricKit's
    /// `offsetIntoBinaryTextSegment` after vmaddr normalization.
    public var offset: UInt64
    public var name: String

    public init(offset: UInt64, name: String) {
        self.offset = offset
        self.name = name
    }

    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        offset = try container.decode(UInt64.self)
        name = try container.decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(offset)
        try container.encode(name)
    }
}

extension SymbolUploadPayload {
    /// The request body's encoding: sorted keys, slashes unescaped, no
    /// whitespace — the canonical form the report endpoints use too, so the
    /// published `Spec/fixtures/symbols/` bodies match it byte for byte.
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

/// Caps mirroring the server's, enforced client-side so a bad upload fails
/// (or is fixed) before it leaves the machine.
public enum SymbolUploadLimits {
    public static let schemaVersion = 1
    /// Per request; larger uploads are split (see `SymbolUploadPlanner`).
    public static let maxSymbolMaps = 64
    /// Uncompressed JSON per request; a single larger map goes alone.
    public static let maxRequestBytes = 8_000_000
    public static let maxSymbolsPerMap = 500_000
    public static let maxSymbolNameLength = 4096
    public static let binaryNameLength = 1...256
    public static let versionLength = 1...64
}

import Foundation

/// One architecture slice of a Mach-O binary, as reported by
/// `dwarfdump --uuid`.
public struct BinarySlice: Equatable, Sendable {
    public let uuid: UUID
    public let arch: String

    public init(uuid: UUID, arch: String) {
        self.uuid = uuid
        self.arch = arch
    }
}

/// Parses `dwarfdump --uuid` output. One line per slice:
///
///     UUID: 9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB (arm64) /path/to/MyApp
///
/// Malformed lines are skipped. Pure `String -> [BinarySlice]`.
public enum DwarfdumpParser {
    public static func parse(_ output: String) -> [BinarySlice] {
        output.split(whereSeparator: \.isNewline).compactMap(parseLine)
    }

    private static func parseLine(_ line: Substring) -> BinarySlice? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("UUID:") else { return nil }
        let fields = trimmed.dropFirst("UUID:".count)
            .split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 2,
            let uuid = UUID(uuidString: String(fields[0])),
            fields[1].hasPrefix("("), fields[1].hasSuffix(")")
        else { return nil }
        let arch = fields[1].dropFirst().dropLast()
        guard arch.isEmpty == false else { return nil }
        return BinarySlice(uuid: uuid, arch: String(arch))
    }
}

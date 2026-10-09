import Foundation

/// Parses `nm --defined-only -n` output lines:
///
///     0000000100003f10 T _main
///
/// Keeps text symbols only (`T` external / `t` local), drops addresses below
/// the `__TEXT` vmaddr, subtracts the vmaddr so offsets match MetricKit's
/// `offsetIntoBinaryTextSegment`, dedupes equal offsets (external `T` wins
/// over local `t`, else first occurrence), and returns offsets sorted
/// strictly ascending.
///
/// Names may contain spaces (`+[Model description]`), so only the first two
/// whitespace-separated fields are structural.
public enum NMParser {
    public static func parse(_ output: String, textSegmentVMAddr: UInt64) -> [Symbol] {
        var byOffset: [UInt64: (name: String, isExternal: Bool)] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(
                separator: " ", maxSplits: 2, omittingEmptySubsequences: true
            )
            guard fields.count == 3,
                let address = UInt64(fields[0], radix: 16),
                fields[1].count == 1
            else { continue }  // undefined symbols have no address; headers etc.
            let type = fields[1]
            guard type == "T" || type == "t" else { continue }
            guard address >= textSegmentVMAddr else { continue }
            let name = String(fields[2])
            guard name.isEmpty == false else { continue }

            let offset = address - textSegmentVMAddr
            let isExternal = type == "T"
            if let existing = byOffset[offset] {
                if isExternal && existing.isExternal == false {
                    byOffset[offset] = (name, isExternal)
                }
            } else {
                byOffset[offset] = (name, isExternal)
            }
        }
        return byOffset
            .sorted { $0.key < $1.key }
            .map { Symbol(offset: $0.key, name: $0.value.name) }
    }

    /// Whether any local (`t`) text symbol is present. A stripped release
    /// binary keeps only a handful of exported `T` symbols (`_main`,
    /// `__mh_execute_header`); mapped, it would label every frame with the
    /// nearest of those.
    public static func hasLocalTextSymbols(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            return fields.count == 3 && fields[1] == "t" && UInt64(fields[0], radix: 16) != nil
        }
    }
}

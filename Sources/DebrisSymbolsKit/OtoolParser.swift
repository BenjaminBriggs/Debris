import Foundation

/// Extracts the `__TEXT` segment's `vmaddr` from `otool -l -arch <arch>`
/// output.
///
/// Rationale: `nm` prints absolute link-time vmaddrs while MetricKit's
/// `offsetIntoBinaryTextSegment` is relative to the `__TEXT` segment start
/// (0x100000000 for arm64 executables, 0 for dylibs), so every symbol address
/// is normalized as `address − vmaddr`. Reading the vmaddr is still a
/// shell-out to an Apple tool; no Mach-O parsing happens in Swift.
///
/// The relevant load command looks like:
///
///     Load command 1
///           cmd LC_SEGMENT_64
///       cmdsize 552
///       segname __TEXT
///        vmaddr 0x0000000100000000
///
/// Other segments (`__PAGEZERO`, `__DATA`, ...) are ignored.
public enum OtoolParser {
    public static func textSegmentVMAddr(_ output: String) -> UInt64? {
        var inSegment64 = false
        var inTextSegment = false
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("cmd ") {
                inSegment64 = trimmed == "cmd LC_SEGMENT_64"
                inTextSegment = false
            } else if inSegment64, trimmed.hasPrefix("segname ") {
                inTextSegment = trimmed == "segname __TEXT"
            } else if inTextSegment, trimmed.hasPrefix("vmaddr ") {
                let value = trimmed.dropFirst("vmaddr ".count)
                    .trimmingCharacters(in: .whitespaces)
                let hex = value.hasPrefix("0x") ? String(value.dropFirst(2)) : value
                return UInt64(hex, radix: 16)
            }
        }
        return nil
    }

    /// The end of the `__TEXT,__text` section (`addr + size`), relative to
    /// `textSegmentVMAddr` — the same basis as symbol offsets. Lookups past
    /// it resolve to nothing rather than to the last symbol. The section
    /// block follows its segment's load command:
    ///
    ///     Section
    ///       sectname __text
    ///        segname __TEXT
    ///           addr 0x0000000100003e50
    ///           size 0x0000000000000400
    public static func textSectionEnd(_ output: String, textSegmentVMAddr: UInt64) -> UInt64? {
        var inSection = false
        var sectionName: String?
        var segmentName: String?
        var address: UInt64?
        var size: UInt64?

        func textSectionEnd() -> UInt64? {
            guard sectionName == "__text", segmentName == "__TEXT",
                  let address, let size, address >= textSegmentVMAddr
            else { return nil }
            let (end, overflow) = address.addingReportingOverflow(size)
            return overflow ? nil : end - textSegmentVMAddr
        }

        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "Section" || trimmed.hasPrefix("Load command") {
                if let end = textSectionEnd() { return end }
                inSection = trimmed == "Section"
                sectionName = nil
                segmentName = nil
                address = nil
                size = nil
                continue
            }
            guard inSection else { continue }
            let fields = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard fields.count == 2 else { continue }
            let value = fields[1].trimmingCharacters(in: .whitespaces)
            switch fields[0] {
            case "sectname": sectionName = value
            case "segname": segmentName = value
            case "addr": address = hex(value)
            case "size": size = hex(value)
            default: break
            }
        }
        return textSectionEnd()
    }

    private static func hex(_ value: String) -> UInt64? {
        UInt64(value.hasPrefix("0x") ? String(value.dropFirst(2)) : value, radix: 16)
    }
}

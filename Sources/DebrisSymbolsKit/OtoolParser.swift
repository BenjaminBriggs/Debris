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
}

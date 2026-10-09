/// MetricKit's `virtualMemoryRegionInfo` is free-form OS text: a summary
/// line ("0 is not in any region.", "0x… is in 0x…-0x…") followed by a
/// region table of mapped addresses and file-path tails. Shared-cache
/// addresses are the per-boot shared-cache slide — identical in every app
/// on the device until reboot — so they would link installs across apps and
/// token epochs.
///
/// Only the summary line is kept, with every number of 1 MiB or more
/// replaced. What triage needs survives: whether the address was mapped,
/// and small null-pointer offsets (`0x10`).
enum VMRegionInfo {
    static let redactionThreshold: UInt64 = 1 << 20

    static func redacted(_ info: String?) -> String? {
        guard let info,
              let line = info.split(whereSeparator: \.isNewline).first?
                .trimmingCharacters(in: .whitespaces),
              line.isEmpty == false
        else { return nil }
        return line.replacing(/0[xX][0-9a-fA-F]+|[0-9]+/) { match -> String in
            let token = match.output
            let value = token.lowercased().hasPrefix("0x")
                ? UInt64(token.dropFirst(2), radix: 16)
                : UInt64(token)
            guard let value, value < redactionThreshold else { return "<redacted>" }
            return String(token)
        }
    }
}

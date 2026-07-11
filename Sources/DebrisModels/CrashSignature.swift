import Foundation

/// Deterministic grouping key for a diagnostic: SHA-256 over the exception
/// identity and the top frames of the attributed stack.
///
/// Computed by the server at ingest (it owns grouping and can re-group by
/// re-running over stored JSON), but lives in the shared package so both sides
/// agree and it is tested once. Uses a self-contained SHA-256 so the package
/// stays dependency-free and works on Linux, where CryptoKit is unavailable.
public enum CrashSignature {
    public static let frameCount = 8

    /// Returns nil when there is no stack to group on.
    ///
    /// Formula-compatible with wire schema v1 by construction: the component
    /// string is byte-identical for an equivalent stack (v1 read `binaryName`
    /// per-frame; v2 reads the same name via the `binaryInfo` map), so equal
    /// crashes hash equally across schema versions.
    public static func compute(for diagnostic: Diagnostic) -> String? {
        // Non-fatals group on identity, not the stack: the developer key when
        // given (stable across releases as call sites move), else the message.
        if diagnostic.kind == .nonFatal {
            guard let identity = diagnostic.nonFatalKey ?? diagnostic.nonFatalMessage else {
                return nil
            }
            let digest = SHA256.hash(Array("nonFatal|\(identity)".utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }

        let tree = diagnostic.callStackTree
        guard let thread = tree.attributedThread else { return nil }

        let frames = thread.flattenedFrames.prefix(frameCount)
        guard frames.isEmpty == false else { return nil }

        var components: [String] = [
            diagnostic.kind.rawValue,
            diagnostic.exceptionType.map(String.init) ?? "-",
            diagnostic.signal.map(String.init) ?? "-",
        ]
        components.append(contentsOf: frames.map { frame in
            let name = frame.binaryUUID.flatMap { tree.binaryInfo[$0]?.name }
            return "\(name ?? "?")+\(frame.offsetIntoBinaryTextSegment ?? 0)"
        })

        let digest = SHA256.hash(Array(components.joined(separator: "|").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Minimal pure-Swift SHA-256 (FIPS 180-4). Kept private to this file; exists
/// only so DebrisModels needs no crypto dependency on Linux.
enum SHA256 {
    static func hash(_ message: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [
            0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a,
            0x510e_527f, 0x9b05_688c, 0x1f83_d9ab, 0x5be0_cd19,
        ]
        let k: [UInt32] = [
            0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4, 0xab1c_5ed5,
            0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe, 0x9bdc_06a7, 0xc19b_f174,
            0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f, 0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da,
            0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7, 0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967,
            0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc, 0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85,
            0xa2bf_e8a1, 0xa81a_664b, 0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070,
            0x19a4_c116, 0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
            0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7, 0xc671_78f2,
        ]

        var padded = message
        let bitLength = UInt64(message.count) * 8
        padded.append(0x80)
        while padded.count % 64 != 56 { padded.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift)))
        }

        for chunkStart in stride(from: 0, to: padded.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let base = chunkStart + i * 4
                w[i] = UInt32(padded[base]) << 24 | UInt32(padded[base + 1]) << 16
                    | UInt32(padded[base + 2]) << 8 | UInt32(padded[base + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                (hh, g, f, e, d, c, b, a) = (g, f, e, d &+ temp1, c, b, a, temp1 &+ temp2)
            }
            h = [
                h[0] &+ a, h[1] &+ b, h[2] &+ c, h[3] &+ d,
                h[4] &+ e, h[5] &+ f, h[6] &+ g, h[7] &+ hh,
            ]
        }

        return h.flatMap { word in
            [
                UInt8(truncatingIfNeeded: word >> 24),
                UInt8(truncatingIfNeeded: word >> 16),
                UInt8(truncatingIfNeeded: word >> 8),
                UInt8(truncatingIfNeeded: word),
            ]
        }
    }

    private static func rotr(_ value: UInt32, _ amount: UInt32) -> UInt32 {
        (value >> amount) | (value << (32 - amount))
    }
}

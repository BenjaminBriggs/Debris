import DebrisModels
import Foundation

/// Turns the typed wire callStackTree into renderable per-thread frame rows.
/// `text` is always the raw `binaryName + 0xoffset` — the binary name resolved
/// through the tree's `binaryInfo` map — plus the binary UUID needed to
/// symbolicate offline with dSYMs (atos); `symbol` carries the server-side
/// resolution when a matching symbol map has been uploaded, and stays empty
/// otherwise so the fallback rendering is unchanged.
enum CallStackFormatter {
    struct Thread {
        let title: String
        let attributed: Bool
        let frames: [FrameRow]
    }

    struct FrameRow {
        let index: Int
        let depth: Int
        let text: String
        let binaryUUID: String
        let symbol: String
    }

    /// Symbol lookups use `offset − 1` for every frame that holds a return
    /// address — all but each root (the faulting PC), and every frame when
    /// `allReturnAddresses` (a non-fatal's captured stack is return
    /// addresses throughout). A call that is a function's last instruction
    /// (to `abort`, `__cxa_throw`, a Swift trap) returns to the *next*
    /// function's first byte, so the raw offset named the wrong function.
    /// `text` always shows the raw offset.
    static func threads(
        from tree: CallStackTree,
        allReturnAddresses: Bool = false,
        symbolicate: (String, UInt64) -> String? = { _, _ in nil }
    ) -> [Thread] {
        tree.threads.enumerated().map { threadIndex, thread in
            let attributed = thread.threadAttributed == true
            var rows: [FrameRow] = []

            func walk(_ frame: CallStackTree.Frame, depth: Int) {
                let offset = frame.offsetIntoBinaryTextSegment.map { "0x" + String($0, radix: 16) } ?? "?"
                let name = frame.binaryUUID.flatMap { tree.binaryInfo[$0]?.name }
                let isReturnAddress = allReturnAddresses || depth > 0
                let symbol = frame.binaryUUID.flatMap { uuid in
                    frame.offsetIntoBinaryTextSegment.flatMap { offset in
                        symbolicate(uuid, isReturnAddress && offset > 0 ? offset - 1 : offset)
                    }
                }
                rows.append(
                    FrameRow(
                        index: rows.count,
                        depth: depth,
                        text: "\(name ?? "<unknown>") + \(offset)",
                        binaryUUID: frame.binaryUUID ?? "",
                        symbol: symbol ?? ""
                    )
                )
                for sub in frame.subFrames ?? [] {
                    walk(sub, depth: depth + 1)
                }
            }
            for root in thread.rootFrames {
                walk(root, depth: 0)
            }

            return Thread(
                title: attributed ? "Thread \(threadIndex) (attributed)" : "Thread \(threadIndex)",
                attributed: attributed,
                frames: rows
            )
        }
    }
}

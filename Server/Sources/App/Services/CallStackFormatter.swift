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

    static func threads(
        from tree: CallStackTree,
        symbolicate: (String, UInt64) -> String? = { _, _ in nil }
    ) -> [Thread] {
        tree.threads.enumerated().map { threadIndex, thread in
            let attributed = thread.threadAttributed == true
            var rows: [FrameRow] = []

            func walk(_ frame: CallStackTree.Frame, depth: Int) {
                let offset = frame.offsetIntoBinaryTextSegment.map { "0x" + String($0, radix: 16) } ?? "?"
                let name = frame.binaryUUID.flatMap { tree.binaryInfo[$0]?.name }
                let symbol = frame.binaryUUID.flatMap { uuid in
                    frame.offsetIntoBinaryTextSegment.flatMap { symbolicate(uuid, $0) }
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

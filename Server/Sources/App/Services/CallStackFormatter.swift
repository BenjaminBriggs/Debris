import DebrisModels
import Foundation

/// Turns the raw callStackTree JSON into renderable per-thread frame rows.
/// Frames are unsymbolicated by design: `binaryName + 0xoffset` plus the
/// binary UUID needed to symbolicate offline with dSYMs (atos).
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
    }

    static func threads(from callStackTree: JSONValue) -> [Thread] {
        guard let tree = CallStackTree(jsonValue: callStackTree), let stacks = tree.callStacks else {
            return []
        }
        return stacks.enumerated().map { stackIndex, stack in
            let attributed = stack.threadAttributed == true
            var rows: [FrameRow] = []

            func walk(_ frame: CallStackTree.Frame, depth: Int) {
                let offset = frame.offsetIntoBinaryTextSegment.map { "0x" + String($0, radix: 16) } ?? "?"
                rows.append(
                    FrameRow(
                        index: rows.count,
                        depth: depth,
                        text: "\(frame.binaryName ?? "<unknown>") + \(offset)",
                        binaryUUID: frame.binaryUUID ?? ""
                    )
                )
                for sub in frame.subFrames ?? [] {
                    walk(sub, depth: depth + 1)
                }
            }
            for root in stack.callStackRootFrames ?? [] {
                walk(root, depth: 0)
            }

            return Thread(
                title: attributed ? "Thread \(stackIndex) (attributed)" : "Thread \(stackIndex)",
                attributed: attributed,
                frames: rows
            )
        }
    }
}

import Foundation

/// The wire representation of a diagnostic's call stacks: a strict Codable
/// mirror of MetricKit 27's typed `CallStackTree`.
///
/// These are *our* wire keys — the SDK mapper converts MetricKit's structs to
/// this shape struct-to-struct, so Apple's Codable key names never reach the
/// wire. Binary metadata is deduplicated into `binaryInfo`, keyed by the
/// canonical uppercase UUID string each frame references via `binaryUUID`.
public struct CallStackTree: Codable, Sendable, Equatable {
    public var callStackPerThread: Bool
    public var threads: [Thread]
    /// Keyed by canonical uppercase UUID string; deduplicated binary metadata.
    public var binaryInfo: [String: BinaryInfo]

    public init(
        callStackPerThread: Bool,
        threads: [Thread],
        binaryInfo: [String: BinaryInfo]
    ) {
        self.callStackPerThread = callStackPerThread
        self.threads = threads
        self.binaryInfo = binaryInfo
    }

    public struct Thread: Codable, Sendable, Equatable {
        public var threadAttributed: Bool?
        public var rootFrames: [Frame]

        public init(threadAttributed: Bool? = nil, rootFrames: [Frame]) {
            self.threadAttributed = threadAttributed
            self.rootFrames = rootFrames
        }
    }

    public struct Frame: Codable, Sendable, Equatable {
        /// Canonical uppercase UUID string; the key into `binaryInfo`.
        public var binaryUUID: String?
        public var address: UInt64?
        public var offsetIntoBinaryTextSegment: UInt64?
        public var sampleCount: Int?
        /// nil ≡ leaf; omitted from the wire when empty.
        public var subFrames: [Frame]?

        public init(
            binaryUUID: String? = nil,
            address: UInt64? = nil,
            offsetIntoBinaryTextSegment: UInt64? = nil,
            sampleCount: Int? = nil,
            subFrames: [Frame]? = nil
        ) {
            self.binaryUUID = binaryUUID
            self.address = address
            self.offsetIntoBinaryTextSegment = offsetIntoBinaryTextSegment
            self.sampleCount = sampleCount
            self.subFrames = subFrames
        }
    }

    public struct BinaryInfo: Codable, Sendable, Equatable {
        public var name: String  // uuid lives in the map key only

        public init(name: String) {
            self.name = name
        }
    }

    /// The crashed/attributed thread if marked, else the first thread.
    public var attributedThread: Thread? {
        threads.first { $0.threadAttributed == true } ?? threads.first
    }
}

extension CallStackTree.Frame {
    /// Frames flattened depth-first following `subFrames`; MetricKit nests one
    /// sub-frame per level for call stacks.
    public var flattened: [CallStackTree.Frame] {
        var result: [CallStackTree.Frame] = []
        var stack: [CallStackTree.Frame] = [self]
        while let frame = stack.popLast() {
            result.append(frame)
            stack.append(contentsOf: (frame.subFrames ?? []).reversed())
        }
        return result
    }
}

extension CallStackTree.Thread {
    public var flattenedFrames: [CallStackTree.Frame] {
        rootFrames.flatMap(\.flattened)
    }
}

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

    /// On the wire a thread's frames are a flat pre-order list, each entry
    /// carrying its `depth` (roots are 0), rather than nested `subFrames`
    /// objects. Nesting cost two coder levels per frame: Foundation's coders
    /// refuse past 512 levels and overflow a 512 KB cooperative-thread stack
    /// long before that, so a deep crash stack failed to encode and was
    /// silently dropped. The flat form encodes and decodes iteratively at any
    /// depth; in memory the tree keeps its nested `rootFrames` shape.
    ///
    /// Decoding rejects depths past `Limits.maxDepth`: the in-memory tree is
    /// released recursively, so an untrusted 100k-deep list would otherwise
    /// overflow the stack of whatever decoded it.
    public struct Thread: Codable, Sendable, Equatable {
        public var threadAttributed: Bool?
        public var rootFrames: [Frame]

        public init(threadAttributed: Bool? = nil, rootFrames: [Frame]) {
            self.threadAttributed = threadAttributed
            self.rootFrames = rootFrames
        }

        private enum CodingKeys: String, CodingKey {
            case threadAttributed, frames
        }

        /// One frame of the flat wire list.
        private struct FlatFrame: Codable {
            var depth: Int
            var binaryUUID: String?
            var offsetIntoBinaryTextSegment: UInt64?
            var sampleCount: Int?
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            threadAttributed = try container.decodeIfPresent(Bool.self, forKey: .threadAttributed)
            let flat = try container.decode([FlatFrame].self, forKey: .frames)
            guard let frames = Self.rebuild(flat) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .frames, in: container,
                    debugDescription: "frame depths must start at 0, grow by at most 1, "
                        + "and stay below \(Limits.maxDepth)"
                )
            }
            rootFrames = frames
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(threadAttributed, forKey: .threadAttributed)
            try container.encode(Self.flatten(rootFrames), forKey: .frames)
        }

        private static func flatten(_ roots: [Frame]) -> [FlatFrame] {
            var result: [FlatFrame] = []
            var stack: [(frame: Frame, depth: Int)] = roots.reversed().map { ($0, 0) }
            while let (frame, depth) = stack.popLast() {
                result.append(FlatFrame(
                    depth: depth,
                    binaryUUID: frame.binaryUUID,
                    offsetIntoBinaryTextSegment: frame.offsetIntoBinaryTextSegment,
                    sampleCount: frame.sampleCount
                ))
                stack.append(contentsOf: (frame.subFrames ?? []).reversed().map { ($0, depth + 1) })
            }
            return result
        }

        /// Inverse of `flatten`; nil when the depths don't describe a forest
        /// no deeper than `Limits.maxDepth`.
        private static func rebuild(_ flat: [FlatFrame]) -> [Frame]? {
            var path: [Int] = []  // indices from a root down to the previous frame
            var children = [[Int]](repeating: [], count: flat.count)
            var roots: [Int] = []
            for (index, frame) in flat.enumerated() {
                guard frame.depth >= 0, frame.depth <= path.count, frame.depth < Limits.maxDepth
                else { return nil }
                path.removeLast(path.count - frame.depth)
                if let parent = path.last {
                    children[parent].append(index)
                } else {
                    roots.append(index)
                }
                path.append(index)
            }
            // Reverse pre-order visits every child before its parent.
            var built = [Frame?](repeating: nil, count: flat.count)
            for index in flat.indices.reversed() {
                let subFrames = children[index].compactMap { built[$0] }
                for child in children[index] { built[child] = nil }
                let frame = flat[index]
                built[index] = Frame(
                    binaryUUID: frame.binaryUUID,
                    offsetIntoBinaryTextSegment: frame.offsetIntoBinaryTextSegment,
                    sampleCount: frame.sampleCount,
                    subFrames: subFrames.isEmpty ? nil : subFrames
                )
            }
            return roots.compactMap { built[$0] }
        }
    }

    /// No absolute `address`: for shared-cache frames, `address − offset` is
    /// the per-boot shared-cache slide, identical in every app on the device
    /// until reboot — a cross-app, cross-token-epoch linker. Symbolication
    /// needs only the binary UUID and the offset into its __TEXT.
    public struct Frame: Sendable, Equatable {
        /// Canonical uppercase UUID string; the key into `binaryInfo`.
        public var binaryUUID: String?
        public var offsetIntoBinaryTextSegment: UInt64?
        public var sampleCount: Int?
        /// nil ≡ leaf. Not a wire key: nesting is carried by the thread's
        /// flat list (see `Thread`).
        public var subFrames: [Frame]?

        public init(
            binaryUUID: String? = nil,
            offsetIntoBinaryTextSegment: UInt64? = nil,
            sampleCount: Int? = nil,
            subFrames: [Frame]? = nil
        ) {
            self.binaryUUID = binaryUUID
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

// MARK: - Wire limits

extension CallStackTree {
    /// Caps shared by both ends of the wire: the SDK trims every tree to
    /// them before queueing (`limited()`), the server rejects trees over them
    /// (`exceedsLimits`). One definition, so a conforming SDK can never have
    /// a report rejected for its shape.
    public enum Limits {
        /// Deepest `subFrames` chain kept. The wire is flat, but the in-memory
        /// tree is still walked recursively (synthesized `==`, deinit), so
        /// depth stays bounded. Trimming keeps the innermost frames — the
        /// root is the crash site.
        public static let maxDepth = 200
        /// Frames across all threads.
        public static let maxFrames = 10_000
        public static let maxThreads = 256
        public static let maxBinaries = 2_000
        /// Binary basenames longer than this are truncated.
        public static let maxBinaryNameLength = 256
    }

    /// Total frames across all threads (iterative; safe on any depth).
    public var frameCount: Int {
        var count = 0
        var stack = threads.flatMap(\.rootFrames)
        while let frame = stack.popLast() {
            count += 1
            stack.append(contentsOf: frame.subFrames ?? [])
        }
        return count
    }

    /// Deepest `subFrames` chain, counting a root frame as depth 1
    /// (iterative; safe on any depth).
    public var depth: Int {
        var deepest = 0
        var stack = threads.flatMap(\.rootFrames).map { ($0, 1) }
        while let (frame, level) = stack.popLast() {
            deepest = max(deepest, level)
            stack.append(contentsOf: (frame.subFrames ?? []).map { ($0, level + 1) })
        }
        return deepest
    }

    /// True when any cap in `Limits` is exceeded — the server's 422 test.
    public var exceedsLimits: Bool {
        threads.count > Limits.maxThreads
            || binaryInfo.count > Limits.maxBinaries
            || binaryInfo.values.contains { $0.name.count > Limits.maxBinaryNameLength }
            || depth > Limits.maxDepth
            || frameCount > Limits.maxFrames
    }

    /// A copy trimmed to `Limits`. The attributed thread is budgeted first so
    /// the crash site always survives; other threads keep their order and
    /// take what frame budget remains (a thread left with no frames is
    /// dropped). Chains are cut at `maxDepth`, keeping the innermost frames.
    /// `binaryInfo` is pruned to the UUIDs still referenced.
    public func limited() -> CallStackTree {
        var budget = Limits.maxFrames
        let attributedIndex = threads.firstIndex { $0.threadAttributed == true }
            ?? (threads.isEmpty ? nil : 0)
        var order = Array(threads.indices)
        if let attributedIndex {
            order.remove(at: attributedIndex)
            order.insert(attributedIndex, at: 0)
        }

        var kept: [Int: Thread] = [:]
        for index in order.prefix(Limits.maxThreads) {
            guard budget > 0 else { break }
            var thread = threads[index]
            thread.rootFrames = Self.trim(thread.rootFrames, depth: 1, budget: &budget)
            if thread.rootFrames.isEmpty == false || index == attributedIndex {
                kept[index] = thread
            }
        }
        let keptThreads = threads.indices.compactMap { kept[$0] }

        var referenced = Set<String>()
        var stack = keptThreads.flatMap(\.rootFrames)
        while let frame = stack.popLast() {
            if let uuid = frame.binaryUUID { referenced.insert(uuid) }
            stack.append(contentsOf: frame.subFrames ?? [])
        }
        var info: [String: BinaryInfo] = [:]
        for uuid in referenced.sorted().prefix(Limits.maxBinaries) {
            guard let binary = binaryInfo[uuid] else { continue }
            info[uuid] = BinaryInfo(name: binary.name.truncated(toScalars: Limits.maxBinaryNameLength))
        }

        return CallStackTree(
            callStackPerThread: callStackPerThread,
            threads: keptThreads,
            binaryInfo: info
        )
    }

    /// Pre-order trim. Recursion is bounded by `maxDepth`, so an arbitrarily
    /// deep input cannot overflow the stack here.
    private static func trim(_ frames: [Frame], depth: Int, budget: inout Int) -> [Frame] {
        var result: [Frame] = []
        for var frame in frames {
            guard budget > 0 else { break }
            budget -= 1
            if depth < Limits.maxDepth, let subFrames = frame.subFrames {
                let trimmed = trim(subFrames, depth: depth + 1, budget: &budget)
                frame.subFrames = trimmed.isEmpty ? nil : trimmed
            } else {
                frame.subFrames = nil
            }
            result.append(frame)
        }
        return result
    }
}

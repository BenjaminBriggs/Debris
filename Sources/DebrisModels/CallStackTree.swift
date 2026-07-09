import Foundation

/// A lenient typed view over MetricKit's `callStackTree` JSON.
///
/// The schema is not API-stable, so every field is optional and unknown fields
/// are ignored: display and grouping degrade gracefully instead of failing.
/// The verbatim JSON in `Diagnostic.callStackTree` remains the source of truth.
public struct CallStackTree: Codable, Sendable, Equatable {
    public var callStacks: [CallStack]?
    public var callStackPerThread: Bool?

    public struct CallStack: Codable, Sendable, Equatable {
        public var threadAttributed: Bool?
        public var callStackRootFrames: [Frame]?
    }

    public struct Frame: Codable, Sendable, Equatable {
        public var binaryUUID: String?
        public var offsetIntoBinaryTextSegment: UInt64?
        public var sampleCount: Int?
        public var binaryName: String?
        public var address: UInt64?
        public var subFrames: [Frame]?
    }

    public init?(jsonValue: JSONValue) {
        guard
            let data = try? jsonValue.encodedData(),
            let tree = try? JSONDecoder().decode(CallStackTree.self, from: data)
        else { return nil }
        self = tree
    }

    /// The crashed/attributed stack if marked, else the first stack.
    public var attributedCallStack: CallStack? {
        guard let callStacks else { return nil }
        return callStacks.first { $0.threadAttributed == true } ?? callStacks.first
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

extension CallStackTree.CallStack {
    public var flattenedFrames: [CallStackTree.Frame] {
        (callStackRootFrames ?? []).flatMap(\.flattened)
    }
}

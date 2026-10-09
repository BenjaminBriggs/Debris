import Foundation
import Testing

@testable import DebrisModels

@Suite struct CallStackLimitsTests {
    typealias Limits = CallStackTree.Limits

    /// A single-thread chain `depth` frames deep; frame i has offset i, so the
    /// root (innermost, the crash site) is offset 0.
    static func chain(depth: Int, uuid: String = Fixture.demoAppUUID) -> CallStackTree.Thread {
        var frame: CallStackTree.Frame?
        for offset in (0..<depth).reversed() {
            frame = CallStackTree.Frame(
                binaryUUID: uuid,
                offsetIntoBinaryTextSegment: UInt64(offset),
                sampleCount: 1,
                subFrames: frame.map { [$0] }
            )
        }
        return CallStackTree.Thread(threadAttributed: true, rootFrames: frame.map { [$0] } ?? [])
    }

    static func tree(_ threads: [CallStackTree.Thread], names: [String: String]? = nil) -> CallStackTree {
        CallStackTree(
            callStackPerThread: true,
            threads: threads,
            binaryInfo: (names ?? [Fixture.demoAppUUID: "DemoApp"]).mapValues { .init(name: $0) }
        )
    }

    @Test func deepChainIsCutToMaxDepthKeepingTheInnermostFrames() throws {
        let deep = Self.tree([Self.chain(depth: 1_000)])
        #expect(deep.depth == 1_000)
        #expect(deep.exceedsLimits)

        let limited = deep.limited()
        #expect(limited.depth == Limits.maxDepth)
        #expect(limited.exceedsLimits == false)
        let frames = try #require(limited.attributedThread).flattenedFrames
        #expect(frames.first?.offsetIntoBinaryTextSegment == 0)  // crash site kept
        #expect(frames.last?.offsetIntoBinaryTextSegment == UInt64(Limits.maxDepth - 1))
        #expect(frames.last?.subFrames == nil)
    }

    /// Runs on a Swift Testing (cooperative, 512 KB stack) thread — the same
    /// kind the SDK's queue actors encode on.
    @Test func limitedTreeSurvivesTheFullBatchEnvelope() throws {
        var report = Fixture.crashReport()
        report.diagnostics[0].callStackTree = Self.tree([Self.chain(depth: 1_000)]).limited()
        let submission = CrashReportSubmission(reports: [report])

        let data = try CrashReportCoding.encoder().encode(submission)
        let decoded = try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data)
        #expect(decoded == submission)
    }

    /// The flat wire keeps coder nesting constant however deep the stack —
    /// a nested encoding failed past ~250 frames and dropped the crash.
    @Test func wireNestingIsIndependentOfStackDepth() throws {
        var report = Fixture.crashReport()
        report.diagnostics[0].callStackTree = Self.tree([Self.chain(depth: 1_000)])
        let data = try CrashReportCoding.encoder().encode(CrashReportSubmission(reports: [report]))

        var nesting = 0
        var deepest = 0
        for byte in data {
            if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") { nesting += 1 }
            if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") { nesting -= 1 }
            deepest = max(deepest, nesting)
        }
        #expect(deepest < 16)
    }

    /// Server side: an untrusted over-deep list is refused while decoding,
    /// before a recursively-released tree can be built from it.
    @Test func overDeepTreeIsRejectedAtDecode() throws {
        var report = Fixture.crashReport()
        report.diagnostics[0].callStackTree = Self.tree([Self.chain(depth: Limits.maxDepth + 1)])
        let data = try CrashReportCoding.encoder().encode(CrashReportSubmission(reports: [report]))
        #expect(throws: DecodingError.self) {
            try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data)
        }
    }

    @Test func frameBudgetKeepsTheAttributedThreadFirst() throws {
        var threads = (0..<300).map { _ in
            var thread = Self.chain(depth: 100)
            thread.threadAttributed = false
            return thread
        }
        threads[299].threadAttributed = true  // last, but must survive
        let big = Self.tree(threads)
        #expect(big.frameCount == 30_000)
        #expect(big.exceedsLimits)

        let limited = big.limited()
        #expect(limited.exceedsLimits == false)
        #expect(limited.frameCount == Limits.maxFrames)
        #expect(limited.threads.count == Limits.maxFrames / 100)
        #expect(limited.threads.last?.threadAttributed == true)  // original order kept
        #expect(limited.attributedThread?.flattenedFrames.count == 100)
    }

    @Test func threadCountIsCapped() {
        let many = Self.tree((0..<400).map { _ in Self.chain(depth: 1) })
        #expect(many.exceedsLimits)
        #expect(many.limited().threads.count == Limits.maxThreads)
    }

    @Test func binaryInfoIsPrunedAndNamesTruncated() {
        let longName = String(repeating: "x", count: 1_000)
        let tree = Self.tree(
            [Self.chain(depth: 3)],
            names: [Fixture.demoAppUUID: longName, Fixture.uiKitUUID: "Unreferenced"]
        )
        #expect(tree.exceedsLimits)

        let limited = tree.limited()
        #expect(limited.binaryInfo.keys.sorted() == [Fixture.demoAppUUID])
        #expect(limited.binaryInfo[Fixture.demoAppUUID]?.name.count == Limits.maxBinaryNameLength)
        #expect(limited.exceedsLimits == false)
    }

    @Test func treeWithinLimitsIsUnchanged() {
        let tree = Fixture.callStackTree()
        #expect(tree.exceedsLimits == false)
        #expect(tree.limited() == tree)
    }
}

import DebrisModels
import Foundation
import Testing

@testable import Debris

struct StackCaptureTests {
    @Test func capturedTreeResolvesFramesToBinaries() {
        let tree = StackCapture.currentTree(droppingFirst: 0)
        let thread = try! #require(tree.attributedThread)
        #expect(thread.threadAttributed == true)
        let frames = thread.flattenedFrames
        #expect(frames.count > 3)

        // Frames within loaded images carry a canonical binary UUID and an
        // offset into that image's __TEXT — the shape symbol maps key on.
        let resolved = frames.filter { $0.binaryUUID != nil }
        #expect(resolved.isEmpty == false)
        for frame in resolved {
            let uuid = frame.binaryUUID!
            #expect(uuid == uuid.uppercased())
            #expect(tree.binaryInfo[uuid] != nil)
            #expect(frame.offsetIntoBinaryTextSegment != nil)
            #expect(frame.offsetIntoBinaryTextSegment! < frame.address!)
        }
        // MetricKit nesting: one root frame, single sub-frame chain.
        #expect(thread.rootFrames.count == 1)
    }
}

struct NonFatalReportTests {
    @Test func reportCarriesDayCoarseWindowAndEnvironment() {
        let diagnostic = Diagnostic(
            kind: .nonFatal, nonFatalMessage: "decode failed", callStackTree: TestTrees.empty
        )
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let report = NonFatalReport.report(diagnostic: diagnostic, now: now)
        let day = Calendar(identifier: .gregorian).startOfDay(for: now)
        #expect(report.windowStart == day)
        #expect(report.windowEnd == day)
        #expect(report.deviceModel.isEmpty == false)
        #expect(report.osVersion.isEmpty == false)
        #expect(report.diagnostics == [diagnostic])
        #expect(report.installToken == nil, "token attaches at capture, not build")
    }
}

struct NonFatalSignatureTests {
    @Test func keyDefinesTheGroupAndMessageIsTheFallback() {
        func diagnostic(message: String, key: String?) -> Diagnostic {
            Diagnostic(
                kind: .nonFatal, nonFatalMessage: message, nonFatalKey: key,
                callStackTree: TestTrees.empty
            )
        }
        // Same key groups together regardless of message.
        let a = CrashSignature.compute(for: diagnostic(message: "one", key: "payment"))
        let b = CrashSignature.compute(for: diagnostic(message: "two", key: "payment"))
        #expect(a != nil)
        #expect(a == b)
        // Without a key, the message is the identity.
        let c = CrashSignature.compute(for: diagnostic(message: "one", key: nil))
        let d = CrashSignature.compute(for: diagnostic(message: "one", key: nil))
        let e = CrashSignature.compute(for: diagnostic(message: "two", key: nil))
        #expect(c == d)
        #expect(c != e)
        #expect(a != c)
        // No identity at all: ungrouped, like a stackless crash.
        let bare = Diagnostic(kind: .nonFatal, callStackTree: TestTrees.empty)
        #expect(CrashSignature.compute(for: bare) == nil)
    }
}

private enum TestTrees {
    static let empty = CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:])
}

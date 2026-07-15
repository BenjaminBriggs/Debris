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
    @Test func admissionEnforcesTheGateAndThePerSessionCap() {
        // The non_fatals collect flag gates the API like every other kind.
        #expect(NonFatalReport.admits(captured: 0, collectsNonFatals: false) == false)
        // Under the cap, admitted; at the cap (100), dropped.
        #expect(NonFatalReport.admits(captured: 0, collectsNonFatals: true))
        #expect(NonFatalReport.admits(captured: 99, collectsNonFatals: true))
        #expect(NonFatalReport.admits(captured: 100, collectsNonFatals: true) == false)
        #expect(NonFatalReport.maxPerSession == 100)
    }

    @Test func trimmingCapsEveryFieldDeterministically() {
        let trimmed = NonFatalReport.trimmed(
            message: String(repeating: "m", count: 600),
            key: String(repeating: "k", count: 300),
            context: Dictionary(uniqueKeysWithValues: (0..<30).map {
                (String(format: "key-%02d", $0), String(repeating: "v", count: 300))
            })
        )
        #expect(trimmed.message.count == NonFatalReport.maxMessageLength)
        #expect(trimmed.key?.count == NonFatalReport.maxKeyLength)
        // Sorted-key trimming keeps the FIRST 20 pairs, not a random 20.
        let context = try! #require(trimmed.context)
        #expect(context.count == NonFatalReport.maxContextPairs)
        #expect(context["key-00"] != nil)
        #expect(context["key-29"] == nil)
        #expect(context.values.allSatisfy { $0.count == NonFatalReport.maxContextValueLength })
    }

    @Test func trimmingEdgeCases() {
        // Empty context becomes nil; nil key stays nil; short values pass
        // through untouched.
        let simple = NonFatalReport.trimmed(message: "ok", key: nil, context: [:])
        #expect(simple == NonFatalReport.Trimmed(message: "ok", key: nil, context: nil))

        // Truncated context keys can collide: first (sorted) wins, no crash.
        let long = String(repeating: "a", count: NonFatalReport.maxContextKeyLength)
        let colliding = NonFatalReport.trimmed(
            message: "ok", key: nil,
            context: [long + "1": "first", long + "2": "second"]
        )
        #expect(colliding.context == [long: "first"])
    }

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

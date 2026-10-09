import Foundation
import Testing

@testable import DebrisModels

enum Fixture {
    static func data(_ name: String) throws -> Data {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "json")
        )
        return try Data(contentsOf: url)
    }

    static func submission() throws -> CrashReportSubmission {
        try CrashReportCoding.decoder()
            .decode(CrashReportSubmission.self, from: data("simulated-crash-diagnostic"))
    }

    static let demoAppUUID = "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A"
    static let uiKitUUID = "C3A1B0D2-88F1-3C55-9A0E-EE2B7A1C9F44"
    static let dyldUUID = "D6E7F8A9-1122-3344-5566-77889900AABB"

    /// The same stack as the fixture's attributed thread, built in code.
    static func callStackTree() -> CallStackTree {
        CallStackTree(
            callStackPerThread: true,
            threads: [
                CallStackTree.Thread(
                    threadAttributed: true,
                    rootFrames: [
                        CallStackTree.Frame(
                            binaryUUID: demoAppUUID,
                            offsetIntoBinaryTextSegment: 123,
                            sampleCount: 1,
                            subFrames: [
                                CallStackTree.Frame(
                                    binaryUUID: demoAppUUID,
                                    offsetIntoBinaryTextSegment: 456,
                                    sampleCount: 1,
                                    subFrames: [
                                        CallStackTree.Frame(
                                            binaryUUID: uiKitUUID,
                                            offsetIntoBinaryTextSegment: 789,
                                            sampleCount: 1,
                                            subFrames: [
                                                CallStackTree.Frame(
                                                    binaryUUID: dyldUUID,
                                                    offsetIntoBinaryTextSegment: 1024,
                                                    sampleCount: 1
                                                )
                                            ]
                                        )
                                    ]
                                )
                            ]
                        )
                    ]
                )
            ],
            binaryInfo: [
                demoAppUUID: CallStackTree.BinaryInfo(name: "DemoApp"),
                uiKitUUID: CallStackTree.BinaryInfo(name: "UIKitCore"),
                dyldUUID: CallStackTree.BinaryInfo(name: "libdyld.dylib"),
            ]
        )
    }

    /// A report with every optional field populated (privacy tests rely on
    /// this being maximal: anything excluded here can never be on the wire).
    static func crashReport(reportID: UUID = UUID()) -> CrashReport {
        CrashReport(
            reportID: reportID,
            appBundleID: "com.example.demo",
            appVersion: "1.2.0",
            buildNumber: "42",
            osVersion: "27.0",
            platform: "iOS",
            deviceModel: "iPhone15,3",
            platformArchitecture: "arm64",
            isTestFlightApp: true,
            lowPowerModeEnabled: false,
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [
                Diagnostic(
                    kind: .crash,
                    terminationReason: "Namespace SIGNAL, Code 0xb",
                    terminationCategory: "badAccess",
                    exceptionType: 1,
                    exceptionCode: 0,
                    signal: 11,
                    virtualMemoryRegionInfo: "0 is not in any region.",
                    objcExceptionName: "NSRangeException",
                    objcExceptionClassName: "NSException",
                    callStackTree: callStackTree(),
                    breadcrumbs: [Breadcrumb(sessionOffsetSeconds: 1.5, message: "opened checkout")]
                )
            ]
        )
    }
}

@Suite struct RoundTripTests {
    @Test func submissionRoundTripsLosslessly() throws {
        let submission = CrashReportSubmission(reports: [Fixture.crashReport()])
        #expect(submission.schemaVersion == 2)
        let data = try CrashReportCoding.encoder().encode(submission)
        let decoded = try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data)
        #expect(decoded == submission)
    }

    @Test func fixtureDecodesAndRoundTrips() throws {
        let submission = try Fixture.submission()
        #expect(submission.schemaVersion == 2)

        let report = try #require(submission.reports.first)
        #expect(report.platform == "iOS")
        #expect(report.osVersion == "27.0")
        #expect(report.isTestFlightApp == true)
        #expect(report.lowPowerModeEnabled == false)

        let crash = try #require(report.diagnostics.first)
        #expect(crash.kind == .crash)
        #expect(crash.terminationCategory == "badAccess")
        #expect(crash.exceptionCode == 13_835_058_055_282_163_713)  // > Int64.max
        #expect(crash.callStackTree.threads.count == 2)
        #expect(crash.callStackTree.binaryInfo.count == 4)

        let attributed = try #require(crash.callStackTree.attributedThread)
        #expect(attributed.threadAttributed == true)
        let frames = attributed.flattenedFrames
        #expect(frames.count == 4)
        #expect(frames.first?.offsetIntoBinaryTextSegment == 123)
        #expect(crash.callStackTree.binaryInfo[frames.first?.binaryUUID ?? ""]?.name == "DemoApp")
        #expect(crash.callStackTree.binaryInfo[frames.last?.binaryUUID ?? ""]?.name == "libdyld.dylib")

        let reencoded = try CrashReportCoding.encoder().encode(submission)
        let decoded = try CrashReportCoding.decoder()
            .decode(CrashReportSubmission.self, from: reencoded)
        #expect(decoded == submission)
    }

    @Test func integersAbove2To53SurviveExactly() throws {
        var report = Fixture.crashReport()
        report.diagnostics[0].exceptionCode = UInt64.max
        report.diagnostics[0].callStackTree.threads[0].rootFrames[0]
            .offsetIntoBinaryTextSegment = 0x7FFF_FFFF_FFFF_FFF1

        let submission = CrashReportSubmission(reports: [report])
        let data = try CrashReportCoding.encoder().encode(submission)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("18446744073709551615"))  // UInt64.max, not rounded
        #expect(json.contains("9223372036854775793"))  // 0x7FFF_FFFF_FFFF_FFF1

        let decoded = try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data)
        #expect(decoded == submission)
        #expect(decoded.reports[0].diagnostics[0].exceptionCode == UInt64.max)
        let frame = decoded.reports[0].diagnostics[0].callStackTree.threads[0].rootFrames[0]
        #expect(frame.offsetIntoBinaryTextSegment == 0x7FFF_FFFF_FFFF_FFF1)
    }

    @Test func memoryExceptionKindRoundTrips() throws {
        var report = Fixture.crashReport()
        report.diagnostics = [
            Diagnostic(kind: .memoryException, callStackTree: Fixture.callStackTree())
        ]
        let submission = CrashReportSubmission(reports: [report])
        let data = try CrashReportCoding.encoder().encode(submission)
        let decoded = try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data)
        #expect(decoded == submission)
        #expect(decoded.reports[0].diagnostics[0].kind == .memoryException)
    }

    @Test func datesEncodeAsISO8601() throws {
        let submission = CrashReportSubmission(reports: [Fixture.crashReport()])
        let data = try CrashReportCoding.encoder().encode(submission)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("2025-07-08T18:40:00.000Z"))
    }

    @Test func decoderAcceptsDatesWithoutFractionalSeconds() throws {
        let json = "\"2025-07-08T18:40:00Z\""
        let date = try CrashReportCoding.decoder().decode(Date.self, from: Data(json.utf8))
        #expect(date == Date(timeIntervalSince1970: 1_752_000_000))
    }

    @Test func breadcrumbsRoundTripOnDiagnostics() throws {
        var report = Fixture.crashReport()
        report.diagnostics[0].breadcrumbs = [
            Breadcrumb(sessionOffsetSeconds: 1.5, message: "opened checkout"),
            Breadcrumb(sessionOffsetSeconds: 12.25, message: "tapped pay"),
        ]
        let submission = CrashReportSubmission(reports: [report])
        let data = try CrashReportCoding.encoder().encode(submission)
        let decoded = try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data)
        #expect(decoded == submission)

        // Absent on the wire stays nil (old clients).
        var bareReport = Fixture.crashReport()
        bareReport.diagnostics[0].breadcrumbs = nil
        let bare = try CrashReportCoding.encoder()
            .encode(CrashReportSubmission(reports: [bareReport]))
        let bareDecoded = try CrashReportCoding.decoder()
            .decode(CrashReportSubmission.self, from: bare)
        #expect(bareDecoded.reports[0].diagnostics[0].breadcrumbs == nil)
    }
}

@Suite struct PrivacyExclusionTests {
    /// The wire types simply have no fields for these; encoding a maximal
    /// submission proves nothing sensitive can appear.
    @Test func maximalSubmissionEncodesNoExcludedKeys() throws {
        let submission = CrashReportSubmission(reports: [Fixture.crashReport()])
        let data = try CrashReportCoding.encoder().encode(submission)
        let json = try #require(String(data: data, encoding: .utf8))

        for excluded in [
            "regionFormat",
            "composedMessage",
            "formatString",
            "arguments",
            "signpostData",
            "states",
            "\"pid\"",
            "bundleIdentifier",  // only appBundleID is carried
            "\"address\"",  // absolute addresses expose the shared-cache slide
        ] {
            #expect(json.contains(excluded) == false, "wire must never carry \(excluded)")
        }
    }

    @Test func onlyWallClockValuesAreTheDayCoarseWindowDates() throws {
        let submission = CrashReportSubmission(reports: [Fixture.crashReport()])
        let data = try CrashReportCoding.encoder().encode(submission)
        let json = try #require(String(data: data, encoding: .utf8))

        // Exactly two ISO-8601 timestamps per report: windowStart + windowEnd.
        let isoDates = json.matches(of: /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/)
        #expect(isoDates.count == 2)
        #expect(json.contains("windowStart"))
        #expect(json.contains("windowEnd"))
    }
}

@Suite struct CallStackTreeTests {
    @Test func attributedThreadPrefersMarkedThread() throws {
        let crash = try #require(try Fixture.submission().reports.first?.diagnostics.first)
        let attributed = try #require(crash.callStackTree.attributedThread)
        #expect(attributed.threadAttributed == true)
    }

    @Test func attributedThreadFallsBackToFirst() {
        let tree = CallStackTree(
            callStackPerThread: true,
            threads: [CallStackTree.Thread(rootFrames: [CallStackTree.Frame(offsetIntoBinaryTextSegment: 1)])],
            binaryInfo: [:]
        )
        #expect(tree.attributedThread?.rootFrames.first?.offsetIntoBinaryTextSegment == 1)
    }

    @Test func emptyTreeHasNoAttributedThread() {
        let tree = CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:])
        #expect(tree.attributedThread == nil)
    }

    @Test func flattenedFramesAreDepthFirst() {
        let thread = CallStackTree.Thread(rootFrames: [
            CallStackTree.Frame(offsetIntoBinaryTextSegment: 1, subFrames: [
                CallStackTree.Frame(offsetIntoBinaryTextSegment: 2, subFrames: [CallStackTree.Frame(offsetIntoBinaryTextSegment: 3)]),
                CallStackTree.Frame(offsetIntoBinaryTextSegment: 4),
            ]),
            CallStackTree.Frame(offsetIntoBinaryTextSegment: 5),
        ])
        #expect(thread.flattenedFrames.map(\.offsetIntoBinaryTextSegment) == [1, 2, 3, 4, 5])
    }

    @Test func threadsEncodeFramesAsAFlatDepthList() throws {
        let thread = CallStackTree.Thread(rootFrames: [
            CallStackTree.Frame(offsetIntoBinaryTextSegment: 1, subFrames: [
                CallStackTree.Frame(offsetIntoBinaryTextSegment: 2),
            ]),
            CallStackTree.Frame(offsetIntoBinaryTextSegment: 3),
        ])
        let data = try JSONEncoder().encode(thread)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("subFrames") == false)
        #expect(json.contains("rootFrames") == false)

        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let frames = try #require(object["frames"] as? [[String: Any]])
        #expect(frames.map { $0["depth"] as? Int } == [0, 1, 0])
        #expect(try JSONDecoder().decode(CallStackTree.Thread.self, from: data) == thread)
    }

    @Test func malformedDepthsAreRejected() {
        for depths in [[1], [0, 2], [-1], Array(0...CallStackTree.Limits.maxDepth)] {
            let frames = depths.map { #"{"depth":\#($0)}"# }.joined(separator: ",")
            let json = #"{"frames":[\#(frames)]}"#
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(CallStackTree.Thread.self, from: Data(json.utf8))
            }
        }
    }

}

@Suite struct CrashSignatureTests {
    @Test func signatureMatchesPinnedDigest() throws {
        let crash = try #require(try Fixture.submission().reports.first?.diagnostics.first)
        let signature = try #require(CrashSignature.compute(for: crash))
        // Pinned: any change here is a wire-visible regrouping event.
        #expect(signature == "87037cb082a9a5561d4a67279dc65e8155f4fbb76a6f37c0b046e911e9d2b04f")
    }

    /// Documents formula compatibility with wire schema v1: the v1 component
    /// string (per-frame `binaryName`) is byte-identical to v2's (name via the
    /// `binaryInfo` map), so equal crashes hash equally across schema versions
    /// and existing `group_states` rows stay meaningful.
    @Test func signatureMatchesV1FormulaDigest() throws {
        let crash = try #require(try Fixture.submission().reports.first?.diagnostics.first)
        let signature = try #require(CrashSignature.compute(for: crash))

        let v1Components =
            "crash|1|11|DemoApp+123|DemoApp+456|UIKitCore+789|libdyld.dylib+1024"
        let v1Digest = SHA256.hash(Array(v1Components.utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(signature == v1Digest)
    }

    @Test func signatureIsStable() throws {
        let diagnostic = Fixture.crashReport().diagnostics[0]
        let first = try #require(CrashSignature.compute(for: diagnostic))
        let second = try #require(CrashSignature.compute(for: diagnostic))
        #expect(first == second)
        #expect(first.count == 64)
    }

    @Test func signatureChangesWithSignal() throws {
        var diagnostic = Fixture.crashReport().diagnostics[0]
        let original = try #require(CrashSignature.compute(for: diagnostic))
        diagnostic.signal = 6
        let changed = try #require(CrashSignature.compute(for: diagnostic))
        #expect(original != changed)
    }

    @Test func unknownBinaryFallsBackToPlaceholder() throws {
        var diagnostic = Fixture.crashReport().diagnostics[0]
        diagnostic.callStackTree.binaryInfo = [:]
        let signature = try #require(CrashSignature.compute(for: diagnostic))

        let components = "crash|1|11|?+123|?+456|?+789|?+1024"
        let digest = SHA256.hash(Array(components.utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(signature == digest)
    }

    @Test func signatureIgnoresFramesBeyondLimit() {
        func tree(deepFrameOffset: UInt64) -> CallStackTree {
            var frame = CallStackTree.Frame(offsetIntoBinaryTextSegment: deepFrameOffset)
            for index in 0..<CrashSignature.frameCount {
                frame = CallStackTree.Frame(
                    offsetIntoBinaryTextSegment: UInt64(index),
                    subFrames: [frame]
                )
            }
            return CallStackTree(
                callStackPerThread: true,
                threads: [CallStackTree.Thread(threadAttributed: true, rootFrames: [frame])],
                binaryInfo: [:]
            )
        }

        let a = Diagnostic(kind: .crash, signal: 11, callStackTree: tree(deepFrameOffset: 111))
        let b = Diagnostic(kind: .crash, signal: 11, callStackTree: tree(deepFrameOffset: 222))
        #expect(CrashSignature.compute(for: a) == CrashSignature.compute(for: b))
    }

    @Test func noStackMeansNoSignature() {
        let diagnostic = Diagnostic(
            kind: .crash,
            callStackTree: CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:])
        )
        #expect(CrashSignature.compute(for: diagnostic) == nil)
    }

    @Test func sha256MatchesKnownVector() {
        let digest = SHA256.hash(Array("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func sha256HandlesEmptyAndMultiBlockInput() {
        let empty = SHA256.hash([]).map { String(format: "%02x", $0) }.joined()
        #expect(empty == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let longInput = Array(String(repeating: "a", count: 1_000).utf8)
        let long = SHA256.hash(longInput).map { String(format: "%02x", $0) }.joined()
        #expect(long == "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }
}

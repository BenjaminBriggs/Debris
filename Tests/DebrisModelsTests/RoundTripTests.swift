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

    static func callStackTree() throws -> JSONValue {
        let payload = try JSONValue(data: data("simulated-crash-diagnostic"))
        return try #require(payload["callStackTree"])
    }

    static func crashReport(reportID: UUID = UUID()) throws -> CrashReport {
        CrashReport(
            reportID: reportID,
            appBundleID: "com.example.demo",
            appVersion: "1.2.0",
            buildNumber: "42",
            osVersion: "iPhone OS 18.5 (22F76)",
            deviceModel: "iPhone15,3",
            platformArchitecture: "arm64",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [
                Diagnostic(
                    kind: .crash,
                    terminationReason: "Namespace SIGNAL, Code 0xb",
                    exceptionType: 1,
                    exceptionCode: 0,
                    signal: 11,
                    callStackTree: try callStackTree()
                )
            ]
        )
    }
}

@Suite struct RoundTripTests {
    @Test func submissionRoundTripsLosslessly() throws {
        let submission = CrashReportSubmission(reports: [try Fixture.crashReport()])
        let data = try CrashReportCoding.encoder().encode(submission)
        let decoded = try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: data)
        #expect(decoded == submission)
    }

    @Test func callStackTreeSurvivesRoundTripStructurally() throws {
        let original = try Fixture.callStackTree()
        let data = try original.encodedData()
        let decoded = try JSONValue(data: data)
        #expect(decoded == original)
    }

    @Test func datesEncodeAsISO8601() throws {
        let submission = CrashReportSubmission(reports: [try Fixture.crashReport()])
        let data = try CrashReportCoding.encoder().encode(submission)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("2025-07-08T18:40:00.000Z"))
    }

    @Test func decoderAcceptsDatesWithoutFractionalSeconds() throws {
        let json = "\"2025-07-08T18:40:00Z\""
        let date = try CrashReportCoding.decoder().decode(Date.self, from: Data(json.utf8))
        #expect(date == Date(timeIntervalSince1970: 1_752_000_000))
    }

    @Test func unknownJSONFieldsAreCarried() throws {
        let raw = #"{"future_field": {"nested": [1, true, null, "x"]}}"#
        let value = try JSONValue(data: Data(raw.utf8))
        let reencoded = try JSONValue(data: value.encodedData())
        #expect(reencoded == value)
    }
}

@Suite struct CallStackTreeDecodingTests {
    @Test func decodesFixture() throws {
        let tree = try #require(CallStackTree(jsonValue: try Fixture.callStackTree()))
        #expect(tree.callStackPerThread == true)
        #expect(tree.callStacks?.count == 2)

        let attributed = try #require(tree.attributedCallStack)
        #expect(attributed.threadAttributed == true)

        let frames = attributed.flattenedFrames
        #expect(frames.count == 4)
        #expect(frames.first?.binaryName == "DemoApp")
        #expect(frames.last?.binaryName == "libdyld.dylib")
    }

    @Test func toleratesMissingFields() throws {
        let raw = #"{"callStacks": [{"callStackRootFrames": [{"binaryName": "App"}]}]}"#
        let tree = try #require(CallStackTree(jsonValue: JSONValue(data: Data(raw.utf8))))
        let attributed = try #require(tree.attributedCallStack)
        #expect(attributed.flattenedFrames.count == 1)
    }

    @Test func toleratesUnknownSchema() throws {
        let raw = #"{"somethingElse": 1}"#
        let tree = CallStackTree(jsonValue: try JSONValue(data: Data(raw.utf8)))
        #expect(tree != nil)
        #expect(tree?.attributedCallStack == nil)
    }
}

@Suite struct CrashSignatureTests {
    @Test func signatureIsStable() throws {
        let diagnostic = try Fixture.crashReport().diagnostics[0]
        let first = try #require(CrashSignature.compute(for: diagnostic))
        let second = try #require(CrashSignature.compute(for: diagnostic))
        #expect(first == second)
        #expect(first.count == 64)
    }

    @Test func signatureChangesWithSignal() throws {
        var diagnostic = try Fixture.crashReport().diagnostics[0]
        let original = try #require(CrashSignature.compute(for: diagnostic))
        diagnostic.signal = 6
        let changed = try #require(CrashSignature.compute(for: diagnostic))
        #expect(original != changed)
    }

    @Test func signatureIgnoresFramesBeyondLimit() throws {
        func tree(deepFrameName: String) throws -> JSONValue {
            var frame: [String: Any] = ["binaryName": deepFrameName, "offsetIntoBinaryTextSegment": 999]
            for index in 0..<CrashSignature.frameCount {
                frame = [
                    "binaryName": "Frame\(index)",
                    "offsetIntoBinaryTextSegment": index,
                    "subFrames": [frame],
                ]
            }
            let root: [String: Any] = [
                "callStacks": [["threadAttributed": true, "callStackRootFrames": [frame]]]
            ]
            let data = try JSONSerialization.data(withJSONObject: root)
            return try JSONValue(data: data)
        }

        let a = Diagnostic(kind: .crash, signal: 11, callStackTree: try tree(deepFrameName: "DeepA"))
        let b = Diagnostic(kind: .crash, signal: 11, callStackTree: try tree(deepFrameName: "DeepB"))
        #expect(CrashSignature.compute(for: a) == CrashSignature.compute(for: b))
    }

    @Test func noStackMeansNoSignature() throws {
        let diagnostic = Diagnostic(kind: .crash, callStackTree: .object([:]))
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

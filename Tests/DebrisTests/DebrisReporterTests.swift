import DebrisModels
import Foundation
import Testing

@testable import Debris

#if canImport(MetricKit)

/// Own stub class (stub state is process-global; see
/// CoordinatorURLProtocolStub). Accepts every request and records bodies.
final class ReporterURLProtocolStub: URLProtocol {
    nonisolated(unsafe) private static var bodies: [Data] = []
    private static let lock = NSLock()

    static func reset() {
        lock.withLock { bodies = [] }
    }

    static var receivedBodies: [Data] {
        lock.withLock { bodies }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 16_384)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: 16_384)
                guard read > 0 else { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        Self.lock.withLock { Self.bodies.append(body) }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: ackBody())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// `start()` → `capture()` → queue → upload, end to end, through the
/// reporter's injected seams (temp container, stubbed transport, fixed
/// sampling roll).
@Suite(.serialized) struct DebrisReporterTests {
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    private func makeReporter(roll: Double = 0) -> (DebrisReporter, URL) {
        let base = FileManager.default.temporaryDirectory
            .appending(component: "debris-reporter-tests-\(UUID().uuidString)")
        let reporter = DebrisReporter(environment: .init(
            baseDirectory: base,
            sessionConfiguration: {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [ReporterURLProtocolStub.self]
                return configuration
            },
            randomRoll: { roll },
            uploadSleep: { _ in }
        ))
        ReporterURLProtocolStub.reset()
        return (reporter, base)
    }

    private func configuration(sampleRate: Double = 1) -> DebrisConfiguration {
        DebrisConfiguration(
            endpoint: URL(string: "https://crash.example.com/api/v1/reports")!,
            apiKey: "dbr_test",
            uploadInterval: 0,
            sampleRate: sampleRate
        )
    }

    private func uploadedReports() throws -> [CrashReport] {
        try ReporterURLProtocolStub.receivedBodies.flatMap {
            try CrashReportCoding.decoder().decode(CrashReportSubmission.self, from: $0).reports
        }
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func captureUploadsANonFatalEndToEnd() async throws {
        let (reporter, base) = makeReporter()
        defer { try? FileManager.default.removeItem(at: base) }
        await reporter.startTask(configuration: configuration())?.value

        await reporter.breadcrumbTask("opened checkout")?.value
        await reporter.captureTask("decode failed", key: "decode", context: ["screen": "Pay"])?.value

        let report = try #require(try uploadedReports().first)
        let diagnostic = try #require(report.diagnostics.first)
        #expect(diagnostic.kind == .nonFatal)
        #expect(diagnostic.nonFatalKey == "decode")
        #expect(diagnostic.breadcrumbs?.map(\.message) == ["opened checkout"])
        #expect(report.installToken != nil)
        #expect(report.sampleRate == nil)  // unsampled
        #expect(await reporter.statusSnapshot()?.pendingDiagnostics == 0)
    }

    /// The single sampling gate: an install whose epoch roll is at or above
    /// the rate records nothing at all.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func outOfCohortInstallRecordsNothing() async throws {
        let (reporter, base) = makeReporter(roll: 0.5)
        defer { try? FileManager.default.removeItem(at: base) }
        await reporter.startTask(configuration: configuration(sampleRate: 0.1))?.value

        await reporter.captureTask("decode failed")?.value

        #expect(ReporterURLProtocolStub.receivedBodies.isEmpty)
        #expect(await reporter.statusSnapshot()?.pendingDiagnostics == 0)
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func inCohortReportsCarryTheirRate() async throws {
        let (reporter, base) = makeReporter(roll: 0.05)
        defer { try? FileManager.default.removeItem(at: base) }
        await reporter.startTask(configuration: configuration(sampleRate: 0.1))?.value

        await reporter.captureTask("decode failed")?.value

        #expect(try uploadedReports().map(\.sampleRate) == [0.1])
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func optedOutCaptureIsANoOp() async throws {
        let (reporter, base) = makeReporter()
        defer { try? FileManager.default.removeItem(at: base) }
        await reporter.startTask(configuration: configuration())?.value

        reporter.setCollectionEnabled(false)
        #expect(reporter.captureTask("decode failed") == nil)
        #expect(reporter.breadcrumbTask("crumb") == nil)
        #expect(ReporterURLProtocolStub.receivedBodies.isEmpty)
    }

    /// Nothing recorded before a purge — token or breadcrumb — reaches a
    /// report sent after it.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func purgeThenCaptureCarriesNothingFromBeforeThePurge() async throws {
        let (reporter, base) = makeReporter()
        defer { try? FileManager.default.removeItem(at: base) }
        await reporter.startTask(configuration: configuration())?.value

        await reporter.breadcrumbTask("before purge")?.value
        await reporter.captureTask("first")?.value
        reporter.purgeLocalData()
        await reporter.captureTask("second")?.value

        let reports = try uploadedReports()
        try #require(reports.count == 2)
        #expect(reports[0].diagnostics[0].breadcrumbs?.map(\.message) == ["before purge"])
        #expect(reports[1].diagnostics[0].breadcrumbs == nil)
        #expect(reports[1].installToken != nil)
        #expect(reports[1].installToken != reports[0].installToken)
    }

    /// Non-fatals carry the TestFlight flag MetricKit last reported, so
    /// beta non-fatals don't count as production; nil before any delivery.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func nonFatalsCarryTheLastMetricKitTestFlightFlag() async throws {
        let (reporter, base) = makeReporter()
        defer { try? FileManager.default.removeItem(at: base) }
        await reporter.startTask(configuration: configuration())?.value

        await reporter.captureTask("before any delivery")?.value
        await StatusStore(directory: base.appending(component: "status")).recordTestFlightFlag(true)
        await reporter.captureTask("after a TestFlight delivery")?.value

        #expect(try uploadedReports().map(\.isTestFlightApp) == [nil, true])
    }

    /// `start(configuration:)` can't throw, so a cleartext endpoint is a
    /// logged refusal to start.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func cleartextEndpointNeverStarts() async throws {
        let (reporter, base) = makeReporter()
        defer { try? FileManager.default.removeItem(at: base) }
        let insecure = DebrisConfiguration(
            endpoint: URL(string: "http://crash.example.com/api/v1/reports")!,
            apiKey: "dbr_test", uploadInterval: 0)

        #expect(reporter.startTask(configuration: insecure) == nil)
        #expect(reporter.captureTask("never sent") == nil)
        #expect(await reporter.statusSnapshot() == nil)
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func saveFailureIsSurfacedNotSwallowed() async throws {
        let (reporter, base) = makeReporter()
        defer { try? FileManager.default.removeItem(at: base) }
        // A file where the queue directory should be: every save fails.
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try Data().write(to: base.appending(component: "pending"))
        await reporter.startTask(configuration: configuration())?.value

        await reporter.captureTask("decode failed")?.value

        let failure = try #require(await reporter.statusSnapshot()?.lastSaveFailure)
        #expect(failure.what == "non-fatal")
        #expect(ReporterURLProtocolStub.receivedBodies.isEmpty)
    }
}
#endif

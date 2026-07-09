import DebrisModels
import Foundation
import Testing

@testable import Debris

/// URLProtocol stub returning canned status codes; records request bodies.
final class URLProtocolStub: URLProtocol {
    nonisolated(unsafe) static var responseCodes: [Int] = []
    nonisolated(unsafe) static var receivedBodies: [Data] = []
    private static let lock = NSLock()

    static func reset(responseCodes: [Int]) {
        lock.lock()
        defer { lock.unlock() }
        self.responseCodes = responseCodes
        receivedBodies = []
    }

    private static func nextCode() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return responseCodes.isEmpty ? 500 : responseCodes.removeFirst()
    }

    private static func record(_ body: Data) {
        lock.lock()
        defer { lock.unlock() }
        receivedBodies.append(body)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let stream = request.httpBodyStream {
            stream.open()
            var body = Data()
            let bufferSize = 16_384
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: bufferSize)
                guard read > 0 else { break }
                body.append(buffer, count: read)
            }
            stream.close()
            Self.record(body)
        } else if let body = request.httpBody {
            Self.record(body)
        }

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: Self.nextCode(),
            httpVersion: nil,
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// URLProtocolStub state is process-global, so these tests must not interleave.
@Suite(.serialized) struct ReportUploaderTests {
    private func makeUploader() async throws -> (ReportUploader, PendingReportStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "debris-uploader-tests-\(UUID().uuidString)")
        let store = PendingReportStore(directory: directory)

        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [URLProtocolStub.self]

        let uploader = ReportUploader(
            configuration: DebrisConfiguration(
                endpoint: URL(string: "https://crash.example.com/api/v1/reports")!,
                apiKey: "dbr_test"
            ),
            store: store,
            sessionConfiguration: sessionConfiguration
        )
        return (uploader, store, directory)
    }

    private func seed(_ store: PendingReportStore, count: Int = 1) async throws {
        for _ in 0..<count {
            try await store.save(
                CrashReport(
                    appBundleID: "com.example.demo",
                    appVersion: "1.2.0",
                    buildNumber: "42",
                    osVersion: "iPhone OS 18.5 (22F76)",
                    deviceModel: "iPhone15,3",
                    windowStart: Date(timeIntervalSince1970: 1_752_000_000),
                    windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
                    diagnostics: [Diagnostic(kind: .crash, signal: 11, callStackTree: .object([:]))]
                )
            )
        }
    }

    @Test func acceptedUploadDeletesPendingFiles() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [202])

        try await seed(store, count: 3)
        await uploader.flush()

        let pending = await store.pendingReports()
        #expect(pending.isEmpty)
        #expect(URLProtocolStub.receivedBodies.count == 1)

        let submission = try CrashReportCoding.decoder()
            .decode(CrashReportSubmission.self, from: URLProtocolStub.receivedBodies[0])
        #expect(submission.reports.count == 3)
        #expect(submission.schemaVersion == CrashReportSchema.current)
    }

    @Test func serverErrorKeepsPendingFiles() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [500, 500, 500])

        try await seed(store)
        await uploader.flush()

        let pending = await store.pendingReports()
        #expect(pending.count == 1)
        // Retried maxAttempts times before giving up.
        #expect(URLProtocolStub.receivedBodies.count == 3)
    }

    @Test func permanentRejectionDeletesPendingFiles() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [403])

        try await seed(store)
        await uploader.flush()

        let pending = await store.pendingReports()
        #expect(pending.isEmpty)
        #expect(URLProtocolStub.receivedBodies.count == 1)
    }

    @Test func retriesThenSucceeds() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [500, 202])

        try await seed(store)
        await uploader.flush()

        let pending = await store.pendingReports()
        #expect(pending.isEmpty)
        #expect(URLProtocolStub.receivedBodies.count == 2)
    }

    @Test func nothingPendingMakesNoRequest() async throws {
        let (uploader, _, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [202])

        await uploader.flush()
        #expect(URLProtocolStub.receivedBodies.isEmpty)
    }
}

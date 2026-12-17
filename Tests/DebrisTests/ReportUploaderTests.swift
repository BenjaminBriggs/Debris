import DebrisModels
import Foundation
import Testing

@testable import Debris

/// The server's acknowledgement body; the uploader deletes only on this.
func ackBody(accepted: Int = 1, duplicates: Int = 0) -> Data {
    Data(#"{"accepted":\#(accepted),"duplicates":\#(duplicates)}"#.utf8)
}

/// DebrisServer's error body; a 400, 413 or 422 deletes a report only with it.
func refusalBody() -> Data {
    Data(#"{"error":true,"reason":"Refused by the test server"}"#.utf8)
}

/// URLProtocol stub replaying canned replies; records each request's URL,
/// headers, and body.
final class URLProtocolStub: URLProtocol {
    struct Reply {
        var status: Int
        var body: Data
        var headers: [String: String] = [:]
        /// When set, the stub announces a redirect to this URL.
        var redirectTo: URL?

        init(status: Int, body: Data? = nil, headers: [String: String] = [:], redirectTo: URL? = nil) {
            self.status = status
            self.body = body ?? ((200...299).contains(status) ? ackBody() : refusalBody())
            self.headers = headers
            self.redirectTo = redirectTo
        }
    }

    nonisolated(unsafe) private static var replies: [Reply] = []
    nonisolated(unsafe) private(set) static var receivedBodies: [Data] = []
    nonisolated(unsafe) private(set) static var receivedURLs: [URL] = []
    nonisolated(unsafe) private(set) static var receivedHeaders: [[String: String]] = []
    private static let lock = NSLock()

    /// Runs as each request arrives, before its reply.
    nonisolated(unsafe) private static var onRequest: (@Sendable () -> Void)?

    static func reset(responseCodes: [Int], onRequest: (@Sendable () -> Void)? = nil) {
        reset(replies: responseCodes.map { Reply(status: $0) }, onRequest: onRequest)
    }

    static func reset(replies: [Reply], onRequest: (@Sendable () -> Void)? = nil) {
        lock.lock()
        defer { lock.unlock() }
        self.replies = replies
        self.onRequest = onRequest
        receivedBodies = []
        receivedURLs = []
        receivedHeaders = []
    }

    private static func nextReply() -> Reply {
        lock.lock()
        defer { lock.unlock() }
        return replies.isEmpty ? Reply(status: 500) : replies.removeFirst()
    }

    private static func record(_ request: URLRequest, body: Data) {
        lock.lock()
        defer { lock.unlock() }
        if let url = request.url { receivedURLs.append(url) }
        receivedHeaders.append(request.allHTTPHeaderFields ?? [:])
        receivedBodies.append(body)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            let bufferSize = 16_384
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: bufferSize)
                guard read > 0 else { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        Self.record(request, body: body)
        Self.lock.withLock { Self.onRequest }?()

        let reply = Self.nextReply()
        var headers = reply.headers
        if let target = reply.redirectTo {
            headers["Location"] = target.absoluteString
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        if let target = reply.redirectTo {
            var redirected = request
            redirected.url = target
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// URLProtocolStub state is process-global, so these tests must not interleave.
@Suite(.serialized) struct ReportUploaderTests {
    static let endpoint = URL(string: "https://crash.example.com/api/v1/reports")!

    private func makeUploader(
        optOut: OptOutStore? = nil,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { _ in }
    ) async throws -> (ReportUploader, PendingReportStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "debris-uploader-tests-\(UUID().uuidString)")
        let store = PendingReportStore(directory: directory)

        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [URLProtocolStub.self]

        let uploader = ReportUploader(
            configuration: DebrisConfiguration(endpoint: Self.endpoint, apiKey: "dbr_test"),
            store: store,
            sessionConfiguration: sessionConfiguration,
            optOut: optOut,
            sleep: sleep
        )
        return (uploader, store, directory)
    }

    static func report(token: UUID? = nil, signal: Int = 11) -> CrashReport {
        CrashReport(
            installToken: token,
            appBundleID: "com.example.demo",
            appVersion: "1.2.0",
            buildNumber: "42",
            osVersion: "27.0",
            deviceModel: "iPhone15,3",
            windowStart: Date(timeIntervalSince1970: 1_752_000_000),
            windowEnd: Date(timeIntervalSince1970: 1_752_086_400),
            diagnostics: [Diagnostic(
                kind: .crash, signal: signal,
                callStackTree: CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:])
            )]
        )
    }

    private func seed(_ store: PendingReportStore, count: Int = 1, token: UUID? = nil) async throws {
        for _ in 0..<count {
            try await store.save(Self.report(token: token))
        }
    }

    private func submission(_ index: Int) throws -> CrashReportSubmission {
        try CrashReportCoding.decoder()
            .decode(CrashReportSubmission.self, from: URLProtocolStub.receivedBodies[index])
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

        let submission = try submission(0)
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

    @Test(arguments: [408, 429, 503])
    func transientStatusesKeepPendingFiles(status: Int) async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [status, status, status])

        try await seed(store)
        let result = await uploader.flush()

        #expect(await store.count() == 1)
        #expect(result == FlushResult(outcome: .failed, transientStatusCode: status))
    }

    /// A captive portal's HTML 200 is not the server's acknowledgement.
    @Test func successWithoutAcknowledgementIsTransient() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(replies: [
            .init(status: 200, body: Data("<html>Sign in to Wi-Fi</html>".utf8))
        ])

        try await seed(store)
        let result = await uploader.flush()

        #expect(await store.count() == 1)
        #expect(result == FlushResult(outcome: .failed, transientStatusCode: 200))
        #expect(URLProtocolStub.receivedBodies.count == 1)
    }

    /// 401/403/404: the server refused the request itself — a configuration
    /// problem. Reports stay queued (the queue cap bounds them) and the
    /// rejection is reported.
    @Test(arguments: [401, 403, 404])
    func refusalKeepsReportsAndStopsTheDrain(status: Int) async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [status])

        try await seed(store, count: ReportUploader.maxReportsPerBatch + 1)
        let result = await uploader.flush()

        #expect(await store.count() == ReportUploader.maxReportsPerBatch + 1)
        #expect(URLProtocolStub.receivedBodies.count == 1)  // the drain stopped
        #expect(result == FlushResult(
            outcome: .refused, hadRejection: true, rejectionStatusCode: status))
    }

    /// One malformed report must not take its batch-mates with it: a 422
    /// bisects until only the bad report is deleted.
    @Test func unprocessableBatchIsBisectedToTheBadReport() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        // 4 reports; the 3rd (signal 99) is the one the server can't take.
        for signal in [11, 11, 99, 11] {
            try await store.save(Self.report(signal: signal))
        }
        // [a b c d] 422 → [a b] 202 → [c d] 422 → [c] 422 (deleted) → [d] 202
        URLProtocolStub.reset(responseCodes: [422, 202, 422, 422, 202])

        let result = await uploader.flush()

        #expect(URLProtocolStub.receivedBodies.count == 5)
        #expect(try submission(3).reports.map { $0.diagnostics[0].signal } == [99])
        #expect(await store.count() == 0)
        #expect(result == FlushResult(
            outcome: .allAccepted, hadRejection: true, rejectionStatusCode: 422))
    }

    @Test func badRequestIsBisectedToo() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await seed(store, count: 2)
        // [a b] 400 → [a] 202 → [b] 400 (deleted)
        URLProtocolStub.reset(responseCodes: [400, 202, 400])

        await uploader.flush()

        #expect(URLProtocolStub.receivedBodies.count == 3)
        #expect(await store.count() == 0)
    }

    /// 413: halve and retry; a single report still too large is dropped.
    @Test func payloadTooLargeHalvesTheBatch() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await seed(store, count: 4)
        // [abcd] 413 → [ab] 202 → [cd] 413 → [c] 202 → [d] 413 (dropped)
        URLProtocolStub.reset(responseCodes: [413, 202, 413, 202, 413])

        let result = await uploader.flush()

        #expect(URLProtocolStub.receivedBodies.count == 5)
        #expect(try submission(0).reports.count == 4)
        #expect(try submission(1).reports.count == 2)
        #expect(try submission(4).reports.count == 1)
        #expect(await store.count() == 0)
        #expect(result == FlushResult(
            outcome: .allAccepted, hadRejection: true, rejectionStatusCode: 413))
    }

    /// What a proxy, CDN or firewall in front of the server answers itself.
    static let notTheServer: [String] = [
        "",
        "<html><head><title>413 Request Entity Too Large</title></head></html>",
        "{}",
        #"{"message":"Request Too Long"}"#,
        #"{"error":"bad_request","reason":"Malformed"}"#,
        #"{"error":false,"reason":"Malformed"}"#,
    ]

    /// Only the server can say a report is unacceptable. The same status
    /// from something in front of it deletes nothing.
    @Test(arguments: [400, 413, 422], notTheServer)
    func aRefusalTheServerDidNotSendKeepsTheReport(status: Int, body: String) async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(replies: [.init(status: status, body: Data(body.utf8))])
        try await seed(store)

        let result = await uploader.flush()

        #expect(await store.count() == 1)
        #expect(URLProtocolStub.receivedBodies.count == 1)
        #expect(result == FlushResult(
            outcome: .refused, hadRejection: true, rejectionStatusCode: status))
    }

    /// A proxy with a small body limit: splitting still gets reports past
    /// it. The one that can't pass is kept, and goes to the back so the next
    /// drain delivers everything behind it first.
    @Test func aReportAProxyRefusesMovesBehindTheRest() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Signal 99 marks the report the proxy won't pass.
        for signal in [11, 99, 12, 13] {
            try await store.save(Self.report(signal: signal))
        }
        func signals() async -> [Int?] {
            await store.pendingReports().map { $0.diagnostics[0].signal }
        }
        let proxy = URLProtocolStub.Reply(status: 413, body: Data("<html>".utf8))
        // [11 99 12 13] 413 → [11 99] 413 → [11] 202 → [99] 413, and stop.
        URLProtocolStub.reset(replies: [proxy, proxy, .init(status: 202), proxy])
        #expect(await uploader.flush().outcome == .refused)
        #expect(await signals() == [12, 13, 99])

        // [12 13 99] 413 → [12] 202 → [13 99] 413 → [13] 202 → [99] 413.
        URLProtocolStub.reset(replies: [proxy, .init(status: 202), proxy, .init(status: 202), proxy])
        #expect(await uploader.flush().outcome == .refused)
        #expect(await signals() == [99])

        // The proxy's limit is raised: nothing was lost.
        URLProtocolStub.reset(responseCodes: [202])
        #expect(await uploader.flush() == FlushResult(outcome: .allAccepted))
        #expect(await store.count() == 0)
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

    @Test func morePendingThanBatchSizeUploadsInBatches() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [202, 202])

        try await seed(store, count: ReportUploader.maxReportsPerBatch + 1)
        await uploader.flush()

        let pending = await store.pendingReports()
        #expect(pending.isEmpty)
        #expect(URLProtocolStub.receivedBodies.count == 2)
        #expect(try submission(0).reports.count == ReportUploader.maxReportsPerBatch)
        #expect(try submission(1).reports.count == 1)
    }

    @Test func batchesAreSizedByEncodedBytes() {
        func entries(_ sizes: [Int]) -> [PendingEntry<CrashReport>] {
            sizes.map { PendingEntry(report: Self.report(), bytes: $0) }
        }
        let budget = ReportUploader.maxBatchBytes
        // Two 1.5 MB reports fit; the third would cross 4 MB.
        let mb = 1_500_000
        #expect(ReportUploader.batches(entries([mb, mb, mb])).map(\.count) == [2, 1])
        // An oversized single report travels alone.
        #expect(ReportUploader.batches(entries([10, budget + 1, 10])).map(\.count) == [1, 1, 1])
        // Small reports still cap at the count limit.
        let many = entries(Array(repeating: 100, count: ReportUploader.maxReportsPerBatch * 2 + 1))
        #expect(ReportUploader.batches(many).map(\.count) == [
            ReportUploader.maxReportsPerBatch, ReportUploader.maxReportsPerBatch, 1,
        ])
    }

    /// Reports stamped with adjacent token epochs never share a request —
    /// one request carrying both would link the epochs.
    @Test func batchesNeverMixInstallTokens() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = UUID()
        let new = UUID()
        try await seed(store, count: 2, token: old)
        try await seed(store, count: 1, token: new)
        try await seed(store, count: 1, token: old)
        URLProtocolStub.reset(responseCodes: [202, 202])

        await uploader.flush()

        #expect(URLProtocolStub.receivedBodies.count == 2)
        let first = try submission(0).reports.map(\.installToken)
        let second = try submission(1).reports.map(\.installToken)
        #expect(first == [old, old, old])  // oldest epoch first, in queue order
        #expect(second == [new])
        #expect(await store.count() == 0)
    }

    @Test func transientFailureMidRunKeepsLaterBatches() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        // First batch accepted; second fails all attempts.
        URLProtocolStub.reset(responseCodes: [202, 500, 500, 500])

        try await seed(store, count: ReportUploader.maxReportsPerBatch + 3)
        await uploader.flush()

        let pending = await store.pendingReports()
        #expect(pending.count == 3)
        #expect(URLProtocolStub.receivedBodies.count == 4)
    }

    @Test func nothingPendingMakesNoRequest() async throws {
        let (uploader, _, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [202])

        let result = await uploader.flush()
        #expect(URLProtocolStub.receivedBodies.isEmpty)
        #expect(result == FlushResult(outcome: .nothingPending))
    }

    @Test func flushResultReflectsDrainResult() async throws {
        // Accepted → .allAccepted, no failure detail.
        do {
            let (uploader, store, directory) = try await makeUploader()
            defer { try? FileManager.default.removeItem(at: directory) }
            URLProtocolStub.reset(responseCodes: [202])
            try await seed(store)
            #expect(await uploader.flush() == FlushResult(outcome: .allAccepted))
        }
        // Transient failure → .failed, carrying the HTTP status.
        do {
            let (uploader, store, directory) = try await makeUploader()
            defer { try? FileManager.default.removeItem(at: directory) }
            URLProtocolStub.reset(responseCodes: [500, 500, 500])
            try await seed(store)
            #expect(await uploader.flush() == FlushResult(
                outcome: .failed, transientStatusCode: 500))
        }
        // An unacceptable single report is deleted; the drain still counts
        // as complete — but the rejection is reported, not laundered into a
        // success.
        do {
            let (uploader, store, directory) = try await makeUploader()
            defer { try? FileManager.default.removeItem(at: directory) }
            URLProtocolStub.reset(responseCodes: [422])
            try await seed(store)
            #expect(await uploader.flush() == FlushResult(
                outcome: .allAccepted, hadRejection: true, rejectionStatusCode: 422))
        }
    }

    // MARK: - Transport hygiene

    @Test func requestsCarryFixedHeaders() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(responseCodes: [202])
        try await seed(store)
        await uploader.flush()

        let headers = try #require(URLProtocolStub.receivedHeaders.first)
        #expect(headers["User-Agent"] == "Debris/\(DebrisSDK.version)")
        #expect(headers["Accept-Language"] == "en")
        #expect(headers["X-API-Key"] == "dbr_test")
        #expect(URLProtocolStub.receivedURLs == [Self.endpoint])
    }

    /// Cookies are attached and stored below the URLProtocol layer, so a
    /// stub can't observe them (verified: even a `.default` session shows a
    /// stub no Cookie header). The guarantee is the session configuration
    /// every uploader builds from: no jar to read from or write to.
    @Test func uploadSessionHasNoCookieJarOrCache() {
        let configuration = ReportUploader.hardened(.default)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
    }

    /// A redirect would re-send the API key (and for 307/308 the body) to
    /// another host. It is refused: one request, to the configured host, and
    /// the 3xx is a refusal that keeps the reports.
    @Test func redirectsAreNeverFollowed() async throws {
        let (uploader, store, directory) = try await makeUploader()
        defer { try? FileManager.default.removeItem(at: directory) }
        URLProtocolStub.reset(replies: [
            .init(status: 307, redirectTo: URL(string: "https://elsewhere.example.net/collect")!),
            .init(status: 202),
        ])
        try await seed(store)

        let result = await uploader.flush()

        #expect(URLProtocolStub.receivedURLs == [Self.endpoint])
        #expect(await store.count() == 1)
        #expect(result == FlushResult(
            outcome: .refused, hadRejection: true, rejectionStatusCode: 307))
    }

    @Test func optingOutDuringBackoffStopsTheRetry() async throws {
        let base = FileManager.default.temporaryDirectory
            .appending(component: "debris-uploader-optout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let optOut = OptOutStore(baseDirectory: base)
        // The user opts out while the uploader backs off after a 503.
        let (uploader, store, directory) = try await makeUploader(
            optOut: optOut, sleep: { _ in optOut.setOptedOut(true) })
        defer { try? FileManager.default.removeItem(at: directory) }
        try await seed(store)
        URLProtocolStub.reset(responseCodes: [503, 202])

        await uploader.flush()

        #expect(URLProtocolStub.receivedBodies.count == 1)
        #expect(await store.count() == 1)
    }

    @Test func optingOutMidDrainStopsBeforeTheNextBatch() async throws {
        let base = FileManager.default.temporaryDirectory
            .appending(component: "debris-uploader-optout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let optOut = OptOutStore(baseDirectory: base)
        let (uploader, store, directory) = try await makeUploader(optOut: optOut)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await seed(store, count: ReportUploader.maxReportsPerBatch + 1)
        URLProtocolStub.reset(responseCodes: [202, 202], onRequest: { optOut.setOptedOut(true) })

        await uploader.flush()

        #expect(URLProtocolStub.receivedBodies.count == 1)
        #expect(await store.count() == 1)  // the second batch never left
    }
}

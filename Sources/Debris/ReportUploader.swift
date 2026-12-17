import DebrisModels
import Foundation
import os

/// The result of one `flush()` drain.
enum FlushOutcome: Sendable, Equatable {
    /// The queue was empty; no request was made.
    case nothingPending
    /// Every pending report left the queue — accepted by the server, or
    /// deleted because the server said it alone could never be accepted
    /// (400/422/413).
    case allAccepted
    /// The request itself was refused: 3xx, 401, 403, another 4xx, or a
    /// 400/422/413 the server didn't send. A configuration problem, not a
    /// bad report. Reports stay queued; retrying before the next interval
    /// can't help.
    case refused
    /// A transient failure somewhere in the drain; undelivered reports stay
    /// queued for a later flush.
    case failed
}

/// What one `flush()` drain did, with enough HTTP detail for the status
/// surface to distinguish "delivered" from "refused" or "discarded".
struct FlushResult: Sendable, Equatable {
    var outcome: FlushOutcome
    /// True when the server refused a request, or reports were deleted as
    /// unacceptable (malformed, oversized, unencodable).
    var hadRejection = false
    /// The HTTP status behind the last rejection (nil when the rejection was
    /// an encode failure).
    var rejectionStatusCode: Int?
    /// The HTTP status behind the last transient failure (nil for network
    /// errors).
    var transientStatusCode: Int?
    /// The longest Retry-After a transient failure carried, in seconds. The
    /// coordinator turns it into a persisted "not before" date.
    var retryAfter: TimeInterval?

    static func merge(_ a: FlushResult, _ b: FlushResult) -> FlushResult {
        FlushResult(
            outcome: combine(a.outcome, b.outcome),
            hadRejection: a.hadRejection || b.hadRejection,
            rejectionStatusCode: b.rejectionStatusCode ?? a.rejectionStatusCode,
            transientStatusCode: b.transientStatusCode ?? a.transientStatusCode,
            retryAfter: [a.retryAfter, b.retryAfter].compactMap { $0 }.max()
        )
    }

    static func combine(_ a: FlushOutcome, _ b: FlushOutcome) -> FlushOutcome {
        if a == .failed || b == .failed { return .failed }
        if a == .refused || b == .refused { return .refused }
        if a == .allAccepted || b == .allAccepted { return .allAccepted }
        return .nothingPending
    }
}

/// One install-token epoch: the reports carrying one token, or (`nil`) the
/// reports from before tokens existed. A drain sends one epoch only, so an
/// old token and its successor never upload seconds apart from one address,
/// where timing alone would link them.
struct UploadEpoch: Hashable, Sendable {
    let token: UUID?
}

/// The fixed request headers. `User-Agent` and `Accept-Language` are set
/// explicitly because CFNetwork's defaults carry the host app's name and
/// build plus the user's preferred languages — none of which is in the
/// data inventory.
enum UploadHeaders {
    static let userAgent = "Debris/\(DebrisSDK.version)"
    static let acceptLanguage = "en"
}

/// Uploads pending reports as JSON batches (one submission per batch).
///
/// Outcome contract (matches the server's status codes):
/// - 2xx with a `{accepted, duplicates}` body: accepted → delete. A 2xx
///   without that body (a captive portal, a misrouted proxy) is transient.
/// - 413: the batch is halved and each half retried; a single report that
///   is still too large is deleted.
/// - 400/422: the batch is bisected so only the reports the server can never
///   accept are deleted, never their batch-mates.
/// - 400/413/422 without the server's `{error, reason}` body: something in
///   front of it (a proxy's body limit, a firewall) answered. The batch is
///   still split, which may get reports through, but nothing is deleted: the
///   single report it stops at moves to the back of the queue and the drain
///   ends.
/// - 408, 429, 5xx, network error: transient → keep, retry later.
/// - 3xx, 401, 403, other 4xx: refused — a configuration problem → keep
///   (the queue cap bounds them), record the rejection, stop the drain.
///
/// Requests never carry cookies, never touch a cache, and never follow a
/// redirect (which would re-send the API key — and for 307/308 the body —
/// wherever `Location` points). Batches never mix install tokens, and each
/// token's requests get their own session, so reports from adjacent token
/// epochs never share a request or a connection.
///
/// Generic over the wire report type; diagnostics and metrics each get an
/// instance pointed at their endpoint and pending store.
actor BatchUploader<Report: Codable & Sendable> {
    static var maxReportsPerBatch: Int { 50 }
    /// Encoded bytes per request — under the server's 5 MB body cap with
    /// room for the submission envelope.
    static var maxBatchBytes: Int { 4_000_000 }
    private static var maxAttempts: Int { 3 }
    /// The longest Retry-After worth waiting out inside one request. A longer
    /// one (a quota 429 until midnight UTC) ends the drain instead, and the
    /// coordinator persists it as a "not before" date.
    static var maxInRequestRetryAfter: TimeInterval { 30 }

    private let endpoint: URL
    private let apiKey: String
    private let store: PendingStore<Report>
    private let encodeBatch: @Sendable ([Report]) throws -> Data
    private let id: @Sendable (Report) -> UUID
    private let token: @Sendable (Report) -> UUID?
    private let sessionConfiguration: URLSessionConfiguration
    private let optOut: OptOutStore?
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let logger = Logger(subsystem: "com.debris.reporter", category: "Upload")
    private var isFlushing = false
    private var flushQueued = false

    init(
        endpoint: URL,
        apiKey: String,
        store: PendingStore<Report>,
        encodeBatch: @escaping @Sendable ([Report]) throws -> Data,
        id: @escaping @Sendable (Report) -> UUID,
        token: @escaping @Sendable (Report) -> UUID?,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        optOut: OptOutStore? = nil,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.store = store
        self.encodeBatch = encodeBatch
        self.id = id
        self.token = token
        self.sessionConfiguration = Self.hardened(sessionConfiguration)
        self.optOut = optOut
        self.sleep = sleep
    }

    /// No cookie jar (a server-set cookie would be an identifier outliving
    /// the 30-day token; the app's own cookies must not ride along), no
    /// response cache, no stored credentials.
    static func hardened(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        return configuration
    }

    // Actors are reentrant: without the guard, a flush entered while another
    // awaits inside `upload` would re-read and re-POST the same batch. The
    // queued pass picks up reports saved while the first flush ran; the
    // early-returning caller reports `.nothingPending` (its work rides the
    // in-flight drain).
    //
    // `epoch` limits the flush to one token epoch (what the coordinator
    // always passes); nil sends every epoch, each in its own session.
    @discardableResult
    func flush(epoch: UploadEpoch? = nil) async -> FlushResult {
        if isFlushing {
            flushQueued = true
            return FlushResult(outcome: .nothingPending)
        }
        isFlushing = true
        defer { isFlushing = false }
        var overall = FlushResult(outcome: .nothingPending)
        repeat {
            flushQueued = false
            overall = FlushResult.merge(overall, await flushOnce(epoch: epoch))
        } while flushQueued && overall.outcome != .failed && overall.outcome != .refused
        return overall
    }

    /// The epoch of the oldest queued report, nil when the queue is empty.
    func oldestEpoch() async -> UploadEpoch? {
        await store.pendingEntries().first.map { UploadEpoch(token: token($0.report)) }
    }

    func hasPending(epoch: UploadEpoch) async -> Bool {
        await store.pendingEntries().contains { token($0.report) == epoch.token }
    }

    private func flushOnce(epoch: UploadEpoch?) async -> FlushResult {
        let entries = await store.pendingEntries()
        guard entries.isEmpty == false else { return FlushResult(outcome: .nothingPending) }

        var result = FlushResult(outcome: .nothingPending)
        let partitions = Self.partitioned(entries, by: { [token] in token($0.report) })
            .filter { [token] partition in
                epoch == nil || UploadEpoch(token: token(partition[0].report)) == epoch
            }
        for partition in partitions {
            let session = URLSession(
                configuration: sessionConfiguration,
                delegate: RedirectRefusal(),
                delegateQueue: nil
            )
            defer { session.finishTasksAndInvalidate() }
            for batch in Self.batches(partition) {
                // Re-checked per batch: opting out mid-drain stops the
                // next request, not the next drain.
                if optOut?.isOptedOut == true { return result }
                guard await deliver(batch.map(\.report), session: session, into: &result) else {
                    return result
                }
            }
        }
        return result
    }

    /// Token partitions in queue order (first appearance), so the oldest
    /// epoch drains first and no request mixes epochs.
    static func partitioned(
        _ entries: [PendingEntry<Report>], by token: (PendingEntry<Report>) -> UUID?
    ) -> [[PendingEntry<Report>]] {
        var order: [UUID?] = []
        var groups: [UUID?: [PendingEntry<Report>]] = [:]
        for entry in entries {
            let key = token(entry)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(entry)
        }
        return order.compactMap { groups[$0] }
    }

    /// Consecutive runs of at most `maxReportsPerBatch` reports and
    /// `maxBatchBytes` encoded bytes; a single report over the byte budget
    /// travels alone.
    static func batches(_ entries: [PendingEntry<Report>]) -> [[PendingEntry<Report>]] {
        var batches: [[PendingEntry<Report>]] = []
        var current: [PendingEntry<Report>] = []
        var currentBytes = 0
        for entry in entries {
            if current.isEmpty == false,
               current.count >= maxReportsPerBatch || currentBytes + entry.bytes > maxBatchBytes {
                batches.append(current)
                current = []
                currentBytes = 0
            }
            current.append(entry)
            currentBytes += entry.bytes
        }
        if current.isEmpty == false { batches.append(current) }
        return batches
    }

    /// Sends `reports`, splitting on 413 and bisecting on 400/422, removing
    /// what the server took and what it says it can never take. Returns false
    /// when the drain must stop (transient failure, refusal, or opt-out).
    private func deliver(
        _ reports: [Report], session: URLSession, into result: inout FlushResult
    ) async -> Bool {
        switch await post(reports, session: session) {
        case .accepted:
            await store.remove(reportIDs: reports.map(id))
            result.outcome = FlushResult.combine(result.outcome, .allAccepted)
            return true
        case .unacceptable(let statusCode, let isFinal):
            guard reports.count > 1 else {
                guard isFinal else {
                    logger.error("""
                        Something in front of the server refused a report with \
                        HTTP \(statusCode ?? 0, privacy: .public); keeping it queued — \
                        check the body limit and rules of any proxy, CDN or \
                        firewall in front of endpoint_url
                        """)
                    await store.moveToBack(reportIDs: reports.map(id))
                    result.outcome = FlushResult.combine(result.outcome, .refused)
                    result.hadRejection = true
                    result.rejectionStatusCode = statusCode
                    return false
                }
                logger.error("""
                    Deleting a report the server can never accept \
                    (\(statusCode.map { "HTTP \($0)" } ?? "encode failure", privacy: .public))
                    """)
                await store.remove(reportIDs: reports.map(id))
                result.outcome = FlushResult.combine(result.outcome, .allAccepted)
                result.hadRejection = true
                result.rejectionStatusCode = statusCode ?? result.rejectionStatusCode
                return true
            }
            // Bisect: only the bad report(s) are deleted, never batch-mates.
            let middle = reports.count / 2
            for half in [Array(reports[..<middle]), Array(reports[middle...])] {
                guard await deliver(half, session: session, into: &result) else { return false }
            }
            return true
        case .refused(let statusCode):
            logger.error("""
                Server refused \(reports.count, privacy: .public) report(s) with \
                HTTP \(statusCode, privacy: .public); keeping them queued — check \
                endpoint_url, api_key, and that the server accepts this SDK's wire schema
                """)
            result.outcome = FlushResult.combine(result.outcome, .refused)
            result.hadRejection = true
            result.rejectionStatusCode = statusCode
            return false
        case .transientFailure(let statusCode, let retryAfter):
            logger.notice("""
                Upload failed transiently \
                (\(statusCode.map { "HTTP \($0)" } ?? "network error", privacy: .public)); \
                \(reports.count, privacy: .public) report(s) stay queued
                """)
            result.outcome = .failed
            result.transientStatusCode = statusCode
            result.retryAfter = [result.retryAfter, retryAfter].compactMap { $0 }.max()
            return false
        case .optedOut:
            return false
        }
    }

    private enum Outcome {
        case accepted
        /// 400/422/413 or an encode failure: something in this batch can't
        /// be accepted as sent. `isFinal` when the server itself said so (or
        /// the report can't be encoded), so a report refused alone is
        /// deleted. Otherwise the answer came from something in between,
        /// which can't speak for the server.
        case unacceptable(statusCode: Int?, isFinal: Bool)
        case refused(statusCode: Int)
        /// `retryAfter`: the server's Retry-After in seconds, when it sent one.
        case transientFailure(statusCode: Int?, retryAfter: TimeInterval? = nil)
        case optedOut
    }

    /// The server's acknowledgement; anything else in a 2xx is not ours.
    private struct Acknowledgement: Decodable {
        let accepted: Int
        let duplicates: Int
    }

    /// The server's error body. Proxies answer 400 and 413 themselves, with
    /// a page or a body of their own; nothing they say may delete a report.
    private struct Refusal: Decodable {
        let error: Bool
        let reason: String
    }

    private static func isServerRefusal(_ body: Data) -> Bool {
        (try? JSONDecoder().decode(Refusal.self, from: body))?.error == true
    }

    private func post(_ reports: [Report], session: URLSession) async -> Outcome {
        guard let body = try? encodeBatch(reports) else {
            return .unacceptable(statusCode: nil, isFinal: true)
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue(UploadHeaders.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(UploadHeaders.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        request.httpBody = body

        var lastStatusCode: Int?
        for attempt in 1...Self.maxAttempts {
            if optOut?.isOptedOut == true { return .optedOut }
            var retryAfterSeconds: Double?
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    return .transientFailure(statusCode: nil)
                }
                switch http.statusCode {
                case 200...299:
                    guard (try? JSONDecoder().decode(Acknowledgement.self, from: data)) != nil else {
                        // Not the server's acknowledgement (captive portal,
                        // misrouted proxy): nothing proves delivery.
                        return .transientFailure(statusCode: http.statusCode)
                    }
                    return .accepted
                case 400, 413, 422:
                    return .unacceptable(
                        statusCode: http.statusCode, isFinal: Self.isServerRefusal(data))
                case 408, 429, 500...599:
                    lastStatusCode = http.statusCode
                    retryAfterSeconds = http.value(forHTTPHeaderField: "Retry-After")
                        .flatMap(Double.init)
                    // Too long to wait out here: hand it to the coordinator
                    // rather than burning the remaining attempts.
                    if let retryAfter = retryAfterSeconds, retryAfter > Self.maxInRequestRetryAfter {
                        return .transientFailure(statusCode: http.statusCode, retryAfter: retryAfter)
                    }
                default:
                    return .refused(statusCode: http.statusCode)
                }
            } catch {
                // network error — retry
                lastStatusCode = nil
            }
            if attempt < Self.maxAttempts {
                await sleep(backoffSeconds(attempt: attempt, retryAfter: retryAfterSeconds))
            }
        }
        return .transientFailure(statusCode: lastStatusCode)
    }

    /// Exponential with jitter so a fleet of clients retrying a recovered
    /// server doesn't stampede it; an explicit Retry-After wins. Capped —
    /// anything still failing is retried on later drains anyway.
    private func backoffSeconds(attempt: Int, retryAfter: Double?) -> Double {
        if let retryAfter, retryAfter > 0 {
            return min(retryAfter, Self.maxInRequestRetryAfter)
        }
        return Double(1 << (attempt - 1)) * Double.random(in: 0.5...1.5)
    }
}

/// Refuses every redirect. The 3xx response itself then reaches the
/// uploader, which treats it as a refusal (a misconfigured endpoint).
final class RedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// The diagnostics uploader, under its historical name.
typealias ReportUploader = BatchUploader<CrashReport>

extension BatchUploader where Report == CrashReport {
    init(
        configuration: DebrisConfiguration,
        store: PendingStore<CrashReport>,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        optOut: OptOutStore? = nil,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.init(
            endpoint: configuration.endpoint,
            apiKey: configuration.apiKey,
            store: store,
            encodeBatch: {
                try CrashReportCoding.encoder().encode(CrashReportSubmission(reports: $0))
            },
            id: { $0.reportID },
            token: { $0.installToken },
            sessionConfiguration: sessionConfiguration,
            optOut: optOut,
            sleep: sleep
        )
    }
}

extension BatchUploader where Report == MetricsReport {
    init(
        configuration: DebrisConfiguration,
        store: PendingStore<MetricsReport>,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        optOut: OptOutStore? = nil,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.init(
            endpoint: configuration.metricsEndpoint,
            apiKey: configuration.apiKey,
            store: store,
            encodeBatch: {
                try CrashReportCoding.encoder().encode(MetricsSubmission(reports: $0))
            },
            id: { $0.reportID },
            token: { $0.installToken },
            sessionConfiguration: sessionConfiguration,
            optOut: optOut,
            sleep: sleep
        )
    }
}

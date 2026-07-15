import DebrisModels
import Foundation
import os

/// The result of one `flush()` drain.
enum FlushOutcome: Sendable, Equatable {
    /// The queue was empty; no request was made.
    case nothingPending
    /// Every pending report left the queue — accepted by the server or
    /// permanently rejected (retrying can't help either way).
    case allAccepted
    /// A transient failure somewhere in the drain; undelivered reports stay
    /// queued for a later flush.
    case failed
}

/// What one `flush()` drain did, with enough HTTP detail for the status
/// surface to distinguish "delivered" from "silently discarded".
struct FlushResult: Sendable, Equatable {
    var outcome: FlushOutcome
    /// True when any batch was rejected outright (non-429 4xx or an encode
    /// failure) and its reports deleted.
    var hadRejection = false
    /// The HTTP status behind the last rejection (nil when the rejection was
    /// an encode failure).
    var rejectionStatusCode: Int?
    /// The HTTP status behind the last transient failure (nil for network
    /// errors).
    var transientStatusCode: Int?

    static func merge(_ a: FlushResult, _ b: FlushResult) -> FlushResult {
        FlushResult(
            outcome: combine(a.outcome, b.outcome),
            hadRejection: a.hadRejection || b.hadRejection,
            rejectionStatusCode: b.rejectionStatusCode ?? a.rejectionStatusCode,
            transientStatusCode: b.transientStatusCode ?? a.transientStatusCode
        )
    }

    static func combine(_ a: FlushOutcome, _ b: FlushOutcome) -> FlushOutcome {
        if a == .failed || b == .failed { return .failed }
        if a == .allAccepted || b == .allAccepted { return .allAccepted }
        return .nothingPending
    }
}

/// Uploads pending reports as JSON batches (one submission per batch).
///
/// Outcome contract (matches the server's status codes):
/// - 2xx: accepted (duplicates count as accepted) → delete pending files.
/// - 429 or 5xx or network error: transient → keep files, retry later.
/// - other 4xx: permanently rejected, retrying is pointless → delete files.
///
/// Generic over the wire report type; diagnostics and metrics each get an
/// instance pointed at their endpoint and pending store.
actor BatchUploader<Report: Codable & Sendable> {
    static var maxReportsPerBatch: Int { 50 }
    private static var maxAttempts: Int { 3 }

    private let endpoint: URL
    private let apiKey: String
    private let store: PendingStore<Report>
    private let encodeBatch: @Sendable ([Report]) throws -> Data
    private let id: @Sendable (Report) -> UUID
    private let session: URLSession
    private let logger = Logger(subsystem: "com.debris.reporter", category: "Upload")
    private var isFlushing = false
    private var flushQueued = false

    init(
        endpoint: URL,
        apiKey: String,
        store: PendingStore<Report>,
        encodeBatch: @escaping @Sendable ([Report]) throws -> Data,
        id: @escaping @Sendable (Report) -> UUID,
        sessionConfiguration: URLSessionConfiguration = .default
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.store = store
        self.encodeBatch = encodeBatch
        self.id = id
        self.session = URLSession(configuration: sessionConfiguration)
    }

    // Actors are reentrant: without the guard, a flush entered while another
    // awaits inside `upload` would re-read and re-POST the same batch. The
    // queued pass picks up reports saved while the first flush ran; the
    // early-returning caller reports `.nothingPending` (its work rides the
    // in-flight drain).
    @discardableResult
    func flush() async -> FlushResult {
        if isFlushing {
            flushQueued = true
            return FlushResult(outcome: .nothingPending)
        }
        isFlushing = true
        defer { isFlushing = false }
        var overall = FlushResult(outcome: .nothingPending)
        repeat {
            flushQueued = false
            overall = FlushResult.merge(overall, await flushOnce())
        } while flushQueued
        return overall
    }

    private func flushOnce() async -> FlushResult {
        let reports = await store.pendingReports()
        guard reports.isEmpty == false else { return FlushResult(outcome: .nothingPending) }

        var result = FlushResult(outcome: .allAccepted)
        for batch in stride(from: 0, to: reports.count, by: Self.maxReportsPerBatch)
            .map({ Array(reports[$0..<min($0 + Self.maxReportsPerBatch, reports.count)]) }) {
            switch await upload(batch) {
            case .accepted:
                await store.remove(reportIDs: batch.map(id))
            case .permanentlyRejected(let statusCode):
                result.hadRejection = true
                result.rejectionStatusCode = statusCode ?? result.rejectionStatusCode
                if let statusCode {
                    logger.error("""
                        Server rejected \(batch.count, privacy: .public) report(s) \
                        with HTTP \(statusCode, privacy: .public); deleting them — \
                        check endpoint_url, api_key, and that the server accepts \
                        this SDK's wire schema
                        """)
                } else {
                    logger.error(
                        "Failed to encode a batch of \(batch.count, privacy: .public) report(s); deleting them")
                }
                await store.remove(reportIDs: batch.map(id))
            case .transientFailure(let statusCode):
                logger.notice("""
                    Upload failed transiently \
                    (\(statusCode.map { "HTTP \($0)" } ?? "network error", privacy: .public)); \
                    \(batch.count, privacy: .public) report(s) stay queued
                    """)
                // keep everything else pending; retry next drain
                result.outcome = .failed
                result.transientStatusCode = statusCode
                return result
            }
        }
        return result
    }

    private enum Outcome {
        case accepted
        case permanentlyRejected(statusCode: Int?)
        case transientFailure(statusCode: Int?)
    }

    private func upload(_ reports: [Report]) async -> Outcome {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        guard let body = try? encodeBatch(reports) else {
            return .permanentlyRejected(statusCode: nil)
        }
        request.httpBody = body

        var lastStatusCode: Int?
        for attempt in 1...Self.maxAttempts {
            var retryAfterSeconds: Double?
            do {
                let (_, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    return .transientFailure(statusCode: nil)
                }
                switch http.statusCode {
                case 200...299:
                    return .accepted
                case 429, 500...599:
                    lastStatusCode = http.statusCode
                    retryAfterSeconds = http.value(forHTTPHeaderField: "Retry-After")
                        .flatMap(Double.init)
                default:
                    return .permanentlyRejected(statusCode: http.statusCode)
                }
            } catch {
                // network error — retry
                lastStatusCode = nil
            }
            if attempt < Self.maxAttempts {
                try? await Task.sleep(nanoseconds: UInt64(
                    backoffSeconds(attempt: attempt, retryAfter: retryAfterSeconds) * 1_000_000_000
                ))
            }
        }
        return .transientFailure(statusCode: lastStatusCode)
    }

    /// Exponential with jitter so a fleet of clients retrying a recovered
    /// server doesn't stampede it; an explicit Retry-After wins. Capped —
    /// anything still failing is retried on later drains anyway.
    private func backoffSeconds(attempt: Int, retryAfter: Double?) -> Double {
        if let retryAfter, retryAfter > 0 {
            return min(retryAfter, 30)
        }
        return Double(1 << (attempt - 1)) * Double.random(in: 0.5...1.5)
    }
}

/// The diagnostics uploader, under its historical name.
typealias ReportUploader = BatchUploader<CrashReport>

extension BatchUploader where Report == CrashReport {
    init(
        configuration: DebrisConfiguration,
        store: PendingStore<CrashReport>,
        sessionConfiguration: URLSessionConfiguration = .default
    ) {
        self.init(
            endpoint: configuration.endpoint,
            apiKey: configuration.apiKey,
            store: store,
            encodeBatch: {
                try CrashReportCoding.encoder().encode(CrashReportSubmission(reports: $0))
            },
            id: { $0.reportID },
            sessionConfiguration: sessionConfiguration
        )
    }
}

extension BatchUploader where Report == MetricsReport {
    init(
        configuration: DebrisConfiguration,
        store: PendingStore<MetricsReport>,
        sessionConfiguration: URLSessionConfiguration = .default
    ) {
        self.init(
            endpoint: configuration.metricsEndpoint,
            apiKey: configuration.apiKey,
            store: store,
            encodeBatch: {
                try CrashReportCoding.encoder().encode(MetricsSubmission(reports: $0))
            },
            id: { $0.reportID },
            sessionConfiguration: sessionConfiguration
        )
    }
}

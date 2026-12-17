import NIOConcurrencyHelpers
import Vapor

/// Caps how many uploads this process works on at once. Past the cap an
/// upload is refused straight away with 503 and `Retry-After`, and the SDK
/// keeps its reports for later. Without one, a burst queues for the database
/// pool until every request in it times out, after its work has been done.
///
/// Work is checking the key, and later everything after the body has
/// arrived. Waiting for a slow phone to send its body isn't counted, or a
/// few hundred open connections would shut everyone else out.
final class IngestGate: Sendable {
    /// About a quarter of a second of work on the smallest server.
    static let defaultLimit = 512

    static func limit(_ raw: String? = Environment.get("INGEST_MAX_IN_FLIGHT")) -> Int {
        guard let raw, let value = Int(raw.trimmingCharacters(in: .whitespaces)), value >= 1 else {
            return defaultLimit
        }
        return value
    }

    /// Spread out, so refused phones don't all come back together. Over 30
    /// seconds, so the SDK ends its drain instead of holding the app awake.
    static let retryAfterSeconds = 60...300

    private let limit: Int
    private let working = NIOLockedValueBox(0)

    init(limit: Int = IngestGate.limit()) {
        self.limit = limit
    }

    func run<T>(_ work: () async throws -> T) async throws -> T {
        let admitted = working.withLockedValue { count in
            guard count < limit else { return false }
            count += 1
            return true
        }
        guard admitted else {
            throw Abort(
                .serviceUnavailable,
                headers: ["Retry-After": "\(Int.random(in: Self.retryAfterSeconds))"],
                reason: "Too many uploads at once")
        }
        defer { working.withLockedValue { $0 -= 1 } }
        return try await work()
    }
}

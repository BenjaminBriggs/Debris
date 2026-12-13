import Vapor

/// One symbol upload at a time per process. Decoding a 50 MB upload builds
/// hundreds of thousands of strings and re-encodes them per map — a few
/// hundred MB at peak — so two or three concurrent CI uploads could OOM a
/// small container. Uploads queue FIFO; past `maxWaiting` queued, a request
/// is refused with 503 and Retry-After (debris-symbols retries).
actor SymbolUploadGate {
    static let shared = SymbolUploadGate()

    let maxWaiting: Int
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(maxWaiting: Int = 8) {
        self.maxWaiting = maxWaiting
    }

    func withPermit<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        if busy {
            guard waiters.count < maxWaiting else {
                throw Abort(
                    .serviceUnavailable, headers: ["Retry-After": "5"],
                    reason: "Another symbol upload is in progress; retry shortly")
            }
            // `release()` hands the permit straight to the next waiter.
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        defer { release() }
        return try await body()
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

import Foundation
import PostgresNIO
import Vapor

/// Checks every ingest endpoint shares beyond the typed decode: data that
/// decodes fine but that Postgres will refuse to store.
///
/// Why it matters: the SDK treats 5xx as transient and resends the same batch
/// on every drain, so a batch Postgres can never store used to stall that
/// device's whole queue. A 422 makes the SDK split the batch and drop only
/// the report it can't send.
enum IngestGuards {
    /// True when any JSON string in `body` holds U+0000. Postgres rejects
    /// NUL in both text and jsonb. Valid JSON can only carry it as the
    /// escape `\u0000` (a raw control byte inside a string fails the decode),
    /// so this scans escapes rather than walking every decoded field. Call
    /// it only on a body that already decoded: outside strings, a backslash
    /// can't appear in valid JSON.
    static func containsNUL(_ body: Data) -> Bool {
        let backslash = UInt8(ascii: "\\")
        let u = UInt8(ascii: "u")
        let zero = UInt8(ascii: "0")
        return body.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            var index = 0
            let end = bytes.count
            while index < end {
                guard bytes[index] == backslash else {
                    index += 1
                    continue
                }
                // Every backslash starts an escape; the next byte is part of
                // it, so `\\u0000` (an escaped backslash, then text) is skipped.
                if index + 5 < end, bytes[index + 1] == u,
                   bytes[index + 2] == zero, bytes[index + 3] == zero,
                   bytes[index + 4] == zero, bytes[index + 5] == zero {
                    return true
                }
                index += 2
            }
            return false
        }
    }

    /// Runs `body`, turning a Postgres data exception (SQLSTATE class 22:
    /// bad encoding, a value out of range, malformed JSON) into a 422. Such
    /// a batch can never be stored, so a 500 would only make the SDK resend
    /// it forever. Other errors pass through unchanged.
    static func rejectingDataExceptions<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        do {
            return try await body()
        } catch let error as PSQLError {
            guard let state = error.sqlState, state.hasPrefix("22") else { throw error }
            throw Abort(.unprocessableEntity, reason: "A value can't be stored (SQLSTATE \(state))")
        }
    }
}

extension PSQLError {
    /// The five-character SQLSTATE, the one part of a server error that never
    /// quotes row data (DETAIL and the statement can).
    var sqlState: String? {
        serverInfo?[.sqlState]
    }
}

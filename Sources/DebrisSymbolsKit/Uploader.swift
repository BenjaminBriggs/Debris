import Foundation

#if os(macOS)
/// POSTs symbol-map payloads to `<base-url>/api/v1/symbols` with the app's
/// symbols key, gzip-compressed. Network errors, 5xx and 429 are retried
/// with backoff (a proxy 502 during a deploy shouldn't fail an archive);
/// any other status fails at once with the server's message.
public enum Uploader {
    /// The server's reply. `kept` counts maps the server kept because the
    /// stored map for that UUID had more symbols (a stripped re-upload);
    /// absent from servers that predate it.
    public struct Result: Decodable, Equatable, Sendable {
        public let accepted: Int
        public let updated: Int
        public let kept: Int?
    }

    public struct Failure: Error, CustomStringConvertible {
        public let status: Int?
        public let detail: String

        public var description: String {
            "upload failed: " + (status.map { "HTTP \($0) " } ?? "") + detail
        }
    }

    public static let maxAttempts = 3

    public static func upload(
        _ payload: SymbolUploadPayload,
        to baseURL: URL,
        apiKey: String,
        session: URLSession = URLSession(configuration: .ephemeral),
        sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) async throws -> Result {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var request = URLRequest(url: baseURL.appendingPathComponent("api/v1/symbols"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.httpBody = try Gzip.compress(encoder.encode(payload))

        var lastFailure = Failure(status: nil, detail: "no attempt made")
        for attempt in 1...maxAttempts {
            do {
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let body = String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                switch status {
                case 200..<300:
                    guard let result = try? JSONDecoder().decode(Result.self, from: data) else {
                        throw Failure(status: status, detail: "unexpected response: \(body)")
                    }
                    return result
                case 429, 500..<600:
                    lastFailure = Failure(status: status, detail: body)
                default:
                    throw Failure(status: status, detail: body)
                }
            } catch let failure as Failure {
                throw failure
            } catch {
                lastFailure = Failure(status: nil, detail: "\(error.localizedDescription)")
            }
            if attempt < maxAttempts {
                await sleep(Double(1 << (attempt - 1)))
            }
        }
        throw lastFailure
    }
}
#endif

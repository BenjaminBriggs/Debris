import Foundation

#if os(macOS)
/// POSTs an encoded payload to `<base-url>/api/v1/symbols` with the app's
/// `X-API-Key`. Callers get the status and body back so failures can surface
/// the server's error message verbatim.
public enum Uploader {
    public struct Response: Sendable {
        public let status: Int
        public let body: String
    }

    public static func upload(
        _ body: Data, to baseURL: URL, apiKey: String
    ) async throws -> Response {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/v1/symbols"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return Response(
            status: status,
            body: String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
#endif

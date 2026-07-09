import Vapor

/// Password-gates the dashboard. The password comes from DASHBOARD_PASSWORD;
/// a successful login marks the (signed, in-memory) session.
struct DashboardAuthMiddleware: AsyncMiddleware {
    static let sessionKey = "debris_authenticated"

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        guard request.session.data[Self.sessionKey] == "true" else {
            return request.redirect(to: "/dashboard/login")
        }
        return try await next.respond(to: request)
    }
}

/// Belt and braces for the "no external requests" guarantee: even if a
/// template ever slipped in a remote asset, the browser would refuse it.
struct SecurityHeadersMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        let response = try await next.respond(to: request)
        response.headers.replaceOrAdd(
            name: .contentSecurityPolicy,
            value: "default-src 'self'; img-src 'self' data:; style-src 'self'"
        )
        response.headers.replaceOrAdd(name: .xContentTypeOptions, value: "nosniff")
        response.headers.replaceOrAdd(name: .xFrameOptions, value: "DENY")
        return response
    }
}

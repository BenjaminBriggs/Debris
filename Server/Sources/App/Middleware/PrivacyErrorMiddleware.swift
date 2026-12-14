import PostgresNIO
import Vapor

/// Vapor's default `ErrorMiddleware`, minus what it logs. The default logs
/// every 4xx/5xx at `warning` with the full URL (query string included) and
/// the User-Agent — so each ingest 401/413/429 wrote a wall-clock line with
/// the SDK's UA (app name, build, OS), and a 500 during the OIDC callback
/// wrote `?code=…&state=…`. This one logs the status and the matched route
/// *template* (`POST /dashboard/access/:id/delete`), nothing from the
/// request itself, through the application logger so no client-supplied
/// `X-Request-Id` rides along either. 4xx are client mistakes and log at
/// `debug`; only 5xx — server faults worth a page — log at `error`.
enum PrivacyErrorMiddleware {
    struct ErrorBody: Codable {
        let error: Bool
        let reason: String
    }

    /// What a 5xx may log about its error. A Postgres error's debug form
    /// carries DETAIL, which quotes the failing row (install token and all),
    /// so only its error code and SQLSTATE are logged.
    static func loggable(_ error: any Error) -> String {
        if let psql = error as? PSQLError {
            return "PSQLError(code: \(psql.code), sqlState: \(psql.sqlState ?? "none"))"
        }
        return String(reflecting: error)
    }

    static func make(environment: Environment) -> ErrorMiddleware {
        ErrorMiddleware { req, error in
            let status: HTTPResponseStatus
            let reason: String
            var headers: HTTPHeaders
            switch error {
            case let abort as any AbortError:
                (status, reason, headers) = (abort.status, abort.reason, abort.headers)
            case let debuggable as any DebuggableError:
                (status, reason, headers) = (.internalServerError, debuggable.reason, [:])
            default:
                // Hide internals from clients in release builds.
                reason = environment.isRelease ? "Something went wrong." : String(describing: error)
                (status, headers) = (.internalServerError, [:])
            }

            let route = req.route?.description ?? "\(req.method.rawValue) <no route>"
            let logger = req.application.logger
            if status.code >= 500 {
                logger.error("\(status.code) \(route): \(loggable(error))")
            } else {
                logger.debug("\(status.code) \(route)")
            }

            let body: Response.Body
            do {
                let data = try JSONEncoder().encode(ErrorBody(error: true, reason: reason))
                body = .init(data: data)
                headers.contentType = .json
            } catch {
                body = .init(string: reason)
                headers.contentType = .plainText
            }
            return Response(status: status, headers: headers, body: body)
        }
    }
}

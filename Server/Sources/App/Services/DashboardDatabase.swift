import Fluent
import FluentPostgresDriver
import PostgresNIO
import Vapor

/// The dashboard's own connections. Two reasons to keep them apart from the
/// pool uploads use: a page waiting on a slow query can't hold a connection
/// an upload needs, and Postgres itself stops any page query after
/// `pageTimeoutSeconds`, so a search that reads a year of reports ends
/// instead of slowing everything else down.
enum DashboardDatabase {
    static let pageTimeoutSeconds = 30
    /// Opened on demand, per event loop. A page uses one at a time.
    static let maxConnectionsPerEventLoop = 2

    static func configuration(from base: SQLPostgresConfiguration) -> SQLPostgresConfiguration {
        var configuration = base
        configuration.coreConfiguration.options.additionalStartupParameters.append(
            ("statement_timeout", "\(pageTimeoutSeconds * 1000)"))
        return configuration
    }
}

extension DatabaseID {
    static let dashboard = DatabaseID(string: "dashboard")
}

extension Request {
    var dashboardDB: any Database { db(.dashboard) }
}

/// Answers a page whose query Postgres stopped (SQLSTATE 57014) with a page
/// that says so, in place of the JSON a failed API call gets.
struct SlowPageMiddleware: AsyncMiddleware {
    struct Context: Codable {
        let heading: String
        let message: String
        let back: String
    }

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        do {
            return try await next.respond(to: request)
        } catch let error as PSQLError where error.sqlState == "57014" {
            let route = request.route?.description ?? "dashboard page"
            request.application.logger.warning(
                "\(route) was stopped after \(DashboardDatabase.pageTimeoutSeconds) seconds")
            let rendered: EventLoopFuture<View> = request.view.render("message", Context(
                heading: "This page took too long",
                message: "Debris stops a page after \(DashboardDatabase.pageTimeoutSeconds) seconds "
                    + "so it can't slow uploads down. A narrower search or filter usually works.",
                back: "/dashboard"
            ))
            let view = try await rendered.get()
            let response = Response(status: .serviceUnavailable, body: .init(buffer: view.data))
            response.headers.contentType = .html
            return response
        }
    }
}

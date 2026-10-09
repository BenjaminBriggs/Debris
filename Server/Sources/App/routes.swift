import Vapor

func routes(_ app: Application) throws {
    app.get { req in
        req.redirect(to: "/dashboard")
    }

    try app.register(collection: IngestController())
    try app.register(collection: MetricsController())
    try app.register(collection: SymbolsController())
    // Sessions exist for the dashboard only: on the API routes the sessions
    // middleware would turn any request carrying an unknown session cookie
    // into a fresh `_fluent_sessions` row — unauthenticated row inserts.
    var sessionMiddleware: [any Middleware] = [app.sessions.middleware]
    if app.environment == .production {
        sessionMiddleware.insert(
            SecureSessionCookieMiddleware(cookieName: app.sessions.configuration.cookieName),
            at: 0
        )
    }
    try app.register(collection: DashboardController(sessionMiddleware: sessionMiddleware))
}

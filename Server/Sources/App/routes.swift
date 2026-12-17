import Vapor

func routes(_ app: Application, roles: Set<ServerRole> = Set(ServerRole.allCases)) throws {
    // Every role answers health checks; a route outside this process's roles
    // isn't registered, so it is a 404 rather than a guarded page.
    try app.register(collection: HealthController())
    if roles.contains(.ingest) {
        let gate = IngestGate()
        try app.register(collection: IngestController(gate: gate))
        try app.register(collection: MetricsController(gate: gate))
    }
    if roles.contains(.symbols) {
        try app.register(collection: SymbolsController())
    }
    guard roles.contains(.dashboard) else { return }
    app.get { req in
        req.redirect(to: "/dashboard")
    }
    // Sessions exist for the dashboard only: on the API routes the sessions
    // middleware would turn any request carrying an unknown session cookie
    // into a fresh `_fluent_sessions` row — unauthenticated row inserts.
    var sessionMiddleware: [any Middleware] = [app.sessions.middleware]
    if app.environment.isHardened {
        sessionMiddleware.insert(
            SecureSessionCookieMiddleware(cookieName: app.sessions.configuration.cookieName),
            at: 0
        )
    }
    try app.register(collection: DashboardController(
        sessionMiddleware: sessionMiddleware,
        summaries: app.environment == .testing ? .rebuildOnEveryPage : .adaptive
    ))
}

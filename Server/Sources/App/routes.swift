import Vapor

func routes(_ app: Application) throws {
    app.middleware.use(app.sessions.middleware)

    app.get { req in
        req.redirect(to: "/dashboard")
    }

    try app.register(collection: IngestController())
    try app.register(collection: MetricsController())
    try app.register(collection: SymbolsController())
    try app.register(collection: DashboardController())
}

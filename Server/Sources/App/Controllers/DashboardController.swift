import Vapor

/// Registers the dashboard: auth screens outside the session middleware,
/// every other screen behind it. The per-screen controllers live in
/// Controllers/Dashboard/; shared row types and helpers in DashboardShared.
struct DashboardController: RouteCollection {
    /// The sessions middleware (plus production cookie hardening), applied to
    /// the dashboard group only — see routes.swift.
    let sessionMiddleware: [any Middleware]
    let summaries: SummaryRefresher.Policy

    static let pageSize = 50
    /// Largest page for which `page * pageSize + 1` still fits in Int, so
    /// offset arithmetic can never overflow (and trap) on a crafted `?page=`.
    static let maxPage = (Int.max - 1) / pageSize
    /// k-suppression floor: distinct-user counts and signature-scoped
    /// breakdown buckets below this render as "<5", never exact (privacy).
    static let userCountFloor = 5

    func boot(routes: RoutesBuilder) throws {
        let dashboard = routes.grouped("dashboard").grouped(sessionMiddleware)
        try dashboard.register(collection: DashboardAuthController())

        let authed = dashboard.grouped(
            DashboardAuthMiddleware(), SlowPageMiddleware(), SummaryMiddleware(policy: summaries))
        try authed.register(collection: OverviewController())
        try authed.register(collection: CrashesController())
        try authed.register(collection: GroupsController())
        try authed.register(collection: VersionsController())
        try authed.register(collection: AppsAdminController())
        try authed.register(collection: AccessController())
        try authed.register(collection: OpsController())
        try authed.register(collection: ExportsController())
        try authed.register(collection: DigestController())
        try authed.register(collection: ThemeController())
    }
}

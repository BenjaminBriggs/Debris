import FluentPostgresDriver
import NIOSSL
import Vapor

/// Which command this process was launched to run. Vapor boots every
/// lifecycle handler before executing *any* command, so long-running
/// background work must check that it is actually serving — otherwise
/// `migrate-locked`, `register-app`, `purge` and friends each start a
/// retention pass (against a schema that may be mid-migration).
enum LaunchCommand {
    /// True for `serve` or no command at all (Vapor's default command is
    /// `serve`, so leading flags like `--port` also mean serve). `--env` has
    /// already been stripped by `Environment.detect`.
    static func runsServer(_ arguments: [String]) -> Bool {
        guard let command = arguments.dropFirst().first else { return true }
        return command == "serve" || command.hasPrefix("-")
    }

    /// Whether configure.swift registers the retention scheduler and the
    /// demo seeder: serving, outside tests (which drive the purge directly).
    static func runsBackgroundWork(in environment: Environment) -> Bool {
        environment != .testing && runsServer(environment.arguments)
    }
}

/// What this process serves, from `DEBRIS_ROLES` (comma-separated; default
/// everything). One small server runs all of it. A bigger deployment runs
/// the endpoint devices reach (`ingest`) apart from everything the team uses
/// (`dashboard,symbols,jobs`), so a heavy page can't slow uploads down and
/// the dashboard never has to face the internet. Both share one database.
enum ServerRole: String, CaseIterable, Sendable {
    /// `POST /api/v1/reports` and `/api/v1/metrics`: the only routes devices call.
    case ingest
    /// `/dashboard`, its assets and OIDC sign-in.
    case dashboard
    /// `POST /api/v1/symbols`, called from CI.
    case symbols
    /// Scheduled work: retention, and the daily summaries pages read.
    case jobs

    struct Unknown: Error, CustomStringConvertible {
        let names: [String]
        var description: String {
            "DEBRIS_ROLES has unknown roles: \(names.joined(separator: ", ")). "
                + "Use any of \(ServerRole.allCases.map(\.rawValue).joined(separator: ", "))"
        }
    }

    /// Unset or blank means every role. A name that isn't a role is an error:
    /// ignoring a typo would silently leave, say, retention running nowhere.
    static func parse(_ raw: String?) throws -> Set<ServerRole> {
        let names = (raw ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { $0.isEmpty == false }
        guard names.isEmpty == false else { return Set(allCases) }
        let unknown = names.filter { ServerRole(rawValue: $0) == nil }
        guard unknown.isEmpty else { throw Unknown(names: unknown) }
        return Set(names.compactMap(ServerRole.init(rawValue:)))
    }

    static func current() throws -> Set<ServerRole> {
        try parse(Environment.get("DEBRIS_ROLES"))
    }
}

/// The origin the team opens the dashboard on, for OIDC redirect URIs:
/// `DASHBOARD_BASE_URL`, or `PUBLIC_BASE_URL` when one host serves both.
enum DashboardBaseURL {
    static func current() -> String {
        PublicBaseURL.normalized(Environment.get("DASHBOARD_BASE_URL")) ?? PublicBaseURL.current()
    }
}

/// The public origin apps upload to — baked into generated DebrisConfig.plist
/// files, and the dashboard's origin too unless `DASHBOARD_BASE_URL` is set.
enum PublicBaseURL {
    /// Development convenience only: production refuses to boot without a
    /// valid https `PUBLIC_BASE_URL` (`ProductionConfig`), so a shipped plist
    /// can never point at localhost.
    static let developmentDefault = "http://localhost:8080"

    /// Trailing slashes stripped (so `<base>/api/v1/reports` never doubles
    /// one); nil when unset or empty.
    static func normalized(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespaces), value.isEmpty == false else {
            return nil
        }
        while value.hasSuffix("/") { value.removeLast() }
        return value.isEmpty ? nil : value
    }

    static func current() -> String {
        normalized(Environment.get("PUBLIC_BASE_URL")) ?? developmentDefault
    }
}

extension Environment {
    /// Production's guards (config validation, HSTS, Secure cookies,
    /// https-only OIDC, the bootstrap lock) apply everywhere except
    /// `development` and `testing`. Gating on `== .production` left a
    /// `staging` deploy with none of them.
    var isHardened: Bool {
        name != Environment.development.name && name != Environment.testing.name
    }
}

/// Startup validation for hardened environments (see
/// `Environment.isHardened`): every missing or unsafe setting is
/// reported at once and the server refuses to boot, instead of falling back
/// to development defaults (a localhost database, a localhost plist
/// endpoint, a dashboard with no sign-in, demo data in a real instance).
enum ProductionConfig {
    struct Invalid: Error, CustomStringConvertible {
        let problems: [String]

        var description: String {
            "Refusing to start in production:\n" + problems.map { "  - \($0)" }.joined(separator: "\n")
        }
    }

    static func problems(in environment: [String: String]) -> [String] {
        func value(_ key: String) -> String? {
            guard let raw = environment[key]?.trimmingCharacters(in: .whitespaces), raw.isEmpty == false
            else { return nil }
            return raw
        }
        func isHTTPS(_ url: String) -> Bool {
            guard let components = URLComponents(string: url) else { return false }
            return components.scheme?.lowercased() == "https" && components.host?.isEmpty == false
        }

        var problems: [String] = []
        var roles = Set(ServerRole.allCases)
        do {
            roles = try ServerRole.parse(environment["DEBRIS_ROLES"])
        } catch {
            problems.append("\(error)")
        }
        if let url = value("DATABASE_URL") {
            let plaintextAllowed = ["1", "true", "yes", "on"]
                .contains(value("DATABASE_ALLOW_PLAINTEXT")?.lowercased() ?? "")
            if value("DATABASE_CA_FILE") == nil, plaintextAllowed == false,
               DatabaseSettings.isRemoteWithoutRequiredTLS(url) {
                problems.append(
                    "DATABASE_URL names a remote host without sslmode=require (or verify-ca/verify-full); "
                        + "the default silently falls back to plaintext. Set it, set DATABASE_CA_FILE, "
                        + "or set DATABASE_ALLOW_PLAINTEXT=true for a private network"
                )
            }
        } else {
            problems.append("DATABASE_URL is required")
        }
        if let base = PublicBaseURL.normalized(environment["PUBLIC_BASE_URL"]) {
            if isHTTPS(base) == false {
                problems.append("PUBLIC_BASE_URL must be an https URL (it is baked into shipped apps)")
            }
        } else if roles.contains(.dashboard) {
            // Only the dashboard writes it anywhere (into generated plists).
            problems.append("PUBLIC_BASE_URL is required (the https origin apps upload to)")
        }
        if let base = PublicBaseURL.normalized(environment["DASHBOARD_BASE_URL"]), isHTTPS(base) == false {
            problems.append("DASHBOARD_BASE_URL must be an https URL")
        }
        if roles.contains(.dashboard) {
            if let issuer = value("OIDC_ISSUER") {
                if isHTTPS(issuer) == false {
                    problems.append("OIDC_ISSUER must be an https URL")
                }
            } else {
                problems.append("OIDC_ISSUER is required (dashboard sign-in)")
            }
            for key in ["OIDC_CLIENT_ID", "OIDC_CLIENT_SECRET"] where value(key) == nil {
                problems.append("\(key) is required (dashboard sign-in)")
            }
        }
        if DemoData.isEnabled(environment) {
            problems.append("DEMO_SEED must not be enabled in production")
        }
        if value("LOG_LEVEL")?.lowercased() == "trace" {
            problems.append(
                "LOG_LEVEL=trace logs every request head (URL and headers); use debug or above"
            )
        }
        return problems
    }

    static func validate(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        let problems = problems(in: environment)
        guard problems.isEmpty else { throw Invalid(problems: problems) }
    }
}

/// Postgres connection settings beyond the URL.
enum DatabaseSettings {
    /// fluent-postgres defaults to one connection per event loop, which makes
    /// the pool exactly as wide as the CPU count: on a 2-vCPU host one slow
    /// dashboard scan or retention batch left ingest waiting out the pool
    /// timeout. Overridable with `DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP`
    /// (mind Postgres' `max_connections` across replicas).
    static let defaultMaxConnectionsPerEventLoop = 4

    static func maxConnectionsPerEventLoop(_ raw: String?) -> Int {
        guard let raw, let value = Int(raw.trimmingCharacters(in: .whitespaces)), value >= 1 else {
            return defaultMaxConnectionsPerEventLoop
        }
        return value
    }

    /// The parsed `DATABASE_URL` (TLS from its `sslmode`/`tlsmode`), plus:
    ///
    /// - `TimeZone=UTC` on every connection. Day buckets are DATEs derived
    ///   from `CURRENT_DATE` and `::date` casts, which use the session time
    ///   zone — correct only if that zone is UTC, whatever the server default.
    /// - `DATABASE_CA_FILE`: a PEM bundle to trust for the database's
    ///   certificate (managed Postgres with a private CA). Setting it
    ///   requires TLS with full verification, overriding `sslmode`.
    /// True for a TCP `DATABASE_URL` whose host is off this machine and whose
    /// TLS mode isn't `require`, `verify-ca` or `verify-full`. Loopback and
    /// single-label hosts (a Compose service name like `postgres`) count as
    /// local; Unix sockets carry no TLS. Mirrors PostgresKit's parsing: the
    /// last of `tlsmode`/`sslmode`/`ssl`/`tls` wins, and none means `prefer`.
    static func isRemoteWithoutRequiredTLS(_ url: String) -> Bool {
        guard let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(),
              ["postgres", "postgresql", "postgres+tcp", "postgresql+tcp"].contains(scheme),
              let host = components.host?.lowercased(), host.isEmpty == false
        else { return false }
        let local = host == "localhost" || host == "::1" || host == "[::1]"
            || host.hasPrefix("127.")
            || (host.contains(".") == false && host.contains(":") == false)
        guard local == false else { return false }
        let mode = (components.queryItems ?? [])
            .last { ["tlsmode", "sslmode", "ssl", "tls"].contains($0.name.lowercased()) }?
            .value?.lowercased()
        return ["require", "verify-ca", "verify-full"].contains(mode ?? "prefer") == false
    }

    static func postgresConfiguration(url: String, caFile: String?) throws -> SQLPostgresConfiguration {
        var configuration = try SQLPostgresConfiguration(url: url)
        configuration.coreConfiguration.options.additionalStartupParameters.append(("TimeZone", "UTC"))
        if let caFile = caFile?.trimmingCharacters(in: .whitespaces), caFile.isEmpty == false {
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.trustRoots = .file(caFile)
            configuration.coreConfiguration.tls = .require(try NIOSSLContext(configuration: tls))
        }
        return configuration
    }
}

extension Application {
    private struct PostgresConfigurationKey: StorageKey {
        typealias Value = SQLPostgresConfiguration
    }

    /// The configuration the pool was built from — `migrate-locked` opens its
    /// lock connection outside the pool with it.
    var postgresConfiguration: SQLPostgresConfiguration? {
        get { storage[PostgresConfigurationKey.self] }
        set { storage[PostgresConfigurationKey.self] = newValue }
    }
}

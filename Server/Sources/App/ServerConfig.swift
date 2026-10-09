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

/// The public origin clients reach the server on — baked into generated
/// DebrisConfig.plist files and the OIDC redirect URI.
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

/// Startup validation for `.production`: every missing or unsafe setting is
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
        if value("DATABASE_URL") == nil {
            problems.append("DATABASE_URL is required")
        }
        if let base = PublicBaseURL.normalized(environment["PUBLIC_BASE_URL"]) {
            if isHTTPS(base) == false {
                problems.append("PUBLIC_BASE_URL must be an https URL (it is baked into shipped apps)")
            }
        } else {
            problems.append("PUBLIC_BASE_URL is required (the https origin apps upload to)")
        }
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

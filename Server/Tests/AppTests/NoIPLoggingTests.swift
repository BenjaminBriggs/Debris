import DebrisModels
import Logging
import XCTVapor

@testable import App

/// The flagship privacy claim — "client IPs are never read, stored, or
/// logged" — was previously enforced only by a comment in configure.swift.
/// Two machine checks make it regress loudly:
///
/// 1. Boot the real HTTP server on loopback with a capturing LogHandler at
///    trace and drive ingest, dashboard, and error paths: no log line may
///    carry the peer address (the one "Server starting on 127.0.0.1" bind
///    line is the server's own address, not a client's, and is allowed).
/// 2. Scan the server source for any *code* reference to `remoteAddress`
///    (comments are stripped — the privacy note in configure.swift itself
///    names the API).
final class NoIPLoggingTests: XCTestCase {
    /// Collects every rendered log line (message + metadata) across threads.
    final class LogStore: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        func append(_ line: String) {
            lock.lock()
            defer { lock.unlock() }
            lines.append(line)
        }

        func all() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return lines
        }
    }

    struct CapturingLogHandler: LogHandler {
        let store: LogStore
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .trace

        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }

        func log(
            level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
            source: String, file: String, function: String, line: UInt
        ) {
            let merged = self.metadata.merging(metadata ?? [:]) { _, new in new }
            store.append("\(level) \(message) \(merged)")
        }
    }

    static let queryMarker = "QUERYMARKER7f3c"
    static let userAgentMarker = "UAMARKER/9.9 CFNetwork Darwin"

    func testNoClientAddressReachesTheLogsAtTrace() async throws {
        // Deterministic 503 on the login page regardless of OIDC env other
        // test classes may have set (they re-set it in their own setUp).
        unsetenv("OIDC_ISSUER")
        unsetenv("OIDC_CLIENT_ID")
        unsetenv("OIDC_CLIENT_SECRET")
        let app = try await Application.make(.testing)
        try await configure(app)
        let store = LogStore()
        app.logger = Logger(label: "no-ip-test") { _ in
            CapturingLogHandler(store: store)
        }
        do {
            try await app.autoRevert()
            try await app.autoMigrate()
            let registered = AppModel(name: "Demo", bundleID: "com.example.demo")
            try await registered.create(on: app.db)

            // A real loopback server, not the in-memory transport: the
            // connection genuinely has a peer address to leak.
            let running = try app.testable(method: .running(hostname: "127.0.0.1", port: 8791))

            // Error paths are where ad-hoc "log the request" additions land.
            // Vapor's default error middleware logged the full URL and the
            // User-Agent on every one; the markers below must never surface.
            try await running.test(
                .POST, "/api/v1/reports?\(Self.queryMarker)=1",
                beforeRequest: { req in
                    req.headers.replaceOrAdd(name: .userAgent, value: Self.userAgentMarker)
                },
                afterResponse: { res async in
                    XCTAssertEqual(res.status, .unauthorized)
                }
            )
            try await running.test(.POST, "/api/v1/reports", beforeRequest: { req in
                req.headers.replaceOrAdd(name: "X-API-Key", value: registered.apiKey)
                req.headers.contentType = .json
                req.body = ByteBuffer(string: "not json")
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .badRequest)
            })
            let body = try CrashReportCoding.encoder().encode(TestFixtures.submission())
            try await running.test(.POST, "/api/v1/reports", beforeRequest: { req in
                req.headers.replaceOrAdd(name: "X-API-Key", value: registered.apiKey)
                req.headers.contentType = .json
                req.body = ByteBuffer(data: body)
            }, afterResponse: { res async in
                XCTAssertEqual(res.status, .accepted)
            })
            // The real-server client follows the login redirect; with OIDC
            // unconfigured the login page 503s — another error path driven.
            try await running.test(.GET, "/dashboard", afterResponse: { res async in
                XCTAssertEqual(res.status, .serviceUnavailable)
            })
            try await running.test(
                .GET, "/nonexistent?\(Self.queryMarker)=1",
                beforeRequest: { req in
                    req.headers.replaceOrAdd(name: .userAgent, value: Self.userAgentMarker)
                },
                afterResponse: { res async in
                    XCTAssertEqual(res.status, .notFound)
                }
            )
            try await running.test(
                .GET, "/dashboard/auth/callback?code=\(Self.queryMarker)&state=x",
                beforeRequest: { req in
                    req.headers.replaceOrAdd(name: .userAgent, value: Self.userAgentMarker)
                },
                afterResponse: { _ async in }
            )
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()

        let lines = store.all()
        XCTAssertFalse(lines.isEmpty, "expected the capturing handler to see log traffic")
        // Errors are still visible to the operator — as status + route template.
        XCTAssertTrue(
            lines.contains { $0.contains("401 POST /api/v1/reports") },
            "expected the 401 to be logged by status and route"
        )
        for line in lines {
            // Vapor's HTTP decoder dumps whole request heads at trace — a
            // debugging level production refuses (ProductionConfig). From
            // debug up, no request content may appear.
            if line.hasPrefix("trace ") == false {
                XCTAssertFalse(line.contains(Self.queryMarker), "query string in log line: \(line)")
                XCTAssertFalse(line.contains(Self.userAgentMarker), "User-Agent in log line: \(line)")
            }
            XCTAssertFalse(
                line.contains("remoteAddress"),
                "log line mentions remoteAddress: \(line)"
            )
            // The peer of every request above renders as
            // 127.0.0.1:<ephemeral port>. The server's own address —
            // 127.0.0.1:8791 exactly — legitimately appears in the bind
            // announcement and in trace-logged Host headers; once those are
            // stripped, any remaining loopback occurrence is a client
            // address leaking.
            let withoutServerAddress = line.replacingOccurrences(
                of: "127.0.0.1:8791", with: "<server>"
            )
            XCTAssertFalse(
                withoutServerAddress.contains("127.0.0.1"),
                "client-looking address in log line: \(line)"
            )
        }
    }

    func testNoCodeReferencesRemoteAddress() throws {
        let sourcesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // AppTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("Sources/App")
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: sourcesURL, includingPropertiesForKeys: nil)
        )
        var scanned = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            scanned += 1
            XCTAssertFalse(
                Self.strippingComments(from: source).contains("remoteAddress"),
                "\(url.lastPathComponent) references remoteAddress outside a comment"
            )
        }
        XCTAssertGreaterThan(scanned, 20, "source scan found suspiciously few files")
    }

    /// Removes // line comments and (nesting) /* block comments — enough to
    /// let the privacy comment in configure.swift name the API it forbids.
    static func strippingComments(from source: String) -> String {
        var result = ""
        var blockDepth = 0
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            var rest = Substring(line)
            var kept = ""
            while rest.isEmpty == false {
                if blockDepth > 0 {
                    if let close = rest.range(of: "*/") {
                        // A nested open before this close deepens the block.
                        if let open = rest.range(of: "/*"),
                            open.lowerBound < close.lowerBound {
                            blockDepth += 1
                            rest = rest[open.upperBound...]
                        } else {
                            blockDepth -= 1
                            rest = rest[close.upperBound...]
                        }
                    } else {
                        rest = ""
                    }
                    continue
                }
                let lineComment = rest.range(of: "//")
                let blockOpen = rest.range(of: "/*")
                if let blockOpen,
                    lineComment == nil || blockOpen.lowerBound < lineComment!.lowerBound {
                    kept += rest[..<blockOpen.lowerBound]
                    blockDepth = 1
                    rest = rest[blockOpen.upperBound...]
                } else if let lineComment {
                    kept += rest[..<lineComment.lowerBound]
                    rest = ""
                } else {
                    kept += rest
                    rest = ""
                }
            }
            result += kept + "\n"
        }
        return result
    }
}

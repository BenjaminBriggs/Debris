import DebrisModels
import Foundation
import Testing

@testable import Debris

#if canImport(MetricKit)
import MetricKit

// MetricKit 27's diagnostic types are Codable structs with no public
// memberwise init, so tests decode JSON fixtures shaped like the real
// payloads (key names verified against the real `init(from:)` on the
// iOS 27 simulator). The suite is @available-gated: it runs on the 27.0
// simulator (and macOS 27 hosts) and reports skipped on older hosts.
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
enum AppleFixture {
    static func report(_ name: String) throws -> MetricKit.DiagnosticReport {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "json")
        )
        return try JSONDecoder().decode(
            MetricKit.DiagnosticReport.self, from: Data(contentsOf: url)
        )
    }
}

@Suite struct DiagnosticMapperTests {
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func mapsCrashDiagnostic() throws {
        let diagnosticReport = try AppleFixture.report("crash-diagnostic-report")
        let report = try #require(
            DiagnosticMapper.report(from: diagnosticReport, collects: .crashes)
        )

        #expect(report.appBundleID == "com.example.demo")
        #expect(report.appVersion == "1.2.0")
        #expect(report.buildNumber == "42")
        #expect(report.osVersion == "27.0")
        #expect(report.platform == "iOS")
        #expect(report.deviceModel == "iPhone15,3")
        #expect(report.platformArchitecture == "arm64")
        #expect(report.isTestFlightApp == true)
        #expect(report.lowPowerModeEnabled == true)
        #expect(report.windowStart == diagnosticReport.timeRange.start)
        #expect(report.windowEnd == diagnosticReport.timeRange.end)

        let crash = try #require(report.diagnostics.first)
        #expect(report.diagnostics.count == 1)
        #expect(crash.kind == .crash)
        #expect(crash.terminationReason == "Namespace SIGNAL, Code 0xb")
        #expect(crash.terminationCategory == "badAccess")
        #expect(crash.exceptionType == 1)
        #expect(crash.exceptionCode == 13_835_058_055_282_163_713)  // > Int64.max, lossless
        #expect(crash.signal == 11)
        #expect(crash.virtualMemoryRegionInfo?.hasPrefix("0 is not in any region") == true)
        #expect(crash.objcExceptionName == "NSRangeException")
        #expect(crash.objcExceptionClassName == "NSException")
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func convertsTreeStructToStruct() throws {
        let diagnosticReport = try AppleFixture.report("crash-diagnostic-report")
        let report = try #require(
            DiagnosticMapper.report(from: diagnosticReport, collects: .crashes)
        )
        let tree = report.diagnostics[0].callStackTree

        #expect(tree.callStackPerThread == true)
        #expect(tree.threads.count == 2)

        // binaryInfo keyed by canonical uppercase UUID strings (the fixture
        // deliberately uses lowercase; UUID.uuidString canonicalizes).
        #expect(tree.binaryInfo.count == 4)
        #expect(tree.binaryInfo["8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A"]?.name == "DemoApp")
        #expect(tree.binaryInfo.keys.allSatisfy { $0 == $0.uppercased() })

        let attributed = try #require(tree.attributedThread)
        #expect(attributed.threadAttributed == true)
        let frames = attributed.flattenedFrames
        #expect(frames.count == 4)
        #expect(frames[0].binaryUUID == "8EA6FE07-CD91-3D42-BB7A-4E3832AA9E5A")
        #expect(frames[0].offsetIntoBinaryTextSegment == 123)
        #expect(frames[0].sampleCount == 1)
        #expect(frames[3].binaryUUID == "D6E7F8A9-1122-3344-5566-77889900AABB")
        #expect(frames[3].subFrames == nil)  // empty sub-frames become nil (leaf)

        let other = tree.threads[1]
        #expect(other.threadAttributed == false)
        #expect(other.rootFrames[0].offsetIntoBinaryTextSegment == 9_007_199_254_740_993)
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func mapsHangDiagnostic() throws {
        let report = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("hang-diagnostic-report"), collects: .hangs
        ))
        #expect(report.diagnostics[0].kind == .hang)
        #expect(report.diagnostics[0].hangDurationSeconds == 2.5)
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func mapsCPUExceptionDiagnostic() throws {
        let report = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("cpu-exception-diagnostic-report"),
            collects: .cpuExceptions
        ))
        #expect(report.diagnostics[0].kind == .cpuException)
        #expect(report.diagnostics[0].totalCPUTimeSeconds == 90)
        #expect(report.diagnostics[0].totalSampledTimeSeconds == 300)
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func mapsDiskWriteExceptionDiagnostic() throws {
        let report = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("disk-write-exception-diagnostic-report"),
            collects: .diskWriteExceptions
        ))
        #expect(report.diagnostics[0].kind == .diskWriteException)
        #expect(report.diagnostics[0].writesCausedBytes == 50_000_000)
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func mapsAppLaunchDiagnostic() throws {
        let report = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("app-launch-diagnostic-report"),
            collects: .appLaunches
        ))
        #expect(report.diagnostics[0].kind == .appLaunch)
        #expect(report.diagnostics[0].launchDurationSeconds == 8.1)
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    @available(iOS 27.0, *)
    @Test func mapsMemoryExceptionDiagnostic() throws {
        let report = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("memory-exception-diagnostic-report"),
            collects: .memoryExceptions
        ))
        let diagnostic = report.diagnostics[0]
        #expect(diagnostic.kind == .memoryException)
        // Kind + tree only; every scalar field stays nil.
        #expect(diagnostic.terminationReason == nil)
        #expect(diagnostic.exceptionType == nil)
        #expect(diagnostic.signal == nil)
        #expect(diagnostic.callStackTree.threads.count == 1)
        #expect(diagnostic.callStackTree.binaryInfo.count == 2)
    }

    @available(iOS 27.0, *)
    @Test func memoryExceptionIsCollectedByDefault() throws {
        let report = DiagnosticMapper.report(
            from: try AppleFixture.report("memory-exception-diagnostic-report"),
            collects: .default
        )
        #expect(report != nil)
    }
    #endif

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func respectsCollectsFilter() throws {
        let crashReport = try AppleFixture.report("crash-diagnostic-report")
        #expect(DiagnosticMapper.report(from: crashReport, collects: .hangs) == nil)

        let hangReport = try AppleFixture.report("hang-diagnostic-report")
        #expect(DiagnosticMapper.report(from: hangReport, collects: .crashes) == nil)
        #expect(DiagnosticMapper.report(from: hangReport, collects: .default) != nil)
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func reportIDsAreUnique() throws {
        let diagnosticReport = try AppleFixture.report("crash-diagnostic-report")
        let a = try #require(DiagnosticMapper.report(from: diagnosticReport, collects: .crashes))
        let b = try #require(DiagnosticMapper.report(from: diagnosticReport, collects: .crashes))
        #expect(a.reportID != b.reportID)
    }

    /// The crash fixture has `regionFormat`, `pid`, `signpostData`, `states`,
    /// and the ObjC `composedMessage`/`formatString`/`arguments` populated;
    /// none of it may survive the mapper into the wire encoding.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func mapperNeverCarriesPrivacyExcludedFields() throws {
        let report = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("crash-diagnostic-report"), collects: .crashes
        ))
        let data = try CrashReportCoding.encoder()
            .encode(CrashReportSubmission(reports: [report]))
        let json = try #require(String(data: data, encoding: .utf8))

        for excluded in [
            "regionFormat",
            "\"GB\"",  // the region value itself
            "composedMessage",
            "formatString",
            "arguments",
            "user secret",  // ObjC exception message content from the fixture
            "signpostData",
            "purchase",  // signpost name from the fixture
            "states",
            "checkout",  // reported-state label from the fixture
            "\"pid\"",
            "bundleIdentifier",  // carried as appBundleID only
            "24A5355p",  // OS build number deliberately dropped
            "\"address\"",  // absolute frame addresses carry the shared-cache slide
            "4000000000",  // the region table's large addresses
        ] {
            #expect(json.contains(excluded) == false, "wire must never carry \(excluded)")
        }
    }

    /// A stack-overflow-shaped chain is cut at the shared depth while
    /// mapping, keeping the innermost frames, and survives the queue's
    /// encoder.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func deepStacksAreTrimmedToTheWireLimits() async throws {
        let depth = 240  // JSON-decodable by MetricKit, deeper than maxDepth
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/crash-diagnostic-report", withExtension: "json"))
        var fixture = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var crash = try #require(fixture["crashDiagnostic"] as? [String: Any])
        var tree = try #require(crash["callStackTree"] as? [String: Any])
        var chain: [String: Any]?
        for offset in (0..<depth).reversed() {
            var frame: [String: Any] = [
                "binaryUUID": "8ea6fe07-cd91-3d42-bb7a-4e3832aa9e5a",
                "offsetIntoBinaryTextSegment": offset,
                "sampleCount": 1,
            ]
            frame["subFrames"] = chain.map { [$0] } ?? []
            chain = frame
        }
        tree["callStackThreads"] = [["threadAttributed": true, "rootFrames": [chain!]]]
        crash["callStackTree"] = tree
        fixture["crashDiagnostic"] = crash
        let data = try JSONSerialization.data(withJSONObject: fixture)
        let diagnosticReport = try JSONDecoder().decode(MetricKit.DiagnosticReport.self, from: data)

        let report = try #require(DiagnosticMapper.report(from: diagnosticReport, collects: .crashes))
        let mapped = report.diagnostics[0].callStackTree
        #expect(mapped.depth == CallStackTree.Limits.maxDepth)
        #expect(mapped.attributedThread?.flattenedFrames.first?.offsetIntoBinaryTextSegment == 0)

        let pending = FileManager.default.temporaryDirectory
            .appending(component: "debris-deep-stack-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pending) }
        let store = PendingReportStore(directory: pending)
        try await store.save(report)
        #expect(await store.pendingReports() == [report])
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func attachAddsTrailToCrashAndMemoryExceptionOnly() throws {
        let trail = [Breadcrumb(sessionOffsetSeconds: 3, message: "opened checkout")]

        let crash = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("crash-diagnostic-report"), collects: .crashes
        ))
        #expect(DiagnosticMapper.attach(trail, to: [crash])[0].diagnostics[0].breadcrumbs == trail)

        let hang = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("hang-diagnostic-report"), collects: .hangs
        ))
        #expect(DiagnosticMapper.attach(trail, to: [hang])[0].diagnostics[0].breadcrumbs == nil)

        let cpu = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("cpu-exception-diagnostic-report"),
            collects: .cpuExceptions
        ))
        #expect(DiagnosticMapper.attach(trail, to: [cpu])[0].diagnostics[0].breadcrumbs == nil)

        #if os(iOS) && !targetEnvironment(macCatalyst)
        let memory = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("memory-exception-diagnostic-report"),
            collects: .memoryExceptions
        ))
        #expect(DiagnosticMapper.attach(trail, to: [memory])[0].diagnostics[0].breadcrumbs == trail)
        #endif
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test func attachWithEmptyTrailLeavesCrashesUntouched() throws {
        let crash = try #require(DiagnosticMapper.report(
            from: try AppleFixture.report("crash-diagnostic-report"), collects: .crashes
        ))
        #expect(DiagnosticMapper.attach([], to: [crash])[0].diagnostics[0].breadcrumbs == nil)
    }
}
#endif

@Suite struct BootstrapConfigTests {
    @Test func parsesPlistKeys() throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>endpoint_url</key><string>https://crash.example.com/api/v1/reports</string>
            <key>api_key</key><string>dbr_test123</string>
            <key>collects</key><array><string>crashes</string><string>cpu_exceptions</string></array>
        </dict>
        </plist>
        """
        let config = try PropertyListDecoder()
            .decode(BootstrapConfig.self, from: Data(plist.utf8))
        let configuration = try config.configuration()
        #expect(configuration.endpoint.absoluteString == "https://crash.example.com/api/v1/reports")
        #expect(configuration.apiKey == "dbr_test123")
        #expect(configuration.collects == [.crashes, .cpuExceptions])
    }

    @Test func parsesMemoryExceptionsCollect() throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>endpoint_url</key><string>https://crash.example.com/api/v1/reports</string>
            <key>api_key</key><string>dbr_test123</string>
            <key>collects</key><array><string>crashes</string><string>memory_exceptions</string></array>
        </dict>
        </plist>
        """
        let config = try PropertyListDecoder()
            .decode(BootstrapConfig.self, from: Data(plist.utf8))
        #expect(try config.configuration().collects == [.crashes, .memoryExceptions])
    }

    @Test func missingCollectsUsesDefault() throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>endpoint_url</key><string>https://crash.example.com/api/v1/reports</string>
            <key>api_key</key><string>dbr_test123</string>
        </dict>
        </plist>
        """
        let config = try PropertyListDecoder()
            .decode(BootstrapConfig.self, from: Data(plist.utf8))
        #expect(try config.configuration().collects == .default)
    }

    @Test func defaultCollectsIncludesMemoryExceptionsAndNonFatals() {
        #expect(DiagnosticCollection.default == [.crashes, .hangs, .memoryExceptions, .nonFatals])
    }

    @Test func emptyAPIKeyThrows() throws {
        let config = BootstrapConfig(
            endpointURL: "https://x.example", apiKey: "", collects: nil, uploadInterval: nil, sampleRate: nil
        )
        #expect(throws: DebrisError.self) { try config.configuration() }
    }

    @Test func parsesMetricsCollectsAndUploadInterval() throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>endpoint_url</key><string>https://crash.example.com/api/v1/reports</string>
            <key>api_key</key><string>dbr_test123</string>
            <key>collects</key><array>
                <string>crashes</string>
                <string>metrics</string>
                <string>resource_metrics</string>
            </array>
            <key>upload_interval</key><integer>900</integer>
        </dict>
        </plist>
        """
        let config = try PropertyListDecoder()
            .decode(BootstrapConfig.self, from: Data(plist.utf8))
        let configuration = try config.configuration()
        #expect(configuration.collects == [.crashes])
        #expect(configuration.metricsCollects == [.performance, .resource])
        #expect(configuration.uploadInterval == 900)
    }

    /// `collects` present → exactly what's listed: no `metrics` string means
    /// no metric collection at all.
    @Test func collectsListWithoutMetricsDisablesMetrics() throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>endpoint_url</key><string>https://crash.example.com/api/v1/reports</string>
            <key>api_key</key><string>dbr_test123</string>
            <key>collects</key><array><string>crashes</string></array>
        </dict>
        </plist>
        """
        let config = try PropertyListDecoder()
            .decode(BootstrapConfig.self, from: Data(plist.utf8))
        let configuration = try config.configuration()
        #expect(configuration.metricsCollects == [])
        #expect(configuration.uploadInterval == DebrisConfiguration.dailyUploadInterval)
    }

    @Test func missingCollectsDefaultsMetricsToPerformance() throws {
        #expect(MetricsCollection.default == [.performance])
        let config = BootstrapConfig(
            endpointURL: "https://x.example", apiKey: "k", collects: nil, uploadInterval: nil, sampleRate: nil
        )
        #expect(try config.configuration().metricsCollects == .default)
    }

    @Test func metricsEndpointIsSiblingOfReportsEndpoint() {
        let configuration = DebrisConfiguration(
            endpoint: URL(string: "https://crash.example.com/api/v1/reports")!,
            apiKey: "dbr_test"
        )
        #expect(
            configuration.metricsEndpoint.absoluteString
                == "https://crash.example.com/api/v1/metrics"
        )
    }

    @Test func malformedPlistThrowsFriendlyError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "debris-config-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not a plist".utf8).write(to: directory.appending(component: "DebrisConfig.plist"))

        let bundle = try #require(Bundle(url: directory))
        #expect(throws: DebrisError.self) { try BootstrapConfig.load(from: bundle) }
    }

    @Test func missingPlistThrowsFriendlyError() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(component: "debris-config-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let bundle = try #require(Bundle(url: directory))
        #expect(throws: DebrisError.self) { try BootstrapConfig.load(from: bundle) }
    }
}

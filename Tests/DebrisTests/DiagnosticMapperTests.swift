import DebrisModels
import Foundation
import Testing

@testable import Debris

struct MockMetadata: DiagnosticMetadataProviding {
    var wireOSVersion = "iPhone OS 18.5 (22F76)"
    var wireDeviceModel = "iPhone15,3"
    var wireBuildNumber = "42"
    var wirePlatformArchitecture: String? = "arm64"
}

struct MockCrash: CrashDiagnosticProviding {
    var wireMetadata: DiagnosticMetadataProviding = MockMetadata()
    var callStackTreeJSON = Data(#"{"callStacks": [], "callStackPerThread": true}"#.utf8)
    var wireTerminationReason: String? = "Namespace SIGNAL, Code 0xb"
    var wireVirtualMemoryRegionInfo: String?
    var wireExceptionType: Int? = 1
    var wireExceptionCode: Int? = 0
    var wireSignal: Int? = 11
    var wireObjCExceptionName: String?
    var wireObjCExceptionClassName: String?
}

struct MockHang: HangDiagnosticProviding {
    var wireMetadata: DiagnosticMetadataProviding = MockMetadata()
    var callStackTreeJSON = Data(#"{"callStacks": []}"#.utf8)
    var wireHangDurationSeconds = 2.5
}

struct MockPayload: DiagnosticPayloadProviding {
    var wireWindowStart = Date(timeIntervalSince1970: 1_752_000_000)
    var wireWindowEnd = Date(timeIntervalSince1970: 1_752_086_400)
    var wireCrashes: [CrashDiagnosticProviding] = []
    var wireHangs: [HangDiagnosticProviding] = []
    var wireCPUExceptions: [CPUExceptionDiagnosticProviding] = []
    var wireDiskWriteExceptions: [DiskWriteExceptionDiagnosticProviding] = []
    var wireAppLaunches: [AppLaunchDiagnosticProviding] = []
}

let testAppInfo = DiagnosticMapper.AppInfo(bundleID: "com.example.demo", version: "1.2.0")

@Suite struct DiagnosticMapperTests {
    @Test func mapsCrashDiagnostic() throws {
        let payload = MockPayload(wireCrashes: [MockCrash()], wireHangs: [MockHang()])
        let report = try #require(
            DiagnosticMapper.report(from: payload, appInfo: testAppInfo, collects: [.crashes, .hangs])
        )

        #expect(report.appBundleID == "com.example.demo")
        #expect(report.appVersion == "1.2.0")
        #expect(report.buildNumber == "42")
        #expect(report.deviceModel == "iPhone15,3")
        #expect(report.diagnostics.count == 2)

        let crash = report.diagnostics[0]
        #expect(crash.kind == .crash)
        #expect(crash.signal == 11)
        #expect(crash.exceptionType == 1)
        #expect(crash.terminationReason == "Namespace SIGNAL, Code 0xb")

        let hang = report.diagnostics[1]
        #expect(hang.kind == .hang)
        #expect(hang.hangDurationSeconds == 2.5)
    }

    @Test func respectsCollectsFilter() throws {
        let payload = MockPayload(wireCrashes: [MockCrash()], wireHangs: [MockHang()])
        let report = try #require(
            DiagnosticMapper.report(from: payload, appInfo: testAppInfo, collects: .crashes)
        )
        #expect(report.diagnostics.map(\.kind) == [.crash])
    }

    @Test func emptyPayloadMapsToNil() {
        let report = DiagnosticMapper.report(
            from: MockPayload(), appInfo: testAppInfo, collects: .default
        )
        #expect(report == nil)
    }

    @Test func invalidCallStackJSONIsSkipped() {
        var crash = MockCrash()
        crash.callStackTreeJSON = Data("not json".utf8)
        let report = DiagnosticMapper.report(
            from: MockPayload(wireCrashes: [crash]), appInfo: testAppInfo, collects: .crashes
        )
        #expect(report == nil)
    }

    @Test func reportIDsAreUnique() throws {
        let payload = MockPayload(wireCrashes: [MockCrash()])
        let a = try #require(DiagnosticMapper.report(from: payload, appInfo: testAppInfo, collects: .crashes))
        let b = try #require(DiagnosticMapper.report(from: payload, appInfo: testAppInfo, collects: .crashes))
        #expect(a.reportID != b.reportID)
    }
}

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

    @Test func emptyAPIKeyThrows() throws {
        let config = BootstrapConfig(endpointURL: "https://x.example", apiKey: "", collects: nil)
        #expect(throws: DebrisError.self) { try config.configuration() }
    }
}

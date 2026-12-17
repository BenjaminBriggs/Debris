import DebrisModels
import Foundation
import Testing

@testable import Debris

/// sample_rate parsing and the 0.001...1 clamp — the sampling half of the
/// plist bootstrap. (The rest of BootstrapConfig is covered by
/// BootstrapConfigTests in DiagnosticMapperTests.swift.)
@Suite struct SamplingConfigTests {
    @Test func sampleRateAndUploadIntervalParseFromThePlist() throws {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
                <key>endpoint_url</key><string>https://crash.example.com/api/v1/reports</string>
                <key>api_key</key><string>dbr_x</string>
                <key>sample_rate</key><real>0.1</real>
                <key>upload_interval</key><integer>0</integer>
            </dict></plist>
            """
        let config = try PropertyListDecoder()
            .decode(BootstrapConfig.self, from: Data(plist.utf8))
            .configuration()
        #expect(config.sampleRate == 0.1)
        #expect(config.uploadInterval == 0)
    }

    @Test func absentSampleRateMeansEveryoneReports() throws {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
                <key>endpoint_url</key><string>https://crash.example.com/api/v1/reports</string>
                <key>api_key</key><string>dbr_x</string>
            </dict></plist>
            """
        let config = try PropertyListDecoder()
            .decode(BootstrapConfig.self, from: Data(plist.utf8))
            .configuration()
        #expect(config.sampleRate == 1)
        #expect(config.uploadInterval == DebrisConfiguration.dailyUploadInterval)
    }

    @Test func metricsHaveTheirOwnRateAndSpread() throws {
        func configuration(_ keys: String) throws -> DebrisConfiguration {
            let plist = """
                <?xml version="1.0" encoding="UTF-8"?>
                <plist version="1.0"><dict>
                    <key>endpoint_url</key><string>https://crash.example.com/api/v1/reports</string>
                    <key>api_key</key><string>dbr_x</string>
                    \(keys)
                </dict></plist>
                """
            return try PropertyListDecoder()
                .decode(BootstrapConfig.self, from: Data(plist.utf8))
                .configuration()
        }
        // Absent: metrics follow sample_rate, and wait up to five minutes.
        let plain = try configuration("<key>sample_rate</key><real>0.5</real>")
        #expect(plain.metricsSampleRate == nil)
        #expect(plain.effectiveMetricsSampleRate == 0.5)
        #expect(plain.metricsUploadSpread == 300)

        let set = try configuration("""
            <key>metrics_sample_rate</key><real>0.1</real>
            <key>metrics_upload_spread</key><integer>0</integer>
            """)
        #expect(set.sampleRate == 1)
        #expect(set.effectiveMetricsSampleRate == 0.1)
        #expect(set.metricsUploadSpread == 0)
    }

    @Test func metricsRateAndSpreadAreClamped() {
        var configuration = DebrisConfiguration(
            endpoint: URL(string: "https://x.example.com/api/v1/reports")!,
            apiKey: "dbr_x",
            metricsSampleRate: 0.000_1,
            metricsUploadSpread: 90_000
        )
        #expect(configuration.metricsSampleRate == SampleRateLimits.range.lowerBound)
        #expect(configuration.metricsUploadSpread == 3_600)
        // Malformed: the app's own rate, and the default wait.
        for rate in [0, -1, 1.5, .nan, .infinity] {
            configuration.metricsSampleRate = rate
            #expect(configuration.metricsSampleRate == nil)
        }
        for spread in [-1, .nan] {
            configuration.metricsUploadSpread = spread
            #expect(configuration.metricsUploadSpread == 300)
        }
    }

    @Test func sampleRateClampsIntoTheServersRange() {
        func rate(_ value: Double) -> Double {
            DebrisConfiguration(
                endpoint: URL(string: "https://x.example.com/api/v1/reports")!,
                apiKey: "dbr_x",
                sampleRate: value
            ).sampleRate
        }
        // Valid 0.001...1 passes through.
        #expect(rate(0.01) == 0.01)
        #expect(rate(0.001) == 0.001)
        #expect(rate(1) == 1)
        // Positive but below the server's floor clamps up to it — the
        // server 422s anything smaller.
        #expect(rate(0.000_1) == SampleRateLimits.range.lowerBound)
        #expect(rate(.leastNonzeroMagnitude) == SampleRateLimits.range.lowerBound)
        // Invalid rates fall back to 1 (unsampled) like every other
        // malformed config value — never to silent non-reporting.
        #expect(rate(0) == 1)
        #expect(rate(-0.5) == 1)
        #expect(rate(2) == 1)
        #expect(rate(.nan) == 1)
    }

    /// The public property can't bypass the clamp after init.
    @Test func settingSampleRateLaterIsClampedToo() {
        var configuration = DebrisConfiguration(
            endpoint: URL(string: "https://x.example.com/api/v1/reports")!, apiKey: "dbr_x")
        configuration.sampleRate = 0
        #expect(configuration.sampleRate == 1)
        configuration.sampleRate = .nan
        #expect(configuration.sampleRate == 1)
        configuration.sampleRate = 0.000_01
        #expect(configuration.sampleRate == SampleRateLimits.range.lowerBound)
        configuration.sampleRate = 0.25
        #expect(configuration.sampleRate == 0.25)
    }


}

/// Reports and the API key never travel in cleartext: https, or http to
/// localhost for development.
@Suite struct EndpointSecurityTests {
    private func plist(endpoint: String) -> Data {
        Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
                <key>endpoint_url</key><string>\(endpoint)</string>
                <key>api_key</key><string>dbr_x</string>
            </dict></plist>
            """.utf8)
    }

    @Test(arguments: [
        "https://crash.example.com/api/v1/reports",
        "http://localhost:8080/api/v1/reports",
        "http://127.0.0.1:8080/api/v1/reports",
        "http://[::1]:8080/api/v1/reports",
    ])
    func secureOrLocalEndpointsAreAccepted(endpoint: String) throws {
        let config = try PropertyListDecoder().decode(BootstrapConfig.self, from: plist(endpoint: endpoint))
        #expect(try config.configuration().endpoint.absoluteString == endpoint)
    }

    @Test(arguments: [
        "http://crash.example.com/api/v1/reports",
        "http://192.168.1.10:8080/api/v1/reports",
        "ftp://crash.example.com/api/v1/reports",
    ])
    func cleartextEndpointsAreRejected(endpoint: String) throws {
        let config = try PropertyListDecoder().decode(BootstrapConfig.self, from: plist(endpoint: endpoint))
        #expect(throws: DebrisError.insecureEndpoint) { try config.configuration() }
    }
}

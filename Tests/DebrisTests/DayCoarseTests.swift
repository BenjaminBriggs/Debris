import DebrisModels
import Foundation
import Testing

@testable import Debris

#if canImport(MetricKit)
import MetricKit
#endif

/// Wire dates must be UTC midnights whatever the device's time zone: a
/// local day boundary leaks the UTC offset (`…T07:00:00Z` = UTC−7) and lands
/// UTC+ devices on the previous day server-side.
///
/// These tests switch the *process* default time zone, so they are
/// serialized and restore it.
@Suite(.serialized) struct DayCoarseTests {
    static let zones = ["Asia/Tokyo", "America/Los_Angeles", "Pacific/Kiritimati", "Pacific/Pago_Pago", "UTC"]

    /// Runs `body` with `identifier` as the process default time zone,
    /// first proving the switch is visible to a default calendar — without
    /// that the test would prove nothing.
    private func inTimeZone(_ identifier: String, _ body: () throws -> Void) throws {
        let original = NSTimeZone.default
        let zone = try #require(TimeZone(identifier: identifier))
        NSTimeZone.default = zone
        defer { NSTimeZone.default = original }
        try #require(Calendar(identifier: .gregorian).timeZone.identifier == zone.identifier)
        try body()
    }

    private func isUTCMidnight(_ date: Date) -> Bool {
        Int(date.timeIntervalSince1970) % 86_400 == 0
    }

    private func iso(_ date: Date) throws -> String {
        let data = try CrashReportCoding.encoder().encode([date])
        return String(decoding: data, as: UTF8.self)
    }

    @Test(arguments: zones)
    func nonFatalDayIsTheUTCMidnight(zone: String) throws {
        // 2026-07-14 23:30 UTC — already the 15th in Tokyo, still the 14th
        // in Los Angeles.
        let now = Date(timeIntervalSince1970: 1_784_071_800)
        try inTimeZone(zone) {
            let report = NonFatalReport.report(
                diagnostic: Diagnostic(
                    kind: .nonFatal,
                    callStackTree: CallStackTree(callStackPerThread: true, threads: [], binaryInfo: [:])),
                now: now)
            #expect(report.windowStart == Date(timeIntervalSince1970: 1_784_073_600 - 86_400))
            #expect(report.windowEnd == report.windowStart)
            let encoded = try iso(report.windowStart)
            #expect(encoded.contains("2026-07-14T00:00:00"))
            #expect(isUTCMidnight(report.windowStart))
        }
    }

    #if canImport(MetricKit)
    /// MetricKit windows are truncated, not trusted: a window starting at
    /// 15:00 UTC still goes out as that day's UTC midnight.
    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @Test(arguments: zones)
    func diagnosticWindowsAreTruncatedToUTCMidnight(zone: String) throws {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/crash-diagnostic-report", withExtension: "json"))
        let shifted = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(
            of: #""timeRange": { "begin": 773452800, "end": 773539200 }"#,
            with: #""timeRange": { "begin": 773506800, "end": 773593200 }"#)  // +15 h
        try #require(shifted.contains("773506800"))
        let diagnosticReport = try JSONDecoder().decode(
            MetricKit.DiagnosticReport.self, from: Data(shifted.utf8))

        try inTimeZone(zone) {
            let report = try #require(
                DiagnosticMapper.report(from: diagnosticReport, collects: .crashes))
            #expect(report.windowStart == Date(timeIntervalSinceReferenceDate: 773_452_800))
            #expect(report.windowEnd == Date(timeIntervalSinceReferenceDate: 773_539_200))
        }
    }

    @available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
    @available(visionOS, unavailable)
    @Test(arguments: zones)
    func metricWindowsAreTruncatedToUTCMidnight(zone: String) throws {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/nil-environment-metric-report", withExtension: "json"))
        let shifted = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(
            of: #""timeRange": { "begin": 773452800, "end": 773539200 }"#,
            with: #""timeRange": { "begin": 773506800, "end": 773593200 }"#)
        try #require(shifted.contains("773506800"))
        let metricReport = try JSONDecoder().decode(MetricKit.MetricReport.self, from: Data(shifted.utf8))

        try inTimeZone(zone) {
            let report = try #require(MetricsMapper.report(from: metricReport, collects: .performance))
            #expect(report.windowStart == Date(timeIntervalSinceReferenceDate: 773_452_800))
            #expect(report.windowEnd == Date(timeIntervalSinceReferenceDate: 773_539_200))
        }
    }
    #endif
}

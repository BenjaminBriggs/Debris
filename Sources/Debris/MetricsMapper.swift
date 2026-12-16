#if canImport(MetricKit)
import DebrisModels
import Foundation
import MetricKit

/// Translates delivered MetricKit metric reports into the wire model.
///
/// The privacy exclusions live here (and structurally in `MetricsPayload`,
/// which has no fields for the excluded families). Only
/// `intervalEntries.fullDayEntry.values` is mapped — the hour-granularity
/// breakdown entries are deliberately dropped (day-coarse privacy invariant +
/// volume) and `stateEntries` is never read (StateReporting out of scope).
/// From the optional environment only bundleIdentifier,
/// latestApplicationVersion, includesMultipleApplicationVersions,
/// applicationBuildVersion, osVersion (platform + number), deviceType,
/// platformArchitecture, isTestFlightApp, and lowPowerModeEnabled are read —
/// `regionFormat` and `hasExceededStateLimit` never.
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable)
// `MetricReport` itself is visionOS-unavailable in the SDK.
@available(visionOS, unavailable)
enum MetricsMapper {
    /// Server-side hard limits, mirrored from `MetricsController` (which
    /// rejects the *whole batch* with 422 when any report exceeds them —
    /// a permanent rejection that deletes every pending file in the batch).
    /// Clamping here at map time, like the breadcrumb 100-crumb/200-char
    /// clamping, keeps one oversized daily report from repeatedly destroying
    /// the queue.
    static let maxHistogramBuckets = 100
    static let maxMetalFrameRateEntries = 16
    static let maxLayerNameLength = 128

    /// Returns nil when no collected metric family is present (an empty
    /// payload is never queued).
    static func report(
        from metricReport: MetricKit.MetricReport,
        collects: MetricsCollection
    ) -> MetricsReport? {
        guard metricReport.intervalEntries.isEmpty == false else { return nil }
        let payload = payload(
            from: metricReport.intervalEntries.fullDayEntry.values,
            collects: collects
        )
        guard payload.isEmpty == false else { return nil }

        let environment = metricReport.environment
        // environment.regionFormat and .hasExceededStateLimit are
        // deliberately unread (privacy / StateReporting out of scope).
        return MetricsReport(
            windowStart: DayCoarse.startOfDay(metricReport.timeRange.start),
            windowEnd: DayCoarse.startOfDay(metricReport.timeRange.end),
            appBundleID: environment?.bundleIdentifier,
            // The metric environment has no plain applicationVersion.
            appVersion: environment?.latestApplicationVersion,
            includesMultipleAppVersions: environment?.includesMultipleApplicationVersions,
            buildNumber: environment?.applicationBuildVersion,
            // osVersion.buildNumber deliberately not collected — day-coarse
            // fleet data doesn't need it.
            osVersion: environment?.osVersion.number,
            platform: environment?.osVersion.platform,
            deviceModel: environment?.deviceType,
            platformArchitecture: environment?.platformArchitecture,
            isTestFlightApp: environment?.isTestFlightApp,
            lowPowerModeEnabled: environment?.lowPowerModeEnabled,
            metrics: payload
        )
    }

    private static func payload(
        from values: [MetricResult],
        collects: MetricsCollection
    ) -> MetricsPayload {
        var payload = MetricsPayload()
        var metalFrameRates: [MetalFrameRatePayload] = []

        for value in values {
            switch value {
            // MARK: Performance/stability tier
            case .hangTime(let metric):
                if collects.contains(.performance) {
                    payload.hangTime = histogram(metric.histogram)
                }
            case .hitchTime(let metric):
                if collects.contains(.performance) {
                    payload.hitchTime = HitchPayload(
                        hitchRatio: metric.ratio.value,
                        totalHitchTimeSeconds: seconds(metric.totalHitchTime),
                        totalAnimationTimeSeconds: seconds(metric.totalAnimationTime)
                    )
                }
            case .applicationResumeTime(let metric):
                if collects.contains(.performance) {
                    payload.applicationResumeTime = histogram(metric.histogram)
                }
            case .timeToFirstDraw(let metric):
                if collects.contains(.performance) {
                    payload.timeToFirstDraw = histogram(metric.histogram)
                }
            case .optimizedTimeToFirstDraw(let metric):
                if collects.contains(.performance) {
                    payload.optimizedTimeToFirstDraw = histogram(metric.histogram)
                }
            case .extendedLaunch(let metric):
                if collects.contains(.performance) {
                    payload.extendedLaunch = histogram(metric.histogram)
                }
            case .foregroundTermination(let metric):
                if collects.contains(.performance) {
                    payload.foregroundTermination = ForegroundTerminationCounts(
                        normalTerminationCount: metric.normalTerminationCount,
                        memoryLimitTerminationCount: metric.memoryLimitTerminationCount,
                        badAccessTerminationCount: metric.badAccessTerminationCount,
                        abnormalTerminationCount: metric.abnormalTerminationCount,
                        illegalInstructionTerminationCount: metric.illegalInstructionTerminationCount,
                        watchdogTerminationCount: metric.watchdogTerminationCount
                    )
                }
            case .backgroundTermination(let metric):
                if collects.contains(.performance) {
                    payload.backgroundTermination = BackgroundTerminationCounts(
                        normalTerminationCount: metric.normalTerminationCount,
                        memoryLimitTerminationCount: metric.memoryLimitTerminationCount,
                        highCPUTerminationCount: metric.highCPUTerminationCount,
                        systemPressureTerminationCount: metric.systemPressureTerminationCount,
                        badAccessTerminationCount: metric.badAccessTerminationCount,
                        abnormalTerminationCount: metric.abnormalTerminationCount,
                        illegalInstructionTerminationCount: metric.illegalInstructionTerminationCount,
                        watchdogTerminationCount: metric.watchdogTerminationCount,
                        fileLockTerminationCount: metric.fileLockTerminationCount,
                        taskTimeoutTerminationCount: metric.taskTimeoutTerminationCount
                    )
                }

            // MARK: Opt-in resource tier
            case .cpuTime(let metric):
                if collects.contains(.resource) {
                    payload.cpuTimeSeconds = seconds(metric.value)
                }
            case .cpuInstructionsCount(let metric):
                if collects.contains(.resource) {
                    payload.cpuInstructionsCount = metric.value
                }
            case .gpuTime(let metric):
                if collects.contains(.resource) {
                    payload.gpuTimeSeconds = seconds(metric.value)
                }
            case .metalFrameRate(let metric):
                if collects.contains(.resource) {
                    metalFrameRates.append(MetalFrameRatePayload(
                        framesPerSecond: metric.framesPerSecond.converted(to: .hertz).value,
                        frameCount: metric.frameCount,
                        activeDrawingSeconds: seconds(metric.activeDrawingDuration),
                        // layerName is developer-set; the server 422s names
                        // over the limit.
                        layerName: metric.layerName.truncated(toScalars: Self.maxLayerNameLength)
                    ))
                }
            #if os(iOS) && !targetEnvironment(macCatalyst)
            case .peakMemory(let metric):
                if collects.contains(.resource) {
                    payload.peakMemoryBytes = int64(metric.value.converted(to: .bytes).value)
                }
            case .suspendedMemory(let metric):
                if collects.contains(.resource) {
                    payload.suspendedMemoryBytes = AveragePayload(
                        average: metric.value.average.converted(to: .bytes).value,
                        count: metric.value.count,
                        standardDeviation: metric.value.standardDeviation
                    )
                }
            #endif

            // MARK: Never collected (privacy) — explicit ignores so nothing
            // slips in via a catch-all.
            case .signpostInterval, .totalWiFiUpload, .totalWiFiDownload,
                 .logicalDiskWrites:
                break
            #if os(iOS) && !targetEnvironment(macCatalyst)
            case .locationActivityTime, .totalForegroundTime, .totalBackgroundTime,
                 .totalBackgroundAudioTime, .totalBackgroundLocationTime,
                 .totalCellularUpload, .totalCellularDownload, .pixelLuminance,
                 .cellularConditionTime, .totalFileCount, .totalFileSize,
                 .totalDiskSpaceCapacity:
                break
            #endif
            @unknown default:
                // MetricResult is a library-evolution enum; future families are
                // dropped rather than guessed at.
                break
            }
        }

        if metalFrameRates.isEmpty == false {
            // The server caps the entry count; keep the first N in delivery
            // order rather than have the batch rejected.
            payload.metalFrameRate = Array(
                metalFrameRates.prefix(Self.maxMetalFrameRateEntries)
            )
        }
        return payload
    }

    private static func histogram(
        _ histogram: MetricKit.Histogram<UnitDuration>
    ) -> HistogramPayload {
        // Buckets are ordered; keeping the first N under the server's cap
        // preserves the low end of the distribution.
        HistogramPayload(buckets: histogram.buckets.prefix(Self.maxHistogramBuckets).map { bucket in
            HistogramPayload.Bucket(
                lower: seconds(bucket.lowerBound),
                upper: seconds(bucket.upperBound),
                count: bucket.count
            )
        })
    }

    /// `Int64(_: Double)` traps on NaN, infinity, or out-of-range values —
    /// a crash inside the crash reporter. This drops non-finite values and
    /// clamps the rest.
    static func int64(_ value: Double) -> Int64? {
        guard value.isFinite else { return nil }
        if value >= 0x1p63 { return .max }
        if value < -0x1p63 { return .min }
        return Int64(value)
    }

    private static func seconds(_ measurement: Measurement<UnitDuration>) -> Double {
        measurement.converted(to: .seconds).value
    }
}
#endif

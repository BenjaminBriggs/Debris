#if canImport(MetricKit) && os(iOS)
import DebrisModels
import Foundation
import MetricKit

/// Receives MetricKit diagnostic payloads and hands mapped reports to the
/// store/uploader. Deliberately implements only the diagnostic callback —
/// `MXMetricPayload` (battery, location-activity, cellular metrics) is never
/// collected; that is a privacy feature, not an omission.
final class MetricKitSubscriber: NSObject, MXMetricManagerSubscriber, Sendable {
    private let configuration: DebrisConfiguration
    private let store: PendingReportStore
    private let uploader: ReportUploader

    init(configuration: DebrisConfiguration, store: PendingReportStore, uploader: ReportUploader) {
        self.configuration = configuration
        self.store = store
        self.uploader = uploader
    }

    // Called by MetricKit on a background queue, typically on the launch after
    // the diagnostics were generated.
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let appInfo = DiagnosticMapper.AppInfo.fromMainBundle()
        let reports = payloads.compactMap {
            DiagnosticMapper.report(from: $0, appInfo: appInfo, collects: configuration.collects)
        }
        guard reports.isEmpty == false else { return }

        Task { [store, uploader] in
            for report in reports {
                try? await store.save(report)
            }
            await uploader.flush()
        }
    }
}

// MARK: - MetricKit conformances to the mapper protocols

extension MXDiagnosticPayload: DiagnosticPayloadProviding {
    var wireWindowStart: Date { timeStampBegin }
    var wireWindowEnd: Date { timeStampEnd }
    var wireCrashes: [CrashDiagnosticProviding] { crashDiagnostics ?? [] }
    var wireHangs: [HangDiagnosticProviding] { hangDiagnostics ?? [] }
    var wireCPUExceptions: [CPUExceptionDiagnosticProviding] { cpuExceptionDiagnostics ?? [] }
    var wireDiskWriteExceptions: [DiskWriteExceptionDiagnosticProviding] {
        diskWriteExceptionDiagnostics ?? []
    }
    var wireAppLaunches: [AppLaunchDiagnosticProviding] { appLaunchDiagnostics ?? [] }
}

extension MXMetaData: DiagnosticMetadataProviding {
    var wireOSVersion: String { osVersion }
    var wireDeviceModel: String { deviceType }
    var wireBuildNumber: String { applicationBuildVersion }
    var wirePlatformArchitecture: String? { platformArchitecture }
    // regionFormat deliberately unread (privacy).
}

extension MXDiagnostic {
    var wireMetadata: DiagnosticMetadataProviding { metaData }
}

extension MXCrashDiagnostic: CrashDiagnosticProviding {
    var callStackTreeJSON: Data { callStackTree.jsonRepresentation() }
    var wireTerminationReason: String? { terminationReason }
    var wireVirtualMemoryRegionInfo: String? { virtualMemoryRegionInfo }
    var wireExceptionType: Int? { exceptionType?.intValue }
    var wireExceptionCode: Int? { exceptionCode?.intValue }
    var wireSignal: Int? { signal?.intValue }
    // exceptionReason.composedMessage deliberately unread (privacy).
    var wireObjCExceptionName: String? { exceptionReason?.exceptionName }
    var wireObjCExceptionClassName: String? { exceptionReason?.className }
}

extension MXHangDiagnostic: HangDiagnosticProviding {
    var callStackTreeJSON: Data { callStackTree.jsonRepresentation() }
    var wireHangDurationSeconds: Double {
        hangDuration.converted(to: .seconds).value
    }
}

extension MXCPUExceptionDiagnostic: CPUExceptionDiagnosticProviding {
    var callStackTreeJSON: Data { callStackTree.jsonRepresentation() }
    var wireTotalCPUTimeSeconds: Double { totalCPUTime.converted(to: .seconds).value }
    var wireTotalSampledTimeSeconds: Double { totalSampledTime.converted(to: .seconds).value }
}

extension MXDiskWriteExceptionDiagnostic: DiskWriteExceptionDiagnosticProviding {
    var callStackTreeJSON: Data { callStackTree.jsonRepresentation() }
    var wireWritesCausedBytes: Double { totalWritesCaused.converted(to: .bytes).value }
}

extension MXAppLaunchDiagnostic: AppLaunchDiagnosticProviding {
    var callStackTreeJSON: Data { callStackTree.jsonRepresentation() }
    var wireLaunchDurationSeconds: Double { launchDuration.converted(to: .seconds).value }
}
#endif

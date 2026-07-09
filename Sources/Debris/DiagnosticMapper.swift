import DebrisModels
import Foundation

/// Translates delivered MetricKit diagnostics into the wire model.
///
/// The privacy exclusions live here: `composedMessage` (can echo user strings)
/// and `regionFormat` are never read; no identifier of any kind is attached.
enum DiagnosticMapper {
    struct AppInfo {
        var bundleID: String
        var version: String

        static func fromMainBundle() -> AppInfo {
            AppInfo(
                bundleID: Bundle.main.bundleIdentifier ?? "unknown",
                version: Bundle.main
                    .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
            )
        }
    }

    /// Returns nil when the payload contains no collected diagnostics.
    static func report(
        from payload: DiagnosticPayloadProviding,
        appInfo: AppInfo,
        collects: DiagnosticCollection
    ) -> CrashReport? {
        var diagnostics: [Diagnostic] = []
        var metadata: DiagnosticMetadataProviding?

        func add(_ providers: [AnyDiagnosticProviding], _ build: (AnyDiagnosticProviding, JSONValue) -> Diagnostic) {
            for provider in providers {
                guard let tree = try? JSONValue(data: provider.callStackTreeJSON) else { continue }
                metadata = metadata ?? provider.wireMetadata
                diagnostics.append(build(provider, tree))
            }
        }

        if collects.contains(.crashes) {
            add(payload.wireCrashes) { provider, tree in
                let crash = provider as! CrashDiagnosticProviding
                return Diagnostic(
                    kind: .crash,
                    terminationReason: crash.wireTerminationReason,
                    exceptionType: crash.wireExceptionType,
                    exceptionCode: crash.wireExceptionCode,
                    signal: crash.wireSignal,
                    virtualMemoryRegionInfo: crash.wireVirtualMemoryRegionInfo,
                    objcExceptionName: crash.wireObjCExceptionName,
                    objcExceptionClassName: crash.wireObjCExceptionClassName,
                    callStackTree: tree
                )
            }
        }
        if collects.contains(.hangs) {
            add(payload.wireHangs) { provider, tree in
                Diagnostic(
                    kind: .hang,
                    hangDurationSeconds: (provider as! HangDiagnosticProviding).wireHangDurationSeconds,
                    callStackTree: tree
                )
            }
        }
        if collects.contains(.cpuExceptions) {
            add(payload.wireCPUExceptions) { provider, tree in
                let cpu = provider as! CPUExceptionDiagnosticProviding
                return Diagnostic(
                    kind: .cpuException,
                    totalCPUTimeSeconds: cpu.wireTotalCPUTimeSeconds,
                    totalSampledTimeSeconds: cpu.wireTotalSampledTimeSeconds,
                    callStackTree: tree
                )
            }
        }
        if collects.contains(.diskWriteExceptions) {
            add(payload.wireDiskWriteExceptions) { provider, tree in
                Diagnostic(
                    kind: .diskWriteException,
                    writesCausedBytes: (provider as! DiskWriteExceptionDiagnosticProviding).wireWritesCausedBytes,
                    callStackTree: tree
                )
            }
        }
        if collects.contains(.appLaunches) {
            add(payload.wireAppLaunches) { provider, tree in
                Diagnostic(
                    kind: .appLaunch,
                    launchDurationSeconds: (provider as! AppLaunchDiagnosticProviding).wireLaunchDurationSeconds,
                    callStackTree: tree
                )
            }
        }

        guard diagnostics.isEmpty == false, let metadata else { return nil }

        return CrashReport(
            appBundleID: appInfo.bundleID,
            appVersion: appInfo.version,
            buildNumber: metadata.wireBuildNumber,
            osVersion: metadata.wireOSVersion,
            deviceModel: metadata.wireDeviceModel,
            platformArchitecture: metadata.wirePlatformArchitecture,
            windowStart: payload.wireWindowStart,
            windowEnd: payload.wireWindowEnd,
            diagnostics: diagnostics
        )
    }
}

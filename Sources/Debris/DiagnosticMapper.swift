#if canImport(MetricKit)
import DebrisModels
import Foundation
import MetricKit

/// Translates delivered MetricKit diagnostic reports into the wire model.
///
/// The privacy exclusions live here. From `DiagnosticReport.Environment` only
/// osVersion (platform + number), deviceType, platformArchitecture,
/// applicationVersion, applicationBuildVersion, bundleIdentifier,
/// isTestFlightApp, and lowPowerModeEnabled are read — `regionFormat`, `pid`,
/// `signpostData`, and `states` are deliberately never touched (privacy). No
/// identifier of any kind is attached; the only time is MetricKit's
/// `timeRange`, truncated to UTC midnights.
@available(iOS 27.0, macOS 27.0, macCatalyst 27.0, *)
@available(tvOS, unavailable) // The diagnostic types are unavailable in the tvOS SDK.
enum DiagnosticMapper {
    /// Attaches a breadcrumb trail to every crash and memory-exception
    /// diagnostic — both end the session that recorded the trail (a deliberate
    /// v2 change: v1 annotated crashes only). Hangs and CPU exceptions span
    /// sessions less predictably and are left without one.
    static func attach(_ breadcrumbs: [Breadcrumb], to reports: [CrashReport]) -> [CrashReport] {
        guard breadcrumbs.isEmpty == false else { return reports }
        var reports = reports
        for reportIndex in reports.indices {
            for index in reports[reportIndex].diagnostics.indices
            where [.crash, .memoryException]
                .contains(reports[reportIndex].diagnostics[index].kind) {
                reports[reportIndex].diagnostics[index].breadcrumbs = breadcrumbs
            }
        }
        return reports
    }

    /// Returns nil when the report's diagnostic is not collected (or is a
    /// future kind this SDK does not know).
    static func report(
        from diagnosticReport: MetricKit.DiagnosticReport,
        collects: DiagnosticCollection
    ) -> CrashReport? {
        guard let diagnostic = diagnostic(from: diagnosticReport.result, collects: collects) else {
            return nil
        }

        let environment = diagnosticReport.environment
        // environment.regionFormat, .pid, .signpostData, and .states are
        // deliberately unread (privacy).
        return CrashReport(
            appBundleID: environment.bundleIdentifier,
            appVersion: environment.applicationVersion,
            buildNumber: environment.applicationBuildVersion,
            // osVersion.buildNumber deliberately not collected — day-coarse
            // fleet data doesn't need it.
            osVersion: environment.osVersion.number,
            platform: environment.osVersion.platform,
            deviceModel: environment.deviceType,
            platformArchitecture: environment.platformArchitecture,
            isTestFlightApp: environment.isTestFlightApp,
            lowPowerModeEnabled: environment.lowPowerModeEnabled,
            windowStart: DayCoarse.startOfDay(diagnosticReport.timeRange.start),
            windowEnd: DayCoarse.startOfDay(diagnosticReport.timeRange.end),
            diagnostics: [diagnostic]
        )
    }

    private static func diagnostic(
        from result: DiagnosticResult,
        collects: DiagnosticCollection
    ) -> Diagnostic? {
        switch result {
        case .crash(let crash):
            guard collects.contains(.crashes) else { return nil }
            // exceptionReason.composedMessage/formatString/arguments are
            // deliberately unread (privacy) — only the exception identity
            // strings (exceptionName, className) are collected.
            return Diagnostic(
                kind: .crash,
                terminationReason: crash.terminationReason?.rawValue,
                terminationCategory: crash.terminationCategory?.rawValue,
                exceptionType: crash.exceptionType,
                exceptionCode: crash.exceptionCode,
                signal: crash.signal,
                // Summary line only, large addresses redacted (VMRegionInfo).
                virtualMemoryRegionInfo: VMRegionInfo.redacted(crash.virtualMemoryRegionInfo),
                objcExceptionName: crash.exceptionReason?.exceptionName,
                objcExceptionClassName: crash.exceptionReason?.className,
                callStackTree: tree(from: crash.callStackTree)
            )
        case .hang(let hang):
            guard collects.contains(.hangs) else { return nil }
            return Diagnostic(
                kind: .hang,
                hangDurationSeconds: hang.hangDuration.converted(to: .seconds).value,
                callStackTree: tree(from: hang.callStackTree)
            )
        case .cpuException(let cpu):
            guard collects.contains(.cpuExceptions) else { return nil }
            return Diagnostic(
                kind: .cpuException,
                totalCPUTimeSeconds: cpu.totalCPUTime.converted(to: .seconds).value,
                totalSampledTimeSeconds: cpu.totalSampledTime.converted(to: .seconds).value,
                callStackTree: tree(from: cpu.callStackTree)
            )
        case .diskWriteException(let diskWrite):
            guard collects.contains(.diskWriteExceptions) else { return nil }
            return Diagnostic(
                kind: .diskWriteException,
                writesCausedBytes: diskWrite.totalBytesWritten.converted(to: .bytes).value,
                callStackTree: tree(from: diskWrite.callStackTree)
            )
        case .appLaunch(let appLaunch):
            guard collects.contains(.appLaunches) else { return nil }
            return Diagnostic(
                kind: .appLaunch,
                launchDurationSeconds: appLaunch.launchDuration.converted(to: .seconds).value,
                callStackTree: tree(from: appLaunch.callStackTree)
            )
        #if os(iOS) && !targetEnvironment(macCatalyst)
        case .memoryException(let memoryException):
            guard collects.contains(.memoryExceptions) else { return nil }
            // Kind + tree only; MemoryExceptionDiagnostic has no scalar fields.
            return Diagnostic(
                kind: .memoryException,
                callStackTree: tree(from: memoryException.callStackTree)
            )
        #endif
        @unknown default:
            // DiagnosticResult is a library-evolution enum; future kinds are
            // dropped rather than guessed at.
            return nil
        }
    }

    // MARK: - Tree conversion (struct-to-struct)

    /// Converts and trims to the shared wire limits. Chains are cut at
    /// `Limits.maxDepth` *while* mapping (keeping the innermost frames — the
    /// root is the crash site), so no deeper tree is ever built in memory:
    /// a stack overflow's thousands of frames would otherwise be walked and
    /// released recursively on a 512 KB cooperative-thread stack. The
    /// frame, thread, and binary caps follow via `limited()`.
    static func tree(from tree: MetricKit.CallStackTree) -> DebrisModels.CallStackTree {
        DebrisModels.CallStackTree(
            callStackPerThread: tree.callStackPerThread,
            threads: tree.callStackThreads.map { thread in
                DebrisModels.CallStackTree.Thread(
                    threadAttributed: thread.threadAttributed,
                    rootFrames: thread.rootFrames.map { frame(from: $0, depth: 1) }
                )
            },
            binaryInfo: Dictionary(uniqueKeysWithValues: tree.binaryInfo.map { key, info in
                (key.uuidString, DebrisModels.CallStackTree.BinaryInfo(name: info.name))
            })
        ).limited()
    }

    /// Recursion is bounded by `Limits.maxDepth`.
    private static func frame(from frame: CallStackFrame, depth: Int) -> DebrisModels.CallStackTree.Frame {
        let keepsSubFrames = depth < DebrisModels.CallStackTree.Limits.maxDepth
            && frame.subFrames.isEmpty == false
        return DebrisModels.CallStackTree.Frame(
            binaryUUID: frame.binaryUUID?.uuidString,
            offsetIntoBinaryTextSegment: frame.offsetIntoBinaryTextSegment,
            sampleCount: frame.sampleCount,
            subFrames: keepsSubFrames
                ? frame.subFrames.map { Self.frame(from: $0, depth: depth + 1) } : nil
        )
    }
}
#endif

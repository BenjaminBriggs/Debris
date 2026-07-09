import Foundation

/// Protocols mirroring the MX* properties Debris reads. MetricKit types cannot
/// be constructed in tests, so the mapper is written against these and the MX
/// types conform via extensions in MetricKitSubscriber.swift.
protocol DiagnosticMetadataProviding {
    var wireOSVersion: String { get }
    var wireDeviceModel: String { get }
    var wireBuildNumber: String { get }
    var wirePlatformArchitecture: String? { get }
}

protocol AnyDiagnosticProviding {
    var wireMetadata: DiagnosticMetadataProviding { get }
    /// Raw `MXCallStackTree.jsonRepresentation()`.
    var callStackTreeJSON: Data { get }
}

protocol CrashDiagnosticProviding: AnyDiagnosticProviding {
    var wireTerminationReason: String? { get }
    var wireVirtualMemoryRegionInfo: String? { get }
    var wireExceptionType: Int? { get }
    var wireExceptionCode: Int? { get }
    var wireSignal: Int? { get }
    var wireObjCExceptionName: String? { get }
    var wireObjCExceptionClassName: String? { get }
}

protocol HangDiagnosticProviding: AnyDiagnosticProviding {
    var wireHangDurationSeconds: Double { get }
}

protocol CPUExceptionDiagnosticProviding: AnyDiagnosticProviding {
    var wireTotalCPUTimeSeconds: Double { get }
    var wireTotalSampledTimeSeconds: Double { get }
}

protocol DiskWriteExceptionDiagnosticProviding: AnyDiagnosticProviding {
    var wireWritesCausedBytes: Double { get }
}

protocol AppLaunchDiagnosticProviding: AnyDiagnosticProviding {
    var wireLaunchDurationSeconds: Double { get }
}

/// One delivered MXDiagnosticPayload, abstracted.
protocol DiagnosticPayloadProviding {
    var wireWindowStart: Date { get }
    var wireWindowEnd: Date { get }
    var wireCrashes: [CrashDiagnosticProviding] { get }
    var wireHangs: [HangDiagnosticProviding] { get }
    var wireCPUExceptions: [CPUExceptionDiagnosticProviding] { get }
    var wireDiskWriteExceptions: [DiskWriteExceptionDiagnosticProviding] { get }
    var wireAppLaunches: [AppLaunchDiagnosticProviding] { get }
}

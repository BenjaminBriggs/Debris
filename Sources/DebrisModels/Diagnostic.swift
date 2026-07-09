import Foundation

public enum DiagnosticKind: String, Codable, Sendable, CaseIterable {
    case crash
    case hang
    case cpuException
    case diskWriteException
    case appLaunch
}

/// One MetricKit diagnostic, flattened to the fields Debris collects.
///
/// Privacy: `composedMessage` (NSException reasons can embed user strings) and
/// `regionFormat` are deliberately not part of the wire contract.
public struct Diagnostic: Codable, Sendable, Equatable {
    public var kind: DiagnosticKind

    // crash
    public var terminationReason: String?
    public var exceptionType: Int?
    public var exceptionCode: Int?
    public var signal: Int?
    public var virtualMemoryRegionInfo: String?
    public var objcExceptionName: String?
    public var objcExceptionClassName: String?

    // hang
    public var hangDurationSeconds: Double?

    // cpuException
    public var totalCPUTimeSeconds: Double?
    public var totalSampledTimeSeconds: Double?

    // diskWriteException
    public var writesCausedBytes: Double?

    // appLaunch
    public var launchDurationSeconds: Double?

    /// Verbatim `MXCallStackTree.jsonRepresentation()`.
    public var callStackTree: JSONValue

    public init(
        kind: DiagnosticKind,
        terminationReason: String? = nil,
        exceptionType: Int? = nil,
        exceptionCode: Int? = nil,
        signal: Int? = nil,
        virtualMemoryRegionInfo: String? = nil,
        objcExceptionName: String? = nil,
        objcExceptionClassName: String? = nil,
        hangDurationSeconds: Double? = nil,
        totalCPUTimeSeconds: Double? = nil,
        totalSampledTimeSeconds: Double? = nil,
        writesCausedBytes: Double? = nil,
        launchDurationSeconds: Double? = nil,
        callStackTree: JSONValue
    ) {
        self.kind = kind
        self.terminationReason = terminationReason
        self.exceptionType = exceptionType
        self.exceptionCode = exceptionCode
        self.signal = signal
        self.virtualMemoryRegionInfo = virtualMemoryRegionInfo
        self.objcExceptionName = objcExceptionName
        self.objcExceptionClassName = objcExceptionClassName
        self.hangDurationSeconds = hangDurationSeconds
        self.totalCPUTimeSeconds = totalCPUTimeSeconds
        self.totalSampledTimeSeconds = totalSampledTimeSeconds
        self.writesCausedBytes = writesCausedBytes
        self.launchDurationSeconds = launchDurationSeconds
        self.callStackTree = callStackTree
    }
}

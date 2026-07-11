import Foundation

public enum DiagnosticKind: String, Codable, Sendable, CaseIterable {
    case crash
    case hang
    case cpuException
    case diskWriteException
    case appLaunch
    /// Out-of-memory termination (iOS-only in practice; the wire doesn't care).
    case memoryException
    /// Developer-recorded event (`DebrisReporter.capture`) — the one kind not
    /// sourced from MetricKit. An explicit API call, never a signal handler.
    case nonFatal
}

/// One MetricKit diagnostic, flattened to the fields Debris collects.
///
/// Privacy: `ObjectiveCExceptionReason`'s `composedMessage`/`formatString`/
/// `arguments` (NSException reasons can embed user strings) and `regionFormat`
/// are deliberately not part of the wire contract; only the `exceptionName`
/// and `className` identity strings are carried.
public struct Diagnostic: Codable, Sendable, Equatable {
    public var kind: DiagnosticKind

    // crash
    /// `CrashDiagnostic.TerminationReason.rawValue`.
    public var terminationReason: String?
    /// `CrashDiagnostic.TerminationCategory.rawValue`, e.g. "badAccess", "watchdog".
    public var terminationCategory: String?
    public var exceptionType: Int?
    /// Full-width Mach exception code; JSON numbers carry UInt64 losslessly.
    public var exceptionCode: UInt64?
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

    // nonFatal
    /// Developer-authored description of the event. Like breadcrumbs: never
    /// put user content in it — it is uploaded verbatim.
    public var nonFatalMessage: String?
    /// Optional stable grouping key; when present it defines the group
    /// (stable across releases even as the call site moves).
    public var nonFatalKey: String?
    /// Optional developer-set key/value detail shown on the event's detail
    /// page. Like the message: never put user content in it.
    public var nonFatalContext: [String: String]?

    /// Typed wire mirror of MetricKit's call stack tree.
    public var callStackTree: CallStackTree

    /// App-recorded events from the session the diagnostic is attributed to,
    /// oldest first. Attached to crashes and memory exceptions (both end the
    /// recorded session).
    public var breadcrumbs: [Breadcrumb]?

    public init(
        kind: DiagnosticKind,
        terminationReason: String? = nil,
        terminationCategory: String? = nil,
        exceptionType: Int? = nil,
        exceptionCode: UInt64? = nil,
        signal: Int? = nil,
        virtualMemoryRegionInfo: String? = nil,
        objcExceptionName: String? = nil,
        objcExceptionClassName: String? = nil,
        hangDurationSeconds: Double? = nil,
        totalCPUTimeSeconds: Double? = nil,
        totalSampledTimeSeconds: Double? = nil,
        writesCausedBytes: Double? = nil,
        launchDurationSeconds: Double? = nil,
        nonFatalMessage: String? = nil,
        nonFatalKey: String? = nil,
        nonFatalContext: [String: String]? = nil,
        callStackTree: CallStackTree,
        breadcrumbs: [Breadcrumb]? = nil
    ) {
        self.kind = kind
        self.terminationReason = terminationReason
        self.terminationCategory = terminationCategory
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
        self.nonFatalMessage = nonFatalMessage
        self.nonFatalKey = nonFatalKey
        self.nonFatalContext = nonFatalContext
        self.callStackTree = callStackTree
        self.breadcrumbs = breadcrumbs
    }
}

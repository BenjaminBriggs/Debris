# MetricKit 27 — implementation notes for Debris

Distilled from the WWDC26 session 222 ("Meet the new MetricKit") and the
Apple docs (July 2026). The authoritative API surface is the
`.swiftinterface` in the SDK:
`$(xcrun --sdk iphoneos --show-sdk-path)/System/Library/Frameworks/MetricKit.framework/Modules/MetricKit.swiftmodule/`.
Apple's doc pages are a JS app; fetch machine-readable content from
`https://developer.apple.com/tutorials/data/documentation/metrickit/<page>.json`.

## API model

- `MetricManager` (new, replaces deprecated `MXMetricManager`). Two
  AsyncSequences per instance: `metricReports` (daily aggregates) and
  `diagnosticReports` (one report per event). Both report types are
  `Codable`.
- Subscribe **at app startup** and keep the manager (and consuming task)
  alive for the app's lifetime — late subscription loses data. Use ONE
  manager instance registering everything needed.

## Delivery semantics (not visible in the interface)

- **Metric reports**: once per day "when conditions permit". Each contains
  a full-day interval entry plus hours-long breakdown entries.
  `report.environment` is *optional* on metric reports.
- **Diagnostic reports**: one per event. Hangs / CPU / disk-write / memory
  exceptions can arrive **mid-session, immediately**; crashes necessarily
  arrive on a later launch. `report.environment` is *required*.
- `MemoryExceptionDiagnostic` fires when the app or an extension exceeds
  its memory limit. iOS-only (unavailable macOS/Catalyst/visionOS).

## Call stacks

- `CallStackTree.callStackThreads[].rootFrames[]` recursive via
  `subFrames`; `forEachFrame { }` does the traversal.
- Frames carry `binaryUUID`/`address`/`offsetIntoBinaryTextSegment`
  (all optional) — **no symbol names anywhere**; symbolication remains a
  server-side concern. Binary names live in `tree.binaryInfo[uuid].name`
  (deduplicated map, key = the frame's `binaryUUID`).
- `callStackPerThread == true` → per-thread stacks with `threadAttributed`
  marking the attributed thread; `false` → merged/sampled.

## Fields Debris uses vs. deliberately drops

Use: kind-specific payloads, `terminationCategory` (correlates with
termination metrics), `terminationReason.rawValue`, `exceptionType`,
`exceptionCode` (UInt64), `signal`, `exceptionReason.exceptionName` /
`.className` / `.exceptionType` (strings only), `timeRange` (day-coarse),
environment: `osVersion`, `deviceType`, `platformArchitecture`,
`applicationVersion`, `applicationBuildVersion`, `bundleIdentifier`,
`isTestFlightApp`, `lowPowerModeEnabled`.

Drop (privacy, never encode): `regionFormat`,
`exceptionReason.composedMessage` / `.formatString` / `.arguments`,
`environment.signpostData`, `environment.states` (StateReporting),
`pid`.

## Metrics (roadmap item 2 scope)

- `MetricResult` cases route by `.metricGroup`. Values are
  `Measurement<…>` scalars, `Histogram<…>` (ordered buckets:
  lower/upper bound + count), or `AverageStatistics` (average, count —
  0 = unavailable, optional stddev).
- Collect (performance/stability): `hangTime`, `hitchTime`,
  `scrollHitchTime`, `applicationResumeTime`, `timeToFirstDraw`,
  `optimizedTimeToFirstDraw`, `extendedLaunch`,
  `foregroundTermination`/`backgroundTermination` (counts by cause —
  `memoryLimitTerminationCount` ≈ OOM count; normal vs abnormal counts =
  crash-free-session denominator). Opt-in tier: `cpuTime`,
  `cpuInstructionsCount`, `peakMemory`, `suspendedMemory`, `gpuTime`,
  `metalFrameRate`.
- Never: `locationActivityTime`, `cellularConditionTime`,
  `pixelLuminance`, `totalFileCount`/`totalFileSize`/
  `totalDiskSpaceCapacity`, WiFi/cellular transfer totals, signposts,
  StateReporting entries. Always switch with `@unknown default`.
- StateReporting is out of scope for Debris; note only that
  `hasExceededStateLimit` exists on the metric environment.

## Testing

- **Xcode Debug ▸ Simulate MetricKit Payloads works with the new API** —
  simulated reports (sample data) are delivered to the app's
  `MetricManager` streams; use for in-app handling tests on device or in
  development. Docs recommend validating on real devices for real events.
- Both report types are Codable → JSON fixtures decode directly into
  Apple's types for unit-testing mappers (runtime availability applies:
  iOS 27 simulator, not a macOS 26 host).
- `trackLaunchTask(id:)` extends launch measurement past first draw
  (16 concurrent max, 128-char IDs) — not used by Debris itself; apps may
  use it and it shows up as `extendedLaunch`.

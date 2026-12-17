# Data Inventory

Every field that leaves the device, where it comes from, and why it is
collected — plus the explicit list of what never leaves and how that is
enforced. Verify this page against `DiagnosticMapper`, `MetricsMapper`, and
the `DebrisModels` wire structs; if they ever disagree, the code is the
truth and this page has a bug.

## Identifiers — the whole story

| Field | What it is | Linkability |
| --- | --- | --- |
| `reportID` | Random UUID per report, generated at map time. | The server's idempotency key. Links retries of *one report*, nothing else. |
| `installToken` | Random, app-scoped UUID from `InstallTokenStore`. | Links one install's reports **within a 30-day epoch** for distinct-device counts ("users affected", crash-free users, adoption). Rotated every 30 days with the old value destroyed, so reports more than an epoch apart are unlinkable regardless of server behavior. Never hardware-derived (no IDFV/IDFA), never shared across apps, resets on reinstall. |
| `sampleRate` | The sampling fraction the install reports under, when below 1. | Not an identifier; lets the server scale counts by 1/rate. |

There is no user identity, no email, no account linkage, and no way to look
up "what did this person's device do" beyond one epoch. Combining a token
with out-of-band knowledge can identify at most one month of one install's
reports — that is the accepted, documented cost of user counts, decided
explicitly (a 2026-07-11 decision, recorded in the roadmap's design
invariants and the README's privacy section).

## Diagnostic reports (`/api/v1/reports`)

Per report — all sourced from `DiagnosticReport.environment` unless noted:

| Field | MetricKit source | Why |
| --- | --- | --- |
| `appBundleID` | `bundleIdentifier` | Bundle-ID binding at ingest (key can only submit for its own app). |
| `appVersion`, `buildNumber` | `applicationVersion`, `applicationBuildVersion` | Version health, regression detection, adoption. |
| `osVersion` | `osVersion.number` (e.g. "27.0") | OS breakdowns. The OS *build* number is deliberately not read. |
| `platform` | `osVersion.platform` | iOS/macOS split. |
| `deviceModel` | `deviceType` | Hardware family only (e.g. `iPhone15,3`). |
| `platformArchitecture` | `platformArchitecture` | Symbolication correctness. |
| `isTestFlightApp` | `isTestFlightApp` | Production/TestFlight split — beta noise never blends into headlines. |
| `lowPowerModeEnabled` | `lowPowerModeEnabled` | Triage context (hangs under low power). |
| `windowStart`, `windowEnd` | `timeRange` | MetricKit's reporting window, truncated to UTC midnights — MetricKit's values aren't trusted to be day-aligned, and a local day boundary would encode the device's UTC offset. The only time on the wire. |

Per diagnostic, by kind (from `DiagnosticReport.result`):

| Kind | Fields | Source |
| --- | --- | --- |
| crash | `terminationReason`, `terminationCategory` (e.g. `badAccess`), `exceptionType`, `exceptionCode`, `signal`, `virtualMemoryRegionInfo`, `objcExceptionName`, `objcExceptionClassName` | `CrashDiagnostic`. Only the exception *identity* strings — never `composedMessage`/`formatString`/`arguments`, which can embed user content. `virtualMemoryRegionInfo` is only its summary line ("0x10 is not in any region."), every number ≥ 1 MiB replaced with `<redacted>`; the region table (shared-cache addresses, path tails) is dropped. |
| hang | `hangDurationSeconds` | `HangDiagnostic.hangDuration` |
| cpuException | `totalCPUTimeSeconds`, `totalSampledTimeSeconds` | `CPUExceptionDiagnostic` |
| diskWriteException | `writesCausedBytes` | `DiskWriteExceptionDiagnostic` |
| appLaunch | `launchDurationSeconds` | `AppLaunchDiagnostic` |
| memoryException | kind + stack only | `MemoryExceptionDiagnostic` has no scalar fields. |
| nonFatal | `nonFatalMessage`, `nonFatalKey`, `nonFatalContext` | Developer-authored via `capture(_:key:context:)` — **never put user content in them**; server caps sizes. |

Non-fatals are built in-process, so their environment fields come from
`Bundle`/`ProcessInfo`/`sysctl` rather than MetricKit: the same values,
with `platform` "macOS" and the Mac model (`hw.model`) under Mac Catalyst,
a window of today's UTC midnight, and `isTestFlightApp` copied from the
latest MetricKit delivery (nil before the first one — the only offline
source; nothing is fetched).

Every diagnostic carries `callStackTree`: per thread, a flat list of frames
as `depth + binaryUUID + offsetIntoBinaryTextSegment (+ sampleCount)`, with
binary *names* deduplicated in a `binaryInfo` map. No absolute `address` is
sent: for shared-cache frames, address minus offset is the per-boot
shared-cache slide, identical in every app on the device until reboot.
Trees are trimmed to 200 frames deep (innermost kept), 10,000 frames, 256
threads, and 2,000 binaries. Stacks are **not symbolicated on-device** — no
symbol names leave the device; the server resolves frames only against
symbol maps you upload.

Crashes and memory exceptions also carry `breadcrumbs`: developer-authored
messages (≤200 chars, ≤100/session) with **offsets from session start** —
never wall-clock time.

## Metric reports (`/api/v1/metrics`)

One payload per device per day of use. Environment fields mirror the table
above (all optional; `appVersion` is MetricKit's `latestApplicationVersion`,
flagged with `includesMultipleAppVersions` when approximate). Families, all
from Apple's daily aggregates:

- Collected by default (`metrics`): `hangTime`, `hitchTime`,
  `applicationResumeTime`, `timeToFirstDraw`, `optimizedTimeToFirstDraw`,
  `extendedLaunch` histograms/rates, and
  `foregroundTermination`/`backgroundTermination` counts — the crash-free
  denominator, from Apple's own tallies rather than any launch ping.
- Opt-in (`resource_metrics`): `cpuTimeSeconds`, `cpuInstructionsCount`,
  `peakMemoryBytes`, `suspendedMemoryBytes`, `gpuTimeSeconds`,
  `metalFrameRate` (per developer-named Metal layer).

Only each report's full-day aggregate is read: MetricKit's hour-granularity
breakdown entries are dropped, keeping reporting day-coarse.

## Request metadata

Every upload is an HTTPS `POST` to the configured endpoint carrying
`Content-Type`, `X-API-Key` (the app's ingest key), a fixed
`User-Agent: Debris/<SDK version>`, and a fixed `Accept-Language: en` —
replacing CFNetwork's defaults, which name the host app and its build and
list the user's preferred languages. No cookies are sent or stored, no
response is cached, and redirects are never followed. Reports from
different install-token epochs never share a request, a connection, or a
drain: each epoch uploads in its own drain, an upload interval apart.

## Never collected

Enforced structurally — the wire types have no fields for these and the
mappers never read the source properties:

- Location activity, cellular condition, pixel luminance, battery,
  device storage (disk capacity, file counts and sizes), network transfer
  volumes (cellular and WiFi).
- NSException `composedMessage` / `formatString` / `arguments`.
- `regionFormat` (locale), `pid`, signpost data, StateReporting.
- OS build numbers; any time finer than a UTC day; symbol names; absolute
  memory addresses.
- Client IP addresses — the server never reads, stores, or logs them, and
  runs no access log.

## Server-side handling

- `received_on` is a DATE. Retention deletes reports after
  `RETENTION_MONTHS` (default 6) automatically — it cannot be disabled.
  Daily metric reports go after two weeks (`METRICS_RAW_DAYS`), once they
  have been added into daily totals.
- Daily totals hold counts per app, day and version. Beside them the server
  keeps one row per install token seen in the last 30 days: the last day it
  sent metrics, the last day it crashed, its newest version, and how many
  devices it stands for under sampling. That is how it counts users without
  rereading a month of reports.
- The server may store less than it is sent: metrics from a share of
  devices, or a crash without its call stack when its group already has
  enough that day. It never stores more.
- API keys are stored as SHA-256 digests. The report is stored re-encoded
  from the typed wire schema (`diagnostic_raw`) for re-grouping and display —
  stronger than verbatim: any key outside this inventory is dropped at
  decode, so nothing beyond the schema can persist even if a client smuggles
  it (machine-checked by the server's negative-persistence tests).
- Under sampling, dashboard counts are estimates scaled by 1/rate. When the
  server itself keeps metrics from only a share of devices, the rate stored
  with each report is the phone's times the server's.

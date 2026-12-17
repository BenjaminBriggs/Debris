# Getting Started

Integrate Debris in an app in three steps: register the app on your
DebrisServer dashboard, bundle the generated plist, and call `start()`.

## Requirements

- iOS 27 / macOS 27 (Mac Catalyst 27) deployment target — Debris uses
  MetricKit's Swift-native `diagnosticReports`/`metricReports` sequences.
  tvOS targets compile (the module is empty there); on visionOS diagnostics
  work but MetricKit provides no metric reports.
- Swift 6. The package has zero dependencies.
- A running [DebrisServer](https://github.com/BenjaminBriggs/Debris/tree/main/Server),
  reachable over https.

## Installation

Add the package in Xcode (File ▸ Add Package Dependencies) or in
`Package.swift`:

```swift
.package(url: "https://github.com/BenjaminBriggs/Debris.git", .upToNextMinor(from: "0.2.0"))
```

and depend on the `Debris` product (plus `DebrisDebugUI` for the debug
screen, if wanted). Releases follow semver; each release's wire-schema
compatibility is recorded in the repo's `CHANGELOG.md`. Pin to the minor
version: before 1.0 a minor release may bump the wire schema, and then the
server must be upgraded first.

## 1. Register the app

On the dashboard, open **Apps ▸ Register an app** (name + bundle ID). The
response shows the app's API key and a generated `DebrisConfig.plist`
**once** — keys are stored hashed server-side and cannot be retrieved later.
Download the plist now; if it's lost, rotate the key for a new one.

## 2. Bundle DebrisConfig.plist

Add the plist to your app target. Its keys:

| Key | Required | Meaning |
| --- | --- | --- |
| `endpoint_url` | yes | Full reports URL, e.g. `https://host/api/v1/reports`. Must be https (http only for localhost). The metrics URL is derived as its sibling. |
| `api_key` | yes | The app's ingest token (`dbr_…`). Low-privilege: it can only submit reports for its own bundle ID. |
| `collects` | no | Exactly what to collect. Absent = defaults (`crashes`, `hangs`, `memory_exceptions` (iOS-only OOM terminations), `non_fatals`, plus performance `metrics`). Other values: `cpu_exceptions`, `disk_write_exceptions`, `app_launches`, `resource_metrics` (opt-in CPU/GPU/memory tier). |
| `upload_interval` | no | Minimum seconds between successful upload drains. Default 86400 — one drain per day; `0` uploads at every opportunity. MetricKit delivers a day or a launch late, and the dashboard resolves nothing finer than a day, so a daily drain adds no visible delay. |
| `sample_rate` | no | Install-cohort sampling fraction `0.001...1`, default 1. Set from the dashboard's app page, for large fleets only: sampled counts are estimates, and a crash on a handful of devices may never be reported at all. See <doc:HowDebrisWorks>. |
| `metrics_sample_rate` | no | The same for daily metrics alone. Default: the same as `sample_rate`. A large fleet can keep every crash and take metrics from a share of its installs. |
| `metrics_upload_spread` | no | Daily metrics wait a random time up to this many seconds before they upload, `0...3600`, default 300, so a push notification doesn't bring a whole fleet's in one minute. Crashes never wait. Set `0` while you're testing an integration. |

## 3. Start the reporter

Call once, early in launch, and don't swallow the error — a missing or
malformed plist is the most common integration failure:

```swift
import Debris

do {
    try DebrisReporter.shared.start()   // reads DebrisConfig.plist
} catch {
    // DebrisError.missingOrInvalidConfiguration or .insecureEndpoint
    logger.error("Debris not started: \(String(describing: error))")
}
```

Manual setups and tests can pass a ``DebrisConfiguration`` directly via
``DebrisReporter/start(configuration:)``.

In **app extensions** (`.appex`), `start()` is deliberately a no-op (logged):
MetricKit delivery to extension processes is untested, the foreground upload
trigger never fires there, and the extension's own container would mint a
second install token — one device counted twice in "users affected". Add
Debris to the host app only.

## User opt-out

Back a "share diagnostics" toggle with
``DebrisReporter/setCollectionEnabled(_:)`` — persisted, callable before or
after `start()`. Disabling stops new diagnostics, metrics, breadcrumbs, and
non-fatals from being saved *and* stops queued reports from uploading, from
the next request on. It returns false if the choice couldn't be saved (a
full disk): it then holds only until the app exits. For a full "forget me",
pair it with ``DebrisReporter/purgeLocalData()``, which deletes the pending
queues, breadcrumb logs (this session's trail included), upload status, and
the install token — anything recorded afterwards starts from a fresh token
and trail, so nothing links across the purge.

```swift
DebrisReporter.shared.setCollectionEnabled(false)
DebrisReporter.shared.purgeLocalData()
```

## Breadcrumbs

Record app events to see what led up to a crash:

```swift
DebrisReporter.shared.addBreadcrumb("opened checkout")
```

Kept on disk per session (last 100, messages capped at 200 characters),
timestamped as offsets from session start (wall-clock time never leaves the
device), and attached to crashes and memory exceptions from that session;
the dashboard shows them on the crash page. Attribution is best-effort:
MetricKit delivers a crash on a later launch, and the previous session's
trail is the one attached. Never put user content in messages: they upload
verbatim with crash reports.

## Non-fatal events

Record an error your code handled but wants counted, grouped, and triaged
like a crash:

```swift
DebrisReporter.shared.capture(
    "payment decode failed",
    key: "payment-decode",                       // stable group identity
    context: ["endpoint": "/v2/checkout"]        // detail-page key/values
)
```

The event carries the calling thread's unsymbolicated stack (the same
binary + offset shape as a crash's, so symbol maps resolve it) and the
current session's breadcrumbs, and uploads with the next due drain. `key`,
when given, defines the crash group and should stay stable across releases;
without it, events group by message. `context` is up to 20 pairs, keys up to
64 characters and values up to 200. Capped at 100 events per session;
messages at 500 characters, keys at 200. Gated by the `non_fatals` collect
flag (on by default). As with breadcrumbs, no user content: every field
uploads verbatim. See ``DebrisReporter/capture(_:key:context:)``.

## Debug UI

The `DebrisDebugUI` library product (separate, so the reporter stays
UI-free) ships `DebrisStatusView`, a SwiftUI view for your app's debug
menu: the latest metric report's hang/resume histograms and termination
counts, pending queue depths, the last successful upload, the last upload
outcome, and the last local save failure (a full disk losing reports). The
outcome row is the fastest way to catch a broken setup — a wrong
`endpoint_url` or `api_key` shows up as a red "Rejected (HTTP 401/404)"
while the reports wait in the queue for a fixed configuration.

```swift
import DebrisDebugUI

NavigationLink("Debris status") { DebrisStatusView() }
```

The underlying data is available as ``DebrisReporter/statusSnapshot()``
(nil before `start()`).

## Symbolication

Call stacks arrive server-side as `binary + UUID + offset`. Upload symbol
maps from your dSYMs — typically from CI at release time, which also stamps
the version's release date on the dashboard. Given the app's archive,
`debris-symbols` uploads every dSYM in it (covering frameworks and
extensions) under the version and build number in its `Info.plist`:

```sh
DEBRIS_SYMBOLS_KEY=dbrs_... debris-symbols MyApp.xcarchive \
    --upload https://debris.example.com
```

On GitHub Actions, the `upload-symbols` action in the Debris repository does
the same in one step. Uploads authenticate with the app's *symbols key*
(`dbrs_…`, shown once at registration or rotation on the dashboard's Apps
page), read from the `DEBRIS_SYMBOLS_KEY` environment variable — a CI-side
secret, deliberately distinct from the bundled `dbr_…` ingest key, which
cannot upload symbols. The dashboard then resolves frames lazily on first
view. Symbol-level only; file/line resolution stays offline with your
dSYMs.

Only function names and offsets leave the machine, never the dSYMs, and
uploading is optional: without symbols, frames read `binary + offset`. To
read a crash either way, download its JSON from the crash page and name its
frames on your machine, with file and line and nothing uploaded:

```sh
debris-symbols symbolicate crash-<id>.json MyApp.xcarchive
```

[Symbolication](https://github.com/BenjaminBriggs/Debris/blob/main/docs/symbolication.md)
details what is sent and how to leave binaries out, with recipes for GitHub
Actions, Xcode Cloud, fastlane and an Xcode build phase.

## Testing the integration

The minutes-not-days path: with the app running from Xcode, use
**Debug ▸ Simulate MetricKit Payloads** — sample diagnostics are delivered
to the running app's `MetricManager` streams immediately (confirmed working
with the iOS 27 typed streams Debris consumes) and upload on the next
drain. This is the fastest way to see a first crash on the dashboard.

For real events: run the app on a device, crash it, relaunch — MetricKit
delivers the diagnostic on a later launch, and validation on real devices
is still the ground truth. MetricKit produces no real diagnostics in the
Simulator. `capture(_:)` works anywhere immediately,
including the Simulator. Server-side, `swift run App seed-demo` fills the
dashboard with realistic demo data without any device.

The [Example app](https://github.com/BenjaminBriggs/Debris/tree/main/Example)
is a ready-made verification harness: it starts the reporter against a local
DebrisServer (surfacing `start()` errors instead of swallowing them), has
one-tap crash/hang/OOM/non-fatal triggers plus breadcrumbs, embeds
`DebrisStatusView`, and demonstrates the opt-out and purge APIs. Drop your
app's `DebrisConfig.plist` over the placeholder and every trigger lands on
your dashboard.

![Debris](docs/images/banner.svg)

**Privacy-preserving crash reporting for iOS, macOS, and visionOS, built on
MetricKit.**

Debris collects the diagnostics Apple already generates on-device (crashes,
hangs, memory exceptions, and optionally CPU/disk-write exceptions and slow
launches) plus daily performance metrics (hangs, hitches, launch/resume times,
termination counts), converts them to a compact typed JSON wire format
(schema v2), and uploads them to your own [DebrisServer](Server/README.md),
which lives in this repository's `Server/` folder, or to any backend that
speaks the published [wire contract](Spec/README.md).

- **iOS 27+ / macOS 27+ / visionOS 27+** (MetricKit's Swift Codable
  diagnostics API), Swift 6, zero dependencies. On visionOS, diagnostics work;
  daily metrics don't (`MetricManager.metricReports` is visionOS-unavailable),
  and CI builds the platform to keep that claim honest. `DebrisModels` (the
  wire package) still builds and runs on macOS 15+ and Linux for the server.
- **No permanent identifiers.** No device ID, no user identity, no IPs stored
  server-side. The only identifier is a random, app-scoped install token the
  SDK **rotates every 30 days** (destroying the old value), so distinct-device
  counts work but reports more than a month apart are unlinkable — a cap
  enforced in this SDK's code, verifiably, not by server policy. Never
  hardware-derived; resets on reinstall.
- **Offline-safe.** MetricKit persists diagnostics on-device until the next
  launch; Debris then queues reports on disk (capped at 100 diagnostic reports
  / 20 MB and 30 metric reports / 2 MB, oldest evicted first) and keeps them
  through network failures, server errors, and server refusals such as a
  wrong API key. A report is deleted only when the server acknowledges it, or
  when the server rejects that one report as malformed or oversized (400,
  422, 413) — never its batch-mates.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/dashboard-dark.png">
  <img src="docs/images/dashboard-light.png" alt="The DebrisServer dashboard's overview: fleet crash-free sessions, diagnostics, open and regressed groups, then a row per app with its crash-free rate, a 30-day pixel trend, and crash, OOM and group counts.">
</picture>

*The DebrisServer dashboard, with demo data.*

## Documentation

The DocC catalog in
[`Sources/Debris/Debris.docc`](Sources/Debris/Debris.docc) (browsable in
Xcode, and readable as plain markdown) covers three things, kept distinct:

- [Getting Started](Sources/Debris/Debris.docc/GettingStarted.md) — integrate,
  configure the plist, breadcrumbs, non-fatals, debug UI, symbol upload.
- [How Debris Works](Sources/Debris/Debris.docc/HowDebrisWorks.md) — the
  pipeline, stage by stage, and where each privacy/reliability property is
  enforced.
- [Data Inventory](Sources/Debris/Debris.docc/DataInventory.md) — **every
  field that leaves the device**, its MetricKit source, why it's collected,
  the never-collected list, and the install-token/sampling contracts.
  Written to be verified against the mappers, not merely believed.

For backends: the [wire contract](Spec/README.md) (OpenAPI 3.1, with request
fixtures the SDK's tests hold to its exact output), and
[Your own backend](docs/backend.md) — how to answer the SDK, and the
privacy duties any backend takes on.

## Integration

1. Add the package and link the `Debris` product into your app target:

```swift
.package(url: "https://github.com/BenjaminBriggs/Debris.git", .upToNextMinor(from: "0.2.0"))
```

   Releases follow semver; [CHANGELOG.md](CHANGELOG.md) records which wire
   schema each release speaks. Pin to the minor version (as above): before
   1.0 a minor release may bump the wire schema, and when it does, upgrade
   DebrisServer first — the server 422s unknown schema versions and the SDK
   discards reports the server can never accept.
2. In the Debris dashboard, open your app's page and download
   `DebrisConfig.plist`; add it to your app target.
3. Start the reporter early in launch:

```swift
import Debris
import os

@main
struct DemoApp: App {
    init() {
        do {
            try DebrisReporter.shared.start()
        } catch {
            // A missing or malformed DebrisConfig.plist is the most common
            // integration failure — never swallow it with try?.
            Logger(subsystem: "com.example.demo", category: "Debris")
                .error("Debris not started: \(String(describing: error))")
        }
    }
    ...
}
```

`start()` reads `DebrisConfig.plist` (`endpoint_url`, `api_key`, optional
`collects` array: `crashes`, `hangs`, `memory_exceptions` (iOS-only OOM
terminations), `non_fatals`, `cpu_exceptions`, `disk_write_exceptions`,
`app_launches`, `metrics`, `resource_metrics`). When `collects` is absent the
default is crashes + hangs + memory exceptions + non-fatals + performance
metrics; when present, exactly what's listed is collected. `endpoint_url`
must be https (plain http is accepted only for localhost); anything else
throws `DebrisError.insecureEndpoint`. Use `start(configuration:)` to
configure in code instead.

## Performance metrics

With `metrics` enabled (the default), Debris consumes MetricKit's daily metric
reports and uploads the performance/stability families only: hang time,
hitch time, application resume time, time to first draw
(plus the optimized and extended-launch variants), and foreground/background
termination counts (`memoryLimitTerminationCount` ≈ OOM count; the
foreground counts feed the dashboard's crash-free rate — bad-access,
abnormal, illegal-instruction, and watchdog exits are crashes, every exit is
a session). `resource_metrics`
opts into the CPU/GPU/memory tier: CPU time and instruction count, peak and
suspended memory, GPU time, and per-layer Metal frame rates.

Only the full-day aggregate of each report is used — hour-granularity
breakdown entries are dropped, matching Debris's day-coarse reporting
invariant. Never collected: location activity, cellular condition or
transfer, pixel luminance, battery, file counts/sizes, disk capacity, WiFi
transfer, signposts, and StateReporting entries — the wire types have no
fields for them.

## Upload batching

Uploads are throttled: pending diagnostics and metrics drain together at
`start()`, when the app returns to the foreground, and after each MetricKit
delivery — but only when the last completed drain is older than
`upload_interval` seconds (plist key; default 86400 — one drain per day, at
the first opportunity past the interval; `0` uploads at every opportunity).
A drain completes when everything pending left the queue, or when the server
refused the upload outright (a configuration problem retrying sooner can't
fix — the reports stay queued). Transient failures (network errors, 408,
429, 5xx, or a success response that isn't the server's acknowledgement,
such as a captive portal's page) keep reports queued and do not advance the
clock; automatic drains then back off, honoring the server's `Retry-After`
(up to a day) or doubling from one minute. A report saved while a drain is
running goes out in that same drain. MetricKit delivery is already day/launch delayed
and the dashboard resolves nothing finer than a day, so daily draining adds
no visible latency.

Each request carries at most 50 reports and 4 MB, and never mixes install
tokens. A drain sends one 30-day token epoch only: when a rotation leaves
reports from two epochs queued, the newer epoch waits for the next drain, so
the two tokens never upload back to back from one address. Requests carry a fixed `User-Agent: Debris/<version>`,
no cookies, and never follow redirects.

## Debug status view (`DebrisDebugUI`)

The `DebrisDebugUI` product (a separate library so the reporter stays UI-free)
ships `DebrisStatusView`, a SwiftUI readout for your app's debug menu: the
latest metric report's hang/resume histograms and termination counts, pending
upload queue depths, the last successful upload, the last upload outcome
(a red "Rejected (HTTP 401)" is the fastest way to catch a broken setup), and
the last local save failure (a full disk losing reports).

```swift
import DebrisDebugUI

NavigationLink("Debris status") { DebrisStatusView() }
```

For programmatic access, `DebrisReporter.shared.statusSnapshot()` returns the
same data as a `DebrisStatusSnapshot` (nil before `start()`).

## Breadcrumbs

Record app events to see what led up to a crash:

```swift
DebrisReporter.shared.addBreadcrumb("opened checkout")
```

Crumbs are kept on disk per app session (last 100, messages capped at 200
characters) and attached to any crash or memory exception MetricKit later
reports for that session (both end the recorded session); the dashboard shows
them on the crash page. Timestamps are offsets
from session start — wall-clock time never leaves the device. Attribution is
best-effort: MetricKit delivers crashes on a later launch, and the previous
session's trail is the one attached. Do **not** put user content in messages;
they are uploaded verbatim with crash reports.

## Non-fatals

Record an error your code handled but wants counted, grouped, and triaged
like a crash:

```swift
DebrisReporter.shared.capture(
    "payment decode failed", key: "payment-decode",
    context: ["endpoint": "/v2/checkout", "status": "422"]
)
```

The event uploads with the next due drain, carrying the calling thread's
unsymbolicated stack (same binary+offset shape as crashes — symbol maps
resolve it) and this session's breadcrumb trail. `key`, when given, defines
the crash group and stays stable across releases; without it events group by
message. `context` is optional key/value detail shown on the event's page
(up to 20 pairs, keys ≤ 64 chars, values ≤ 200). Capped at 100 events per
session; messages at 500 characters, keys at 200. Gated by the `non_fatals`
collect flag (on by default). As with breadcrumbs: no user content — every
field uploads verbatim.

## Sampling

For large fleets, `sample_rate` in DebrisConfig.plist (0.001–1, default 1, set
from the dashboard's app page) puts each install in or out of the reporting
cohort wholesale: the install rolls once per token epoch, out-of-cohort
installs collect and send nothing, and the roll re-happens at each 30-day
token rotation so no device is excluded forever. The server scales counts by
1/rate to estimate fleet totals; rates and ratios are unaffected. Leave it
at 1 for small fleets — sampled counts are estimates, and a crash affecting
a handful of devices may never be reported at all.

## Symbolication

Crash call stacks arrive as `binary name + UUID + offset`. Uploading
symbols is optional. With them, the dashboard names the function in each
frame (symbol-level only; file/line stays offline). Without them, it still
counts, groups and trends every crash, and frames read `binary + offset`.
Either way, `debris-symbols symbolicate` names a crash's frames on your
machine, with file and line, uploading nothing (see
[Symbolicate on your machine](#symbolicate-on-your-machine)).

Upload from the CI job that archives your app. Given the `.xcarchive`,
`debris-symbols` uploads every dSYM in it (the app's, and each embedded
framework's and extension's) under the version and build number in the
archive's `Info.plist`, the same ones MetricKit reports. Uploads
authenticate with the app's symbols key (`dbrs_…`), a CI secret separate
from the bundled ingest key, which cannot upload symbols. The first upload
for a version also stamps its release date on the dashboard.

### What leaves your machine

`debris-symbols` runs on your machine or CI runner, and sends your server
only what naming frames needs. Your dSYMs are never uploaded.

| In the archive | What is sent |
|---|---|
| `Info.plist` | The app version and build number. Not the bundle ID, team or signing identity. |
| Each dSYM | The binary's UUID and name, where its code ends, and the name and offset of every function in it, including private functions and code linked in from packages. Not its DWARF debug info: no source paths (which carry your user name), file names or line numbers. |
| `Products/` | Nothing. The app bundle, its provisioning profile and the files bundled in it are never read. |

None of it identifies your users; it's all build artifacts. Function names
are the part you might mind, since they can reveal internal or unreleased
work. Anyone with access to the dashboard sees them in stack traces, and
they're in the server's backups. To control that:

- **See what would be sent.** `debris-symbols MyApp.xcarchive --output
  symbols.json`, without `--upload`, writes exactly the payload and sends
  nothing.
- **Leave a binary out.** `--exclude Kit` (or `Kit.framework`, or
  `Kit.framework.dSYM`) skips that dSYM, such as a vendor's framework or an
  internal one. Repeat it for more. A name that matches nothing prints a
  warning rather than failing, so CI keeps working when a framework goes
  away.
- **Send nothing.** The rest of Debris works without symbols. To read a
  crash, download its JSON from the crash page and name its frames on your
  machine with `debris-symbols symbolicate` (see
  [Symbolicate on your machine](#symbolicate-on-your-machine)).

### GitHub Actions

```yaml
- name: Archive
  run: |
    xcodebuild archive -scheme MyApp -destination 'generic/platform=iOS' \
      -archivePath "$RUNNER_TEMP/MyApp.xcarchive"
- name: Upload symbols to Debris
  uses: BenjaminBriggs/Debris/upload-symbols@v0.3.0
  with:
    path: ${{ runner.temp }}/MyApp.xcarchive
    server-url: https://debris.example.com
    symbols-key: ${{ secrets.DEBRIS_SYMBOLS_KEY }}
```

The action runs on a macOS runner. It builds `debris-symbols` from its own
tag with the job's Xcode (a few seconds; nothing is downloaded). Pin the
release your app's `Debris` package is on, or its commit SHA. Its other
inputs:

- `exclude`: dSYMs to leave out, one name per line.
- `output`: also write the payload to a file; without `server-url`,
  nothing is sent. In a public repository, don't upload this file as an
  artifact: anyone who can see the workflow's runs can download it.
- `app-version` and `build-number`: override the archive's.
- `symbols-key`: defaults to `DEBRIS_SYMBOLS_KEY` in the environment.
- `path` also takes `.dSYM` bundles, one per line, with globs.

Add `continue-on-error: true` to the step if a failed upload shouldn't fail
the release.

### Xcode Cloud, fastlane and other CI

Elsewhere, build the CLI from a release tag in the same few seconds. Commit
this script, executable, as `ci/upload-symbols.sh` (say), with your server's
URL:

```sh
#!/bin/sh
# Uploads an Xcode archive's symbols to Debris:
#   ci/upload-symbols.sh path/to/MyApp.xcarchive
# Needs DEBRIS_SYMBOLS_KEY in the environment.
set -eu
debris=$(mktemp -d)
trap 'rm -rf "$debris"' EXIT
git clone --quiet --depth 1 --branch v0.3.0 https://github.com/BenjaminBriggs/Debris.git "$debris"
swift build --quiet -c release --package-path "$debris" --product debris-symbols
"$(swift build -c release --package-path "$debris" --show-bin-path)/debris-symbols" \
    "$1" --upload https://debris.example.com
```

**Xcode Cloud** runs `ci_scripts/ci_post_xcodebuild.sh` after every action.
Call the script after an archive, and add `DEBRIS_SYMBOLS_KEY` to the
workflow as a secret environment variable:

```sh
#!/bin/sh
set -eu
if [ "${CI_XCODEBUILD_ACTION:-}" = archive ] && [ -d "${CI_ARCHIVE_PATH:-}" ]; then
  "$CI_PRIMARY_REPOSITORY_PATH/ci/upload-symbols.sh" "$CI_ARCHIVE_PATH"
fi
```

**fastlane**, after `build_app` (`sh` runs in the `fastlane/` folder):

```ruby
build_app(scheme: "MyApp")
sh("../ci/upload-symbols.sh", lane_context[SharedValues::XCODEBUILD_ARCHIVE])
```

Any other CI runs the script with the archive its build wrote.

### The CLI

`debris-symbols` is a macOS command-line tool in this package: run it with
`swift run debris-symbols` in a checkout, or build it as the script above
does. It takes the archive and the server:

```sh
export DEBRIS_SYMBOLS_KEY=dbrs_…   # from your CI secret store
debris-symbols MyApp.xcarchive --upload https://debris.example.com
```

`--app-version` and `--build-number` override the archive's version and
build number. They're required when no input is an archive, such as when
passing `MyApp.xcarchive/dSYMs/*.dSYM` or an archive with no app in it.

An archive's `Products/` are never read. If you pass files yourself, pass
dSYMs, not the app's binaries: a release binary is stripped, and its map
would name every frame after an exported symbol like `main`. A stripped
input is refused with an error naming it; if a binary and its dSYM are both
passed, the dSYM is used. The key is read from `DEBRIS_SYMBOLS_KEY`
(`--api-key` is a fallback — a key on the command line shows up in `ps` on
shared runners and gets committed with build scripts). `--upload` must be
https; plain http is accepted for `localhost`, or with `--allow-insecure`.

`--output symbols.json` writes the payload instead of (or as well as)
uploading; `--exclude <name>` leaves a dSYM out; `--no-demangle` keeps
mangled names. Each architecture slice
becomes its own symbol map keyed by its Mach-O UUID, so device crashes match
the arm64 slice exactly. Large apps are uploaded in several gzip-compressed
requests of at most 8 MB of JSON each; network errors, 5xx and 429 are
retried with backoff. Re-uploading a UUID replaces its map — unless the
stored map has more symbols, in which case the server keeps it and the CLI
warns. Extraction shells out to `dwarfdump`, `otool`, `nm`, and
`swift demangle` — no dSYMs are parsed server-side.

### From an Xcode build phase

A Run Script phase on the app target can upload on every archive. List the
dSYM as an input file so the script runs after `dsymutil` (and is allowed to
read it under `ENABLE_USER_SCRIPT_SANDBOXING`):

- Input file: `$(DWARF_DSYM_FOLDER_PATH)/$(DWARF_DSYM_FILE_NAME)/Contents/Resources/DWARF/$(PRODUCT_NAME)`

```sh
if [ "$CONFIGURATION" = "Release" ]; then
  /path/to/debris-symbols \
    "$DWARF_DSYM_FOLDER_PATH/$DWARF_DSYM_FILE_NAME/Contents/Resources/DWARF/$PRODUCT_NAME" \
    --app-version "$MARKETING_VERSION" --build-number "$CURRENT_PROJECT_VERSION" \
    --upload https://debris.example.com --soft-fail
fi
```

Provide `DEBRIS_SYMBOLS_KEY` through the build environment (never in the
project file). `--soft-fail` turns every failure — a server blip, a machine
without the key — into a build warning and exit status 0, so symbol upload
can never fail a build. Without it, failures exit 1. A build phase only sees
its own target's dSYM, so prefer uploading the whole archive from CI, which
covers frameworks and extensions too.

### Symbolicate on your machine

`debris-symbols symbolicate` names a crash's frames from the build's dSYMs,
with file and line and any functions inlined into them, on your machine.
Nothing is uploaded, so it suits a team that keeps function names off the
server, and it gives file and line, which the dashboard never shows, to a
team that uploads. On the crash page, click **Download JSON**, then pass
the file and the archive of the build that crashed:

```console
$ debris-symbols symbolicate crash-4F1C….json MyApp.xcarchive
Thread 0 (attributed)
  MyApp + 0x58e0  closure #1 in closure #2 in closure #1 in ContentView.body.getter (ContentView.swift:61)
    MyApp + 0x56c4  specialized static ViewBuilder.buildBlock<each A>(_:) (<stdin>:0)
                    inlined into closure #2 in closure #1 in ContentView.body.getter (ContentView.swift:60)
      SwiftUICore + 0x126000
```

Frames match the dSYMs by binary UUID, and a frame in a binary you have no
dSYM for, such as a system framework, keeps its `binary + offset`. Keep
each release's archive, or at least its dSYMs: Xcode's Organizer keeps the
archives you make yourself, but a CI build's need storing somewhere private.
A dSYM from another build names nothing, and the command says so when a
binary in the crash was built differently. It fails if no frame matched.
`.dSYM` paths work in place of the archive, and `-` reads the JSON from
stdin, so the crash page's raw diagnostic JSON can be pasted in:
`pbpaste | debris-symbols symbolicate - MyApp.xcarchive`.

It runs Xcode's `atos -i`, looking up return addresses one byte early as
the dashboard does, so a frame names the line that made the call, not the
line after it. Code the compiler inlined is named as the function it came
from, followed by each function it was inlined into: in optimized code
that's often where the crash really is. A function inlined from a
framework that ships without source, like SwiftUI's `buildBlock` above,
has no file or line of its own, and shows `<stdin>:0`.

## Products

| Product | Use |
|---|---|
| `Debris` | The iOS/macOS/visionOS reporter (imports MetricKit). |
| `DebrisDebugUI` | `DebrisStatusView`, a SwiftUI status screen for debug menus. |
| `DebrisModels` | Platform-agnostic wire models shared with DebrisServer. |
| `debris-symbols` | macOS CLI that extracts and uploads symbol maps. |

## What gets collected

Per diagnostic: exception type/code/signal, termination reason and category
(e.g. `badAccess`, `watchdog`), the first line of the VM region description
with large addresses redacted, hang/launch durations, the typed
unsymbolicated call stack tree (frames as binary UUID + offset into
`__TEXT` — no absolute addresses — with binary names deduplicated in a
`binaryInfo` map; trimmed to 200 frames deep and 10,000 frames in all),
app version/build, OS version and platform (e.g. `iOS 27.0` — no OS build
number), hardware family (e.g. `iPhone15,3`), architecture, a TestFlight
flag, and Low Power Mode state.
Call stacks are **not symbolicated** on-device — upload symbol maps with
`debris-symbols`, or name a crash's frames on your machine with
`debris-symbols symbolicate` (see [Symbolication](#symbolication)).

Per report: the 30-day rotating install token described above (for distinct-
device counts on the dashboard), nothing else identifying.

Deliberately not collected: the behavioral and environmental metric
families (battery, location activity, cellular conditions, luminance,
storage — see [Performance metrics](#performance-metrics)), NSException
message strings (`composedMessage`/`formatString`/`arguments` can embed user
content — only the exception name and class are kept), region/locale,
pid, signpost data, reported app states, absolute memory addresses, any
permanent identifier, and any time finer than a UTC day — every date on the
wire is a UTC midnight.

## Testing

MetricKit does not produce diagnostics in the Simulator. MetricKit 27's
diagnostics are plain Codable structs, so unit tests decode JSON fixtures
shaped like real payloads and run the mapper over them (`swift test` on a
macOS 27 host, or via Xcode on an iOS 27 Simulator destination; on older
macOS hosts the mapper tests report skipped). To test end to end: run your
app on a device, crash it, relaunch — the diagnostic is delivered on the next
launch.

## Development

This repository holds the whole system:

| Path | What |
|---|---|
| `Package.swift`, `Sources/`, `Tests/` | The SDK package: the reporter, `DebrisModels`, `DebrisDebugUI` and `debris-symbols`. |
| [`Server/`](Server/README.md) | DebrisServer: the Vapor ingest API, symbolication and the dashboard. |
| [`Spec/`](Spec/README.md) | The wire contract: `openapi.yaml`, request fixtures, and the checker CI runs. |
| `docs/` | Guides beyond the DocC catalog, such as [running your own backend](docs/backend.md). |
| `upload-symbols/` | The GitHub Action that uploads an archive's symbols (see [Symbolication](#symbolication)). |
| `scripts/` | CI scripts: the end-to-end run and the fixture archive the symbols checks use. |
| `Example/` | A sample app that reports to a local server. |
| [`ROADMAP.md`](ROADMAP.md), [`CHANGELOG.md`](CHANGELOG.md) | The road to 1.0 and the release history. |

Adding Debris with SwiftPM fetches the repository but builds only the
products your app uses; the server is a separate package in `Server/` and
never becomes part of an app.

`Server/Package.swift` depends on this package by path (`..`) for
`DebrisModels`, so the server always builds the wire models from its own
commit. On Linux the manifest exposes only `DebrisModels` (and its tests) —
the reporter needs MetricKit and the symbols CLI needs Apple's developer
tools; CI builds and tests that Linux slice in the same `swift` image the
server uses. Pull requests run the SDK jobs, the server jobs or both,
depending on the paths they touch.

[CONTRIBUTING.md](CONTRIBUTING.md) covers building, testing and what a pull
request needs. Report vulnerabilities privately, as
[SECURITY.md](SECURITY.md) describes.

## License

MIT — see [LICENSE](LICENSE).

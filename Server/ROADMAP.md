# Debris roadmap

Outstanding work across both repos, from the 2026-07-14 audit plus a
five-lens candidate sweep (operator, SDK consumer, triage product, scale,
privacy) — every item below was verified against the code before it was
written down. Effort/value tags are estimates. Design invariants and the
rejected-forever list live in the SDK checkout's `../ROADMAP.md`; code
comments referencing `roadmap #N` use that file's original numbering.

## Fix first — closer to bugs than features

- **SDK reports "successful upload" after silently deleting rejected
  reports** (small · high). Any non-429 4xx (401 bad `api_key`, 404 wrong
  `endpoint_url`) is treated as `permanentlyRejected` in
  `Debris/Sources/Debris/ReportUploader.swift` (21, 88-89, 124-125 — the file
  has no logging at all) and the queued files are deleted; then
  `UploadCoordinator.drainNow()` (57-62) counts permanent rejection as
  `.allAccepted` and calls `recordSuccessfulUpload`, so `DebrisStatusView`
  shows a fresh "last successful upload" precisely when the config is broken.
  Fix: record the last upload *outcome* (status code / error category + date)
  in `StatusStore`, expose it via `DebrisStatusSnapshot` and
  `DebrisStatusView`, and log rejections through the existing
  `DebrisReporter` logger. This is the number-one silent adoption failure.

- **Wire-schema v3 migration story — decide before v3 exists**
  (medium · high). The server 422s any `schemaVersion != current`
  (`IngestController.swift:52-54`, `MetricsController.swift:54-55`, current =
  2 in `DebrisModels/CrashReport.swift:4`) and the SDK deletes on non-429
  4xx — so the day the wire bumps to v3, every fielded v2 build permanently
  discards its queued and future reports with no trace; the dashboard just
  shows traffic decay. Either accept schema N-1 at ingest (decode v2 payloads
  and upgrade internally) or, at minimum, persist a per-app schema-rejection
  counter and surface it on the dashboard so the decay is attributable.

## Trust & abuse

- **Stop the bundled ingest key from authorizing symbol uploads**
  (medium · high). The same `APIKeyAuthenticator` that gates device ingest
  also gates `POST /api/v1/symbols` with a 50 MB body cap
  (`SymbolsController.swift:23-24`), and the upsert replaces existing maps on
  conflict (144-155, keyed `(app_id, binary_uuid)` — blast radius is the
  key's own app only). Anyone extracting the key from a shipping IPA can
  silently rewrite the symbol names the team reads during triage, stamp bogus
  release dates via `ReleaseMarkers.stampFromSymbols` (160-162), or dump maps
  into storage indefinitely. Symbols come from CI/developer machines, not
  devices: move symbol upload to a separate never-shipped secret (or
  admin-scoped token). README.md:106-107 ("low-privilege ingest token")
  currently overstates the key's safety — correct it as part of this.

- **Per-app ingest quotas and throttling** (medium · high). The API key ships
  in every app bundle, so it is public; dedup is `ON CONFLICT` on the
  client-minted `client_report_id` (`IngestController.swift:121`), so fresh
  UUIDs insert rows forever, and the only limits anywhere are per-request
  (`maxReportsPerBatch=50`, `maxDiagnosticsPerReport=100`, 5 MB body in
  `configure.swift:37`). Client IPs are off the table by invariant, so the
  authenticated app ID (already attached per request by
  `APIKeyAuthenticator`) is the only viable throttle key. Design note: quota
  counters must be per-app aggregates only — never per-install — to stay
  inside the privacy invariants.

- **k-suppression floor for small distinct-user counts** (medium · high).
  `usersPerGroup` / `userCounts` / `versionAdoption`
  (`StatsQueries.swift:130-264`) return exact distinct-token counts and the
  templates render 1..k as-is (`groups.leaf:40`); group pages also break down
  `device_model`/`os_version` per signature via `countsByColumn` (287-307).
  A "1 user" group plus "iPhone15,3 / iOS 27.1 / v3.2" identifies a person to
  any dashboard viewer with out-of-band knowledge. Render counts below a
  floor as "<5" in the controller (queries unchanged), and apply the floor to
  the per-signature device/OS breakdowns too. Trade-off accepted: losing the
  "exactly 1 user" triage signal. Differential-privacy noise was considered
  and rejected — it falsifies counts developers must trust while the raw rows
  remain server-side anyway; a display floor is honest and sufficient.

- **Server-side negative-persistence conformance suite** (medium · high).
  The SDK proves "never on the wire" with negative tests; nothing proves
  "never in the database". `IngestController.insertRow` (249-289) re-encodes
  the typed structs into jsonb, so smuggled keys (latitude, userEmail) are
  silently dropped — but no test asserts it, and the only server privacy test
  is a shallow Mirror check (`IngestTests.swift:588-598`). Add tests that
  POST payloads carrying foreign keys and assert the stored
  `diagnostic_raw`/`payload` jsonb key sets are exactly the wire schema, plus
  an assertion that `insertColumns` matches the documented field inventory.
  Also fix the two inaccurate "verbatim" claims — the code is *stronger* than
  the docs say: `Debris.docc/DataInventory.md:97` and the doc comment at
  `Sources/App/Models/CrashReportModel.swift:5-6`.

- **No-IP-in-logs proof** (small · medium). The flagship claim ("client IPs
  never read, stored, or logged") is enforced only by a comment
  (`configure.swift:7-11`); nothing fails if someone adds a logging
  middleware or logs `req.remoteAddress` in an error path, and `LOG_LEVEL` is
  operator-settable to trace. Add a test that boots the app with a capturing
  `LogHandler` at trace, drives ingest/dashboard/error paths, and asserts the
  peer address never appears; plus a source scan asserting no *code*
  reference to `.remoteAddress` (the scan must skip comments — the string
  already appears in the `configure.swift:8` privacy comment itself).

- **Enforce day-coarse crash windows server-side** (small · medium).
  `metrics_reports` migrated `window_start`/`window_end` to `.date`, but
  `crash_reports` still uses `.datetime` (`CreateCrashReport.swift:22-23` vs
  `CreateMetricsReport.swift:24-25`) and `CrashReportModel` stores the
  client-supplied values as sent (88-96) — a buggy or hostile client can
  persist wall-clock-precision windows. Truncate to `startOfDay` at ingest
  (`receivedOn` already does exactly this at `CrashReportModel.swift:137`)
  and/or migrate the columns to `.date`, converting the invariant from
  client-assumed to server-enforced.

- **Ship the no-access-log reverse-proxy config** (small · medium).
  `configure.swift:9` and README.md:214-215,227 punt with "configure any
  fronting proxy accordingly", but the repo ships no proxy artifact — a
  default nginx/Caddy in front logs client IP + path + wall-clock time for
  every report, voiding the no-IP promise at the first real deployment. Add
  an example Caddyfile/nginx conf (TLS termination, access logs off for
  `/api/*` and `/dashboard`), referenced from the README Deployment section,
  optionally as a compose service.

- **Public threat-model document with claim-to-test cross-references**
  (medium · high). DataInventory covers fields and README lists privacy
  properties, but there is no adversarial analysis: what a malicious server
  operator learns (≤1 epoch of 1 install; why 6-month retention doesn't
  extend linkability), what a dashboard viewer learns (small cohorts — pairs
  with the k-floor item), what a network observer or a stolen API key gets.
  Each promise should cite the CI test that fails when it regresses; the
  pattern exists — CSP is already machine-checked
  (`DashboardTests.swift:203-206` against `DashboardAuthMiddleware.swift:78`).

- **Transparency CLI: `token-audit <uuid>`** (small · medium). The
  `AsyncCommand` infrastructure exists (`RegisterAppCommand` et al., wired in
  `configure.swift:74-77`); add a command that dumps every
  crash/metrics row for one install token, with optional `--purge`. Value is
  operator demonstrability ("here is the maximum blast radius of one token:
  one app, ≤30 days") and support workflow — note the SDK never exposes the
  token to end users, so a genuine GDPR Art. 15/17 flow would additionally
  need SDK-side token visibility (out of scope here).

## Operations

- **Publish a versioned Docker image from CI** (small · high). The
  `docker-image` CI job builds and discards (`ci.yml:76-95` — no tag, no
  push); there is no artifact to deploy or roll back to. Add GHCR login +
  push with git-sha and release tags. One decision to make: publish the
  sibling-checkout build as-is, or have the publish job pin `DebrisModels` to
  a tagged git URL per the Dockerfile header (which frames the path
  dependency as dev-only).

- **Backup/restore story, rotation aligned to retention** (small · high).
  The `postgres_data` volume (`docker-compose.yml:84-86`) is the entire
  durability story. Add a pg_dump sidecar/cron plus a README Backups section
  with a rehearsed restore path. The load-bearing privacy detail: dump
  archives are the retention leak — rotate backup files on the
  `RETENTION_MONTHS` window. Restored over-retention rows self-heal (the boot
  purge deletes them at next start); document that as expected behavior.

- **Real readiness check + retention-run visibility** (small · medium).
  `GET /api/v1/health` is a static `{status: ok}` closure
  (`IngestController.swift:20`) that never touches Postgres, so a dead DB
  pool passes load-balancer checks while every request 500s. And
  `RetentionScheduler` failures are only log lines
  (`Retention.swift:125-143`) — a purge that has failed nightly since a
  migration is a compliance incident nobody notices. Add a DB-ping readiness
  endpoint and persist the last purge outcome (day-coarse) surfaced on an
  admin page.

- **Admin audit log** (medium · medium). `groupTriage`, `createApp`,
  `rotateKey`, `setSampleRate`, `setReleaseDate`, and access-list writes
  (`DashboardController.swift:52-68`) all mutate state with no record of the
  acting user, though `req.dashboardEmail` is on every request
  (`DashboardAuthMiddleware.swift:61-63`). Add an `admin_events` table
  (actor, action, target, day-coarse date — consistent with every other
  timestamp) plus an admin-only zero-JS page. Answers "who rotated the key"
  and "who resolved this group" at month six.

- **Deploy-scale safety: migration locking + batched boot purge**
  (small · medium). `docker-entrypoint.sh` runs `migrate --yes` on every
  start and Fluent has no cross-instance lock — two replicas can race
  CREATE TABLE/INDEX; the failure is a transient exited container (restart
  usually succeeds once the winner finishes), not a persistent crash-loop,
  but it makes rolling deploys flaky. Advisory-lock the migration step.
  Separately, the boot purge is a single unbatched DELETE CTE — batch it so
  the first boot after downtime doesn't hold a long transaction.

- **Cheap scale wins, do early** (both small):
  - `metrics_reports` is missing a standalone `(received_on)` index —
    `channelSums` and the active half of `userCounts` filter on
    `received_on` alone (no `app_id`), so the fleet overview seq-scans the
    table; the composite `idx_mr_app_day (app_id, received_on)` can't serve
    them. Plain `(received_on)` — no `id` column; there is no keyset consumer
    here (don't cargo-cult `AddReceivedOnIdIndex`).
  - Retention never purges `group_states`: a state row (including free-text
    notes) outlives the last crash report with its signature, and the
    `groups()` state CTE scans all of `group_states` per request
    (`StatsQueries.swift:579-584`; orphan tolerance acknowledged at
    421-424). One `DELETE ... WHERE (app_id, signature) NOT IN (SELECT
    DISTINCT app_id, signature FROM crash_reports)` in the existing 24h loop.
    Grows at triage speed, so low urgency — but it is a retention-promise
    gap (notes are kept forever).

## Triage depth (dashboard product)

- **Text search over crashes and groups** (medium · high). There is no way
  to find a group or crash by any text (no search anywhere in
  Sources/Views). Searchable material is already stored: the
  `termination_reason` column, `diagnostic_raw->>'objcExceptionName'` /
  `nonFatalMessage`/`nonFatalKey`, and binary names in
  `call_stack_tree->'binaryInfo'`. A plain `GET ?q=` input with ILIKE +
  jsonb extraction, zero-JS. Do not search `signature` — it's a SHA-256 hex
  digest, substring search over it is meaningless.

- **App-scope the Crashes and Groups tabs** (small · high). On a multi-app
  server both tabs blend every app, and the versions table's crashes link
  (`?version=X`) matches version strings across ALL apps — two apps at
  "1.2.0" interleave. The queries already accept `appID`
  (`StatsQueries.groups`/`perGroupDailyCounts`/`usersPerGroup`); only the
  routes never read `?app=`. Include: make the `layout.leaf` app-select form
  target the current list tab instead of always `/dashboard`, and carry app
  scope through the version drill-down links. (The missing selector on
  crash/group *detail* is its own item below.)

- **Missing-symbols visibility** (medium · high). Crash detail renders an em
  dash per unresolved frame with a generic "upload symbol maps" hint —
  nothing says WHICH build lacks maps. `symbolMapSummaries` already
  aggregates per (app, version, build) but only renders on the Apps page;
  join it into `appVersions()` as a coverage column on Versions. For the
  crash-detail callout ("this build's maps missing: UUIDs …"), `Symbolicator`
  needs a small API addition — its loaded-maps dictionary is private; only
  `symbol(binaryUUID:offset:)` is public (`Symbolicator.swift:10-16,65`).

- **Group workflow: assignee + issue link, and visible notes**
  (medium · high). Triage notes render ONLY inside the resolve form's
  textarea — never on the groups list or as read-only text; "who owns this"
  and "where's the ticket" have no home. Add `assignee` (free text) and
  `issue_url` (validated https at POST) to `group_states`, render as
  column/badge on the list and plain anchor on detail (user-clicked
  navigation, not a page resource — no CSP/zero-JS conflict). Note the
  ingest regression flip (`IngestController` ~139-190) writes `group_states`
  too but only sets state/updated_on, so new columns survive it.

- **Per-app weekly digest page** (medium · medium). "What changed since last
  Monday" requires eyeballing sparklines today. A `/dashboard/digest`
  comparing last 7 days vs the prior 7: report counts, crash-free delta, new
  groups, regressed groups, top climbers via `Trend.direction`. Zero new
  collection; every query already takes a `days` parameter. Design note:
  "groups that first appeared this week" must come from the groups CTE's
  `first_seen = min(received_on)` with a cutoff — NOT `newGroupCounts`,
  which attributes first appearance to a *version*, not a time window.

- **CSV export of aggregate tables** (small · medium). No data-out path
  exists; leads transcribe HTML tables. Add `.csv` routes reusing
  `versionStats`, `StatsQueries.groups`, `crashesPerDay` verbatim (route
  surface: `DashboardController.boot`, 45-68). Exports are day-coarse
  aggregates only — no tokens, no row-level payloads; drop `sample_id` from
  the groups CSV.

- **Device-model breakdown** (small · medium). "Only crashes on iPad" is
  stored but never aggregated: `device_model` is a column shown per-row, yet
  group detail charts only by-version and by-OS
  (`DashboardController.swift:1020-1025`). `countsByColumn(column:
  "device_model", signature:)` works today — one extra chart call on group
  detail plus a device filter param on the crashes list.

- **Humanize breadcrumb offsets** (small · medium). Breadcrumbs render as
  raw `+3712.4s` from session start (`DashboardController.swift:919-924`,
  `crash-detail.leaf:51-60`) with no pacing. Format as `1h 2m 3s`, add the
  delta since the previous crumb, emphasize the last crumb before
  termination. Pure display formatting; offsets stay session-relative, so
  the wall-clock prohibition is untouched.

- **Symbolication result cache + dashboard symbol upload form** (from the
  original item 5). `Symbolicator` re-resolves frames on every crash-detail
  view (no cached symbolicated result anywhere); symbol maps arrive only via
  the `debris-symbols` CLI / API endpoint — the dashboard lists maps but has
  no upload form. If the form lands, authenticate it with the dashboard
  session, which dovetails with splitting symbol upload off the bundled
  ingest key (Trust & abuse above).

- **Crash detail: structured exception rows.** SCREENS.md promises exception
  type/code/signal, ObjC exception name/class, and hang/launch durations on
  the Details card; today they surface only via the one-line summary string
  or the collapsed raw-JSON block.

- **Group detail: sample call stack.** SCREENS.md promises a sample crash's
  call stack on the group page ("the destination of most drill-downs"); the
  sample crash is already fetched but only supplies the page title.

- **Latest-release table: render the computed columns.** `LatestReleaseRow`
  carries per-channel crash/OOM counts, but the fleet overview renders only
  App / Version / one rate / Regressed; SCREENS.md promises production
  counts with a muted +n for TestFlight.

- **Nav app selector on detail pages.** `CrashDetailContext` and
  `GroupDetailContext` omit `navApps`, so the selector disappears on those
  two screens; SCREENS.md says it rides on all screens.

## SDK adoption

- **Example app as a first-crash verification harness** (small · high). The
  Example is a Hello-World with no `DebrisConfig.plist`, no crash/hang/OOM
  triggers, no `DebrisDebugUI`, and `try? start()` swallowing config errors.
  Turn it into the pipeline-verification reference, and document Xcode's
  **Debug ▸ Simulate MetricKit Payloads** path (confirmed working with the
  new `MetricManager` streams in `docs/metrickit-27-notes.md:80-83`) — the
  minutes-not-days way to see a first crash, currently mentioned nowhere in
  README/GettingStarted.

- **User opt-out + local purge API** (medium · medium). A privacy-first SDK
  with no supported "share diagnostics" toggle: `DebrisReporter` has
  `start()` only — no stop, no enabled flag. Correct framing of the risk:
  nothing runs without `start()`, but queued reports from previous sessions
  upload on the *next* `start()`, and the install-token file persists. Add a
  persisted opt-out checked before save/upload plus a purge (pending queues,
  breadcrumbs, status, install token).

- **Define app-extension behavior** (small · medium). Nothing guards or
  documents `.appex` processes: `start()` runs fully,
  `ForegroundObserver` listens for `UIApplication.willEnterForegroundNotification`
  (never posts in extensions), and the extension's own container mints a
  second install token — one device counts twice in "users affected".
  MetricKit delivery to extension processes is untested. Detect
  `Bundle.main.bundlePath.hasSuffix(".appex")` and either no-op or document
  the supported configuration.

- **Make the visionOS claim real or remove it** (small · medium).
  GettingStarted says "on visionOS diagnostics work" and the reporter has
  `#if !os(visionOS)` metric gates, but `Package.swift` platforms omit
  visionOS and the README headline says iOS/macOS only. (Availability
  nuance: visionOS *inherits* the iOS 27 annotation — it does not fall to
  the bare `*` wildcard.) Add a `.visionOS` floor + CI build, or align the
  docs to what's tested.

- **SPM release story** (small · medium). One tag exists (v0.1.0); neither
  README nor GettingStarted has the actual add-package step (no repo URL, no
  `.package(url:from:)` snippet), and nothing states which SDK versions
  speak which wire schema. Add the install snippet, a semver commitment, and
  a CHANGELOG recording wire-schema compatibility per release — this is also
  the natural vehicle for the v3 migration story above.

## Scale — deferred until a real deployment feels it

The original item-12 discipline: these are designed now, built when a
deployment hurts. All were verified real against the query shapes.

- **Metrics histograms merge in Swift over full jsonb rows**
  (medium · high when felt). `MetricsQueries.mergedHistograms` (198-218)
  runs Fluent `.all()` over the 30-day window and merges buckets in Swift —
  ~3M rows of decoded payload per render at 100k devices. Buckets DO sum
  sanely in SQL: one aggregate per histogram family via
  `jsonb_array_elements(payload #> '{family,buckets}') GROUP BY (lower,
  upper)`; `terminationSums`/`channelSums` in the same file already do jsonb
  extraction in SQL. Retire the contrary comments at
  `MetricsQueries.swift:6-9` and `CreateMetricsReport.swift:8-13` when this
  lands.

- **Weighted-distinct token queries scan a device-month per request**
  (large · high when felt). `userCounts`, `versionAdoption`, `usersPerGroup`
  each run sum-over-`GROUP BY (x, install_token)` against raw rows; the
  fleet overview runs `userCounts` every render. Maintain an
  ingest-upserted per-epoch token summary keyed `(app_id, install_token)`
  with channel, crashed flag, `max(1/sample_rate)` weight, last-seen day
  (retention key), and per-version presence (child rows —
  `versionAdoption` needs `(version, token)` granularity).

- **`groups()` recomputes a full-table GROUP BY per request**
  (large · high when felt). No time bound; the CTE scans all of
  `crash_reports` with `array_agg(id ORDER BY received_on DESC)` per
  signature behind OFFSET pagination, and the overview runs it for a top-10.
  Materialize a `crash_groups` summary `(app_id, signature)` upserted in the
  existing ingest transaction (which already does per-signature bookkeeping
  in `flipRegressions`). Two constraints: the fleet view aggregates by
  signature ACROSS apps, so summary rows re-fold at query time; and the
  retention purge must decrement or rebuild the summary — that's the hard
  part. Overlaps with the daily-rollup item below on
  `countsByApp`/`countsByKind` ownership — decide once which table owns them.

- **Every crash row stores the call stack twice** (medium · high when felt).
  `call_stack_tree` duplicates `diagnostic_raw.callStackTree`
  (`CrashReportModel` init assigns both from the same diagnostic) — the
  dominant payload persisted twice. The detail page's raw view is already
  re-encoded (prettyPrinted/sortedKeys, `DashboardController:871-873`), not
  byte-verbatim, so dropping the duplicate and re-injecting loses nothing.
  Also: list pages load full models (both jsonb columns) for 50 rows just to
  render one-line summaries — select summary columns instead.

- **Group detail pagination** (small · medium when felt). `groupDetail` runs
  count + OFFSET page + a third full-group sort for the title sample, all on
  the signature-only index — Postgres sorts the group's whole row set per
  page, and the hot group during an incident is exactly the big one. Adopt
  `CrashCursor` keyset + a composite index; requires switching the member
  sort from `(received_on DESC, id ASC)` to `(received_on DESC, id DESC)` —
  a harmless tie-break change on day-coarse dates.

- **Daily rollup table for the overview aggregates**
  (large · medium when felt). Every fleet-overview render runs ~a dozen
  aggregate scans (`crashesPerDay`, `perAppDailyCounts`, `crashOOMCounts`,
  `channelSums`, `osVersionCounts` ×2, `countsByColumn`, `latestVersions` —
  the last an unbounded UNION over both tables). All are additive
  `sum(1/sample_rate)` / `max(received_on)` shapes → an ingest-time upsert
  keyed `(app_id, day, kind, app_version, channel, os_version, platform)`
  (platform is required — labels are platform-prefixed) reduces each to a
  scan of days×versions rows; fold metrics_reports in for `latestVersions`.
  Distinct-token stats are the one family this cannot cover (see the token
  summary above).

## Correctness

- **Fleet crash-free-users clamp** — the fleet overview sums user counts
  without the `min(crashed, active)` clamp the single-app path applies, so a
  device that crash-reports without ever sending metrics can push the fleet
  figure negative — a fabricated number where the rule demands an em dash.

## Tests & tooling

- **SDK CI has never run green** — both repos are pushed
  (`BenjaminBriggs/Debris`, `BenjaminBriggs/DebrisServer`) and server CI is
  green, but the SDK jobs need Xcode 27 and GitHub's `macos-26` images ship
  only 26.x so far. Re-run when `actions/runner-images` gains an `Xcode_27*`
  beta, or point the workflow at a self-hosted runner.

- **SDK test debt** — the entry points behind the removed MetricKit mock seam
  are untested: `capture()` (100-per-session cap, `non_fatals` gate, trimming
  caps, breadcrumb attachment), the sampling wholesale gate plus plist
  `sample_rate` parsing and the (0...1] clamp, and all of `DebrisDebugUI` /
  `statusSnapshot()`.

## Docs

- **DESIGN-PROMPT.md describes the pre-redesign visual system** — system font
  stack, blue accent, 8px radius, 960px column, "no web fonts"; the shipped
  system is three self-hosted fonts, teal accent tokens, 14px radius, 1240px.
  Re-running the prompt as written would restyle against the wrong spec.

## Considered and dropped

- **Breadcrumbs on hang reports** — `DiagnosticMapper.attach()` documents
  leaving hangs/CPU exceptions without trails as a deliberate v2 decision
  (they span sessions unpredictably); revisit only with a design that
  respects that.
- **Differential-privacy noise on small aggregates** — falsifies counts
  developers must trust while raw rows remain server-side; the k-floor
  (Trust & abuse) is the honest tool for the same gap.

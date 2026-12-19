# Changelog

Debris follows semantic versioning. From 0.3.0 one version number covers
the SDK, the server (`Server/`) and the wire schema. Because the server
rejects unknown wire
`schemaVersion`s (422) and the SDK deletes permanently rejected reports,
**deploy a DebrisServer that speaks a release's wire schema before shipping
app builds with that release** — the table below records which SDK versions
speak which schema. The dashboard's Apps page shows a per-app counter of
schema-rejected submissions, so an outdated fleet is attributable rather
than silent traffic decay.

| SDK release | Wire schema | Server requirement |
|---|---|---|
| 0.2.0 | 2 | DebrisServer speaking schema 2 |
| 0.1.0 | 1 | DebrisServer speaking schema 1 |

## Unreleased

Repository:

- DebrisServer moved into this repository, in `Server/`, with its full
  history; the DebrisServer repository is archived. The server image is
  now `ghcr.io/benjaminbriggs/debris-server` (it was
  `ghcr.io/benjaminbriggs/debrisserver`); update `docker-compose.prod.yml`
  deployments to the new name.
- `SECURITY.md` (private vulnerability reports; privacy breaks count),
  `CONTRIBUTING.md`, issue forms, a pull request template and
  `CODEOWNERS`.
- The README is now a short overview and quick start. Its symbolication
  guide moved to `docs/symbolication.md`; its other sections were merged
  into the DocC articles and `CONTRIBUTING.md`.

Wire contract (no wire change; schema 2):

- The contract is published: `Spec/openapi.yaml` (OpenAPI 3.1) and request
  fixtures in `Spec/fixtures/`, each valid one exactly what the SDK sends.
  [docs/backend.md](docs/backend.md) covers running your own backend.
- The SDK and `debris-symbols` encode JSON canonically: keys sorted,
  slashes unescaped. The bytes change, not the meaning; a backend must not
  depend on key order.
- The SDK deletes a report on a 400, 413 or 422 only when the answer
  carries DebrisServer's `{"error": true, "reason": …}` body. A proxy, CDN
  or firewall answering with one of those codes used to delete reports the
  server never saw; now they stay queued, behind the rest. **Backend
  requirement:** a backend of your own must send that body with these three
  codes. DebrisServer always has.
- The SDK trims free text (non-fatal messages, keys and context,
  breadcrumbs, Metal layer names, binary names) to Unicode scalars, not
  characters, so it stays within the schema's `maxLength` and the server's
  byte cap. Trimming characters left 500 flag emoji at 4,000 bytes, which
  the server refused.
- DebrisServer's tests post every fixture and check the manifest's answer,
  first time and on replay, and that a refused body stores no report,
  metrics or symbol row. A contract change now runs the server suite too.
- An end-to-end CI job runs the SDK's uploader and `debris-symbols` against
  a running server and Postgres (`scripts/end-to-end.sh`).

Scale (no wire change; schema 2). [docs/scale.md](docs/scale.md) covers
running Debris from one small app to millions of devices a day:

- `DEBRIS_ROLES` picks what a process serves (`ingest`, `dashboard`,
  `symbols`, `jobs`), so the dashboard can run apart from the endpoint
  devices call. Unset means everything, as before. `DASHBOARD_BASE_URL`
  gives it a hostname of its own, and `deploy/docker-compose.split.yml` and
  `deploy/Caddyfile.split` set both up.
- The dashboard reads daily summaries instead of every report, so its pages
  take as long with a million devices a day as with a hundred. The server
  adds up each day once, in the background. **Upgrading:** the first start
  adds up the days already stored, newest first, and the page footer counts
  them down; figures are too low until it finishes. The migrations only add,
  so the previous version can keep running beside this one while you roll it
  out.
- **Raw metric reports are now kept 14 days, not `RETENTION_MONTHS`**, once
  their day has been added up. The charts keep their full history. Set
  `METRICS_RAW_DAYS` before upgrading to keep them longer.
- **The backup script keeps 7 daily and 4 weekly dumps, not one a day for
  `RETENTION_MONTHS`.** It deletes the older ones the first time it runs.
  Set `BACKUP_DAILY` and `BACKUP_WEEKLY` first to keep more.
- Some figures change. The Metrics page's histograms leave out TestFlight and
  weigh sampled devices, as its other figures did. Adoption counts each
  device once, under its latest version. A group found by a search shows its
  full count. A group's page weighs its count for sampling, as the list does,
  and draws its version, OS and device charts from its newest 10,000 reports.
- A process works on at most `INGEST_MAX_IN_FLIGHT` uploads at once (default
  512) and answers the rest `503` with a random `Retry-After` of 60 to 300
  seconds. The SDK keeps the reports.
- One app's uploads no longer wait in line for its daily quota counter, which
  is now spread over 16 rows.
- Metrics can be sampled apart from crashes: `metrics_sample_rate` in the
  plist (set on Dashboard ▸ Apps), or `INGEST_METRICS_SAMPLE_RATE` on the
  server, which works without an app release. Crash-free users weighs the two
  separately.
- `STACKS_PER_GROUP_PER_DAY` stores only the first so many call stacks for
  each group, version and day. Off by default.
- The SDK holds daily metrics for a random time up to `metrics_upload_spread`
  seconds (default 300), so a push notification doesn't bring a whole fleet's
  at once. Crashes still go straight away. Set it to 0 for the old behaviour.
- A dashboard query is stopped after 30 seconds, and dashboard pages have
  database connections of their own, so they can't use up the ones uploads
  need.
- `docker-compose.prod.yml` takes a managed database through `DATABASE_URL`,
  `DATABASE_CA_FILE` and `DATABASE_ALLOW_PLAINTEXT`, and passes
  `INGEST_DAILY_BYTE_LIMIT` and the settings above.
- [docs/schema.md](docs/schema.md) describes the tables for anyone reading
  them directly.
- `scripts/load` seeds a synthetic fleet, sends uploads and times pages.

Deployment (no wire change; schema 2).
[docs/deploy.md](docs/deploy.md) takes one new server to a working dashboard:

- `Server/deploy/cloud-init.yaml` and `setup-host.sh` prepare an Ubuntu
  server (24.04 LTS or later). They install Docker and Caddy, turn on a
  firewall with its log off, turn off SSH passwords, and turn on automatic
  security updates. They also write a starter `.env` with its secrets
  generated.
- `deploy/docker-compose.dex.yml` signs the team in with GitHub accounts,
  through Dex. The Caddy and nginx configs serve it at `/dex`.
- `deploy/docker-compose.offsite.yml` encrypts every dump and copies it to
  S3-compatible storage. The copies are thinned on the dumps' schedule, over
  the dumps and the copies together, and never replaced, so a rebuilt or
  rolled-back server keeps the newer copies.
- `prod.env.example` sets `COMPOSE_FILE`, so `docker compose` in `Server/`
  needs no `-f`, and lists the new settings.

Server (no wire change; schema 2):

- Crash-free percentages no longer trap at the count cap and the 0.001
  sample rate.
- `deploy/nginx.conf` no longer limits requests from private addresses.
  Behind a load balancer every phone shares one, so the limit of 10 a
  second applied to the whole fleet. `deploy/Caddyfile.split` lets the app
  answer for a body over its 5 MB limit.
- Ingest answers 422, not 500, for U+0000, control characters in identity
  fields and Postgres data errors, so one bad report can't stall a device's
  queue. Wire string caps count UTF-8 bytes as well as characters.
- A symbols upload with U+0000 in a string answers 422, not a 500 that
  `debris-symbols` retried.
- CSV exports quote CRLF and double a quote that carries a combining mark.
- Every sign-in starts a fresh session; logout ends the identity
  provider's session where it supports that.
- Production hardening applies to every environment but `development`
  and `testing`, and a remote database without `sslmode=require` refuses
  to boot. 5xx logs carry only a Postgres error's SQLSTATE.
- The k-floor counts raw install tokens, not sample-weighted estimates.
- Triage saves only the fields a form submits, and keeps details through
  Ignore and Reopen.

Dashboard:

- A new look. The wordmark is Micro 5 pixel capitals, and the favicon is
  its slipped D. Headings are Archivo, text is Geist and Geist Mono, and the
  nav is a night bar. Micro 5 also sets the headline figures. The bundled
  fonts change: Archivo, Geist, Geist Mono and Micro 5 replace Bricolage
  Grotesque, Hanken Grotesk and JetBrains Mono.
- Charts are drawn in square pixels: the daily debris field, waffles in
  place of donuts, and sparklines in solid pixels.
- Less prose: short subtitles, captions only where they add something, and
  each page's reference text in a closed "Notes" section.
- A light/dark toggle in the nav, remembered in a `debris_theme` cookie.
  Without a choice the dashboard follows the system.
- The More menu opens on-screen on phones and tablets, and the nav wraps
  instead of overlapping when it doesn't fit.

Symbols from CI (no wire change):

- `debris-symbols` takes an `.xcarchive`: it uploads every dSYM in the
  archive under the app version and build number in its `Info.plist`.
  `--app-version` and `--build-number` now override those, and are
  required only when no input is an archive.
- `--exclude <name>` leaves a dSYM out (`Kit`, `Kit.framework` or
  `Kit.framework.dSYM`); a name that matches nothing is a warning.
- A dSYM whose binary has only exported functions, such as a vendor's
  small C framework, is uploaded rather than refused as stripped, so one
  can't fail an archive's whole upload. Stripped binaries outside a dSYM
  are still refused.
- A GitHub Action, `BenjaminBriggs/Debris/upload-symbols`, builds the CLI
  from its own tag and uploads an archive's symbols in one step. README ▸
  Symbolication adds recipes for Xcode Cloud and fastlane, and says
  exactly what leaves the machine: function names and offsets, the
  version and build, never the dSYMs.
- CI runs the action on a fixture archive, and the end-to-end job uploads
  that archive to a running server.

Symbolicate on your machine (no wire change):

- `debris-symbols symbolicate <crash.json> <MyApp.xcarchive>` names a
  crash's frames from the build's dSYMs with `atos -i`, with file and line
  and each function inlined into them, and uploads nothing, so a team can
  read stacks without sending symbols.
  It looks up return addresses one byte early, as the dashboard does,
  warns when the crash's binary is from another build, and fails when no
  frame matched. It also takes `.dSYM`s, and `-` reads stdin.
- The crash page links **Download JSON**
  (`/dashboard/crashes/<id>/diagnostic.json`), the diagnostic the page
  already shows as raw JSON, with the command to run. It is behind the
  dashboard sign-in and carries no install token.
- CI symbolicates a crash in the fixture archive with the CLI. The crash
  is an `abort()` in an inlined function, whose return address names
  another line unless it is looked up one byte back, so CI fails if either
  the inlined function or the one-byte lookup goes missing.

Upload queue (no wire change; schema 2):

- A drain sends one install-token epoch. After a rotation the newer epoch
  waits for the next drain, so an old token and its successor never upload
  back to back from one address.
- A report saved while a drain runs goes out in that drain, instead of
  waiting a whole upload interval (a day by default).
- Transient failures back off: automatic drains wait for the server's
  `Retry-After` (capped at a day; one over 30 s ends the drain instead of
  being retried in-request) or a backoff doubling from one minute. The
  wait persists across launches.
- Every data directory (`pending`, `metrics-pending`, `status`,
  `breadcrumbs`) is excluded from backup at start, whoever created it.
  `status/` could be created without the flag, which let a restore copy
  the install token to a second device.

## 0.2.0 — 2026-10-17

Wire schema **2**: typed call-stack tree with deduplicated `binaryInfo`,
environment fields (platform, TestFlight flag, low-power mode), breadcrumbs,
non-fatal events with keys and context, install token + sampling rate.

Each thread's frames travel as a flat pre-order list with a `depth` per
frame, not nested `subFrames` objects — nesting failed to encode past ~250
frames and silently dropped deep crashes. Frames carry no absolute
`address` (only binary UUID + offset into __TEXT). Trees are trimmed to the
shared `CallStackTree.Limits` before queueing, and the server rejects trees
over them.

- Install-cohort sampling (`sample_rate`) and non-fatal `capture(_:key:context:)`.
- 30-day rotating install token for distinct-device counts; rotation is
  client-enforced.
- Upload outcome recorded in status: a rejected upload is never shown as a
  successful one, and rejections are logged.
- User opt-out (`setCollectionEnabled(_:)`) and local purge
  (`purgeLocalData()`).
- `start()` is a deliberate no-op in app extensions.
- visionOS 27 support (diagnostics; daily metrics are unavailable there).
- macOS: Debris's files move from `Application Support/Debris/` to
  `Application Support/Debris/<bundle identifier>/`, so non-sandboxed apps
  no longer share one token, opt-out, and queue. One-time reset on
  upgrade: a Mac app's previously queued reports, upload status, and install
  token are left behind in the old location (a fresh token is minted), and
  a user's opt-out must be set again. Delete the old `Debris/` files if
  desired; nothing reads them.
- `debris-symbols` uploads authenticate with the server's symbols key
  (`dbrs_…`), not the bundled ingest key.

Upload and storage:

- Uploads use a session with no cookie jar, cache, or credential store,
  refuse every redirect, and send a fixed `User-Agent: Debris/0.2.0` and
  `Accept-Language: en`.
- A report is deleted only on the server's `{accepted, duplicates}`
  acknowledgement. 413 halves the batch; 400/422 bisect it so only the
  unacceptable report is deleted; 408/429/5xx (and a 2xx without the
  acknowledgement) are transient; 3xx/401/403/other 4xx keep the reports
  queued and record a rejection. **Server requirement:** ingest 2xx
  responses must carry the `{accepted, duplicates}` JSON body.
- Batches are capped at 4 MB as well as 50 reports and never mix install
  tokens (separate requests and connections per token). Opt-out is
  re-checked before every request.
- Queues are capped by bytes (20 MB diagnostics, 2 MB metrics) as well as
  count. Unreadable queue and token files (before the first unlock) are
  left alone instead of deleted or re-minted. A clock that ran ahead no
  longer pins the token or the upload throttle.
- `purgeLocalData()` also drops the in-memory breadcrumb trail and never
  removes the opt-out marker. `setCollectionEnabled(_:)` returns whether
  the choice was persisted; failed saves are logged and shown in
  `DebrisStatusSnapshot.lastSaveFailure` and `DebrisStatusView`.

Collection:

- Every wire date is a UTC midnight (non-fatal days, and MetricKit windows,
  which are truncated).
- `virtualMemoryRegionInfo` keeps only its summary line, with large
  addresses redacted.
- Non-fatals carry the TestFlight flag from the latest MetricKit delivery,
  and report platform macOS and the Mac model under Mac Catalyst.
- `sampleRate` is clamped into 0.001...1 whenever it is set; the server
  rejects rates outside that range.
- `endpoint_url` must be https (http only for localhost):
  `DebrisError.insecureEndpoint`.

`debris-symbols`:

- Rejects stripped binaries, prefers a dSYM over a binary with the same
  UUID, and sends each map's `textSectionEnd`.
- Splits uploads into gzip-compressed requests of at most 64 maps and
  8 MB of JSON, retries transient failures, and truncates over-long names.
- Reads the key from `DEBRIS_SYMBOLS_KEY`; `--upload` must be https unless
  `--allow-insecure`; `--soft-fail` for build phases. **Server
  requirement:** accept `Content-Encoding: gzip` on `/api/v1/symbols`, the
  optional per-map `textSectionEnd`, and respond `{accepted, updated, kept}`
  (`kept` optional).

Before 1.0, public enums (`DebrisError`, `DebrisUploadOutcome.Category`,
`DiagnosticKind`) may gain cases in a minor release; don't rely on
exhaustive switches over them without a `default`.

## 0.1.0

Wire schema **1**: initial MetricKit collection (crashes, hangs, memory
exceptions), raw MetricKit call-stack payloads, disk queue, throttled
uploader.

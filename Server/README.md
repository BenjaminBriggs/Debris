# DebrisServer

Vapor 4 + Leaf & Fluent (PostgreSQL) server for [Debris](https://github.com/BenjaminBriggs/Debris) crash reports: an ingest
API, and a self-contained web dashboard (server-rendered SVG charts, no external assets) for browsing crashes, hangs, memory exceptions (OOM terminations), and crash groups.

The SDK's DocC catalog documents the whole system: [How Debris
Works](https://github.com/BenjaminBriggs/Debris/blob/main/Sources/Debris/Debris.docc/HowDebrisWorks.md) walks the
pipeline from device to dashboard, and the [Data
Inventory](https://github.com/BenjaminBriggs/Debris/blob/main/Sources/Debris/Debris.docc/DataInventory.md) lists every
field clients send, why, and what is never collected. This repo's
[SCREENS.md](SCREENS.md) documents every dashboard screen and the
app-first navigation model; [THREAT-MODEL.md](THREAT-MODEL.md) is the
adversarial analysis with claim-to-test cross-references.

## Development

The repos must be checked out as siblings — `Package.swift` depends on
`../Debris` for the shared `DebrisModels` wire contract.

```sh
docker compose up -d          # app :8080, postgres :5433, dex :5557, pgadmin :5051
open http://localhost:8080    # dashboard — sign in via dex (admin@debris.dev / password)
```

The compose app container is for full-environment parity. The fast inner loop
is native, against the compose postgres (and dex for sign-in):

```sh
docker compose up -d postgres dex
swift run App migrate --yes
cp .env.example .env          # OIDC_* for the dashboard
swift run App serve
swift test                    # uses the debris_test database
```

Host ports 5433/5051/5557 leave the defaults (5432/5050/5556) free for a
Postgres, pgAdmin or Dex already running on your machine.

Every day-coarse date (`received_on`, quota days, …) is a UTC calendar day,
whatever the host's time zone (`UTCDay`); the suite asserts stored dates
equal Postgres's `CURRENT_DATE` and is worth running once under a non-UTC
`TZ` after touching date code (`TZ=Asia/Tokyo swift test`).

### Schema migrations

Every migration runs inside one transaction (Postgres DDL is
transactional), so a failure leaves the schema exactly as it was rather than
half-applied with no migration-log row. Two early migrations are
**pre-release only** and safe because no deployed data predates them:
`AddWireV2` deletes all `crash_reports` rows (v1 payloads can't decode under
v2), and `DayCoarseCrashWindows` rewrites `crash_reports` under an `ACCESS
EXCLUSIVE` lock. Neither should ever run against a populated production
table; a fresh deployment runs them on empty tables.

**Pre-release development databases must be reset.** The wire's call-stack
frames changed to a flat per-thread list (`depth` per frame) before release,
and rows stored in the earlier nested shape no longer decode:
`docker compose down -v` (or drop `debris`/`debris_test`), then migrate and
`seed-demo` again. List pages degrade gracefully on such rows (summary
columns only), but crash detail can't render them.

### Demo data

To explore the dashboard without a live SDK, populate it with realistic fake
data (three apps, ~30 days of crashes/hangs/OOMs across versions and channels,
per-device metric reports, triaged groups, release dates):

```sh
swift run App seed-demo           # seeds when the DB has no apps
swift run App seed-demo --force   # seed even if apps already exist
```

Or seed automatically on boot by setting `DEMO_SEED=true` (env var / compose):
it runs once when the database is empty and is otherwise a no-op. Never runs
unless asked for. The data is written through the same model mappers ingest
uses, so it behaves exactly like real reports.

CI (`.github/workflows/ci.yml`) runs the test suite on Linux against a
postgres service container and builds the Docker image with the
parent-directory context; both jobs check out this repo and the sibling
[Debris](https://github.com/BenjaminBriggs/Debris) repo side by side so the path dependency resolves.
Pushes to main publish the image to GHCR as
`ghcr.io/benjaminbriggs/debrisserver` tagged `sha-<short sha>` and
`latest`; `v*` tags publish semver tags — so there is always an artifact to
deploy or roll back to. Each image records the exact sibling SDK commit in
its `io.debris.sdk-commit` OCI label.

## Dashboard authentication

The dashboard authenticates via OpenID Connect (authorization-code flow with
PKCE) — the same code path in dev and production, no password and no dev bypass.
Configure three environment variables; if any is missing the dashboard fails
closed (sign-in returns 503):

| | |
|---|---|
| `OIDC_ISSUER` | Provider issuer URL (discovery is fetched from `<issuer>/.well-known/openid-configuration`). |
| `OIDC_CLIENT_ID` / `OIDC_CLIENT_SECRET` | Confidential client credentials. |

Sign-in requires a verified email (when the provider asserts `email_verified`);
authorization comes from the DB-backed access list, managed on Dashboard ▸
Access. Entries are full addresses or whole domains written as `@domain.com`
(a full-address entry wins over its domain entry), each with a role: admins
additionally manage the access list, app registration, and key rotation;
members get everything else, including triage. Changes apply immediately —
removing an entry ends that user's session on their next request, and the
last admin entry cannot be removed. On a fresh install (empty list), the
first signed-in identity claims admin. `DASHBOARD_ALLOWED_EMAILS` is only
read once, by the migration that creates the table: existing entries are
seeded as admins, and the variable is ignored afterwards. The client's
redirect URI is `<PUBLIC_BASE_URL>/dashboard/auth/callback` — register it
with the provider.

Dashboard sessions are stored in Postgres (the `_fluent_sessions` table,
created by the migrations), so restarts and deploys keep users signed in and
multiple instances behind one database share sessions.

Local dev uses the bundled `dex` service (see `dex/config.yaml`): log in as
`admin@debris.dev` / `password`. Note: `*.localhost` resolves to 127.0.0.1 in
browsers, but not always in `curl` — pass `--resolve auth.localhost:5557:127.0.0.1`
when scripting against dev dex.

## Registering an app

Open Dashboard ▸ Apps and use the **Register an app** form (name + bundle
ID; bundle IDs must be unique). The response shows the API key and its
generated `DebrisConfig.plist` (endpoint URL from `PUBLIC_BASE_URL`, the API
key, and the collected kinds) **once** — keys are stored as SHA-256 digests,
so neither can be retrieved later. Download the plist then and bundle it with
the iOS app; if the key is lost, rotate. **Rotate key** on the apps page
replaces the API key in one click — the old key stops working immediately,
and the new key and plist are again shown once. Use it to invalidate a leaked
key. The ingest key (`dbr_…`) can only submit reports for its own bundle ID —
it ships in the app bundle and is therefore public. Symbol upload is *not*
among its privileges: `POST /api/v1/symbols` requires the separate **symbols
key** (`dbrs_…`), issued at registration and rotatable independently, which
lives on CI / developer machines and must never be bundled. A key extracted
from a shipping IPA can send junk reports for its own app, nothing more — it
cannot rewrite the symbol names the team reads during triage or stamp release
dates.

Scripted setups can use the CLI, which shares the same code path and prints
the keys and plist to stdout:

```sh
swift run App register-app --name Demo --bundle-id com.example.demo
swift run App rotate-key --bundle-id com.example.demo
swift run App rotate-symbols-key --bundle-id com.example.demo
```

For transparency demonstrations and support, `swift run App token-audit
<uuid> [--purge]` lists (and optionally deletes) every row one install token
maps to — one app, at most ~30 days of day-coarse rows, because rotation is
client-enforced. (The SDK never shows end users their token, so a full data
subject request flow would also need SDK-side token visibility.)

## Group triage

Crash groups can be triaged from the dashboard's group detail page: **Resolve**
(optionally recording the app version the fix shipped in, plus free-form
notes), **Ignore**, or **Reopen**. State is an overlay on the derived groups —
reopening simply deletes it. The group list defaults to showing open and
regressed groups; a filter switches to all/open/regressed/resolved/ignored.

A group is a signature **within one app**: triage names its app and touches
only that app's `group_states` row, and the list reads each app's own state.
The same signature in two apps (shared code, or a non-fatal key another
app's public ingest key can mint) is two independent groups — one app's
reports can never regress or reopen another's
(`CrossAppTriageTests`). A deep link to a signature shared by several apps
without `?app=` shows a read-only combined view.

Regression detection runs at ingest, inside the insert transaction: when a
report arrives for a resolved group with an app version strictly newer
(dotted-numeric compare) than the recorded fixed-in version, the group flips
to **regressed** and reappears in the default list. Resolving without a
version means resolved for good — no later version reopens it. Triage state
(`group_states`) stores only the app, signature, state, optional version,
notes, assignee, issue link, and a day-coarse `updated_on`; each change and
its audit row commit together.

## Version health

Each app has a Versions page (Dashboard ▸ Versions, or the Versions link on
the Apps page) aggregating reports per `(app version, build number)`: crash
counts, OOM counts (memory exceptions, always separate from crashes), hang
counts, distinct crash groups, groups that first appeared in that
version, and day-coarse first/last received dates. Versions order by
dotted-numeric comparison, not text (10.0 above 9.9; a hyphenated
pre-release such as `2.0-beta` before `2.0`), and a group first seen in two
versions on the same day counts as new in the lower one. Version rows link
to the crashes list pre-filtered by that version. Crash-free rate lives on the
Metrics page — Apple's own daily termination aggregates supply the
denominator, so no launch ping is needed.

## Metrics

`POST /api/v1/metrics` ingests the SDK's daily performance/stability metric
reports (`MetricsSubmission`, wire schema v2): hang/launch/resume histograms,
hitch ratios, foreground/background termination counts, and the opt-in
CPU/GPU/memory tier. One row per report per day per device, stored as a
single jsonb payload (`metrics_reports`), deduplicated on the
client-generated `reportID` exactly like crash reports, and purged on the
same `RETENTION_MONTHS` schedule. The metric environment is optional in
MetricKit, so a report without a bundle ID is accepted and attributed to the
API key's app.

Each app's Metrics page (Dashboard ▸ Apps ▸ Metrics) shows the last 30 days,
optionally filtered by version: a production crash-free session rate
headline (TestFlight reports are their own channel, exactly as on the
overview and digest) computed from foreground termination counts — every
foreground exit is a session;
bad-access, abnormal, illegal-instruction, and watchdog exits are crashes;
memory-limit (OOM) exits count as sessions but not crashes and get their own
tile — merged SVG histograms for hang time / resume time /
time to first draw / optimized first draw / extended launch, and termination
counts by cause split foreground/background. Histogram buckets are merged in
Swift after fetching the window's payloads; termination counts sum SQL-side
with jsonb extraction, with sessions and crashes weighted and rounded the
same way the overview's sums are, so the two pages can't disagree. Every
crash-free rate on the dashboard is truncated, not rounded, to two decimals:
`100.00%` means no crashes at all.

Crash-free *users* (single-app overview) counts distinct production install
tokens: the denominator is the union of devices seen in metric reports and
devices that crashed (a device that crashed without ever sending metrics
still used the app); apps with no metrics-carrying device show an em dash.

Privacy holds structurally: the wire types have no fields for location,
cellular, luminance, file sizes, network transfer, signposts, or
StateReporting, and the day-coarse `received_on`/window dates carry no
wall-clock time.

## API

| | | |
|---|---|---|
| `POST /api/v1/reports` | `X-API-Key` | `CrashReportSubmission` JSON, wire `schemaVersion` 2 (v1 is rejected with `422`). `202 {accepted, duplicates}`; retried batches are idempotent (`reportID` dedup, per app). `400` undecodable (including a call stack deeper than `CallStackTree.Limits.maxDepth`), `401` bad key, `403` bundle mismatch, `413` >5 MB, `422` invalid — including a tree over the shared `CallStackTree.Limits` (threads/frames/binaries), an over-long version/OS/device/exception string (`WireLimits`), or a `sampleRate` outside `SampleRateLimits.range` (0.001…1) — `429` daily quota (below). |
| `POST /api/v1/metrics` | `X-API-Key` | `MetricsSubmission` JSON, wire `schemaVersion` 2. `202 {accepted, duplicates}`; idempotent (`reportID` dedup, per app). `400` undecodable, `401` bad key, `403` bundle mismatch (nil bundle ID allowed), `413` >5 MB, `422` unsupported version / empty batch / >50 reports / >100 histogram buckets / >16 metalFrameRate entries / >128-char layer names / over-long environment strings / `sampleRate` outside 0.001…1, `429` daily quota (below). |
| `POST /api/v1/symbols` | `X-API-Key` (symbols key `dbrs_…`, not the ingest key) | Symbol-map upload (see below). `200 {accepted, updated, kept}`; idempotent upsert per binary UUID. `400` undecodable, `401` bad/ingest key, `413` >50 MB, `422` invalid, `503` + `Retry-After` while another upload is decoding and the queue is full. |
| `GET /api/v1/health` | — | Liveness (static). |
| `GET /api/v1/ready` | — | Readiness: pings Postgres; `503` when the pool can't serve. Point load-balancer checks here. |

Both report endpoints share a per-app daily ingest budget in rows
(`INGEST_DAILY_ROW_LIMIT`, default 250,000) **and stored bytes**
(`INGEST_DAILY_BYTE_LIMIT`, default 1 GiB — the diagnostic and breadcrumb
JSON, or the metrics payload): the bundled key is public and dedup is keyed
on client-minted IDs, so without a quota a hostile client could grow the
tables without bound, and a row cap alone still let it store a day of rows
at the 5 MB body limit each. Only newly accepted rows are charged —
idempotent retries stay free. A batch that can't fit is refused before
anything is inserted (a precheck against the day's committed usage), and the
charge settles as the insert transaction's last statement, so concurrent
batches can't overshoot and the per-app quota row is locked only for the
commit. Over budget answers `429` + `Retry-After` (until UTC midnight),
which the SDK treats as transient: nothing is lost, reports arrive after the
reset. The counter is keyed `(app, day)` only — never per-install.
Request-flood control (as opposed to stored growth) belongs to the fronting
proxy. Weighted counts (1/`sample_rate`) are bigint throughout, and a CHECK
constraint holds every stored rate inside 0.001…1.

`delete-app --bundle-id <id>` (dry run; add `--yes` to delete) erases one app
and every row stored for it in one transaction — every app-owned table
cascades from `apps`.

## Symbolication

Crash frames arrive as `offsetIntoTextSegment` plus a binary UUID; binary
names are resolved through the tree's deduplicated `binaryInfo` map (wire
schema v2). The dashboard symbolicates frames lazily at render time from
per-binary symbol maps, uploaded from the developer's Mac with the `debris-symbols` CLI
in the [Debris](https://github.com/BenjaminBriggs/Debris) package (no dSYMs or Mach-O parsing server-side):

```sh
debris-symbols MyApp.app.dSYM --app-version 1.2.0 --build-number 42 \
    --upload https://debris.example.com --api-key dbrs_...
```

Uploads authenticate with the app's **symbols key** (`dbrs_…`, shown once at
registration or via **Rotate symbols key**) — the bundled ingest key is
deliberately not accepted here.

The upload contract (`schemaVersion` 1) is plain JSON: `appVersion`,
`buildNumber`, and `symbolMaps` — each with a `binaryUUID`, a `binaryName`,
`symbols` as two-element `[offsetIntoTextSegment, symbolName]` arrays
strictly ascending by offset, and an optional `textSectionEnd` (the end of
`__TEXT,__text`, same basis as the offsets; offsets at or past it resolve to
nothing instead of to the last symbol). Offsets are exact integers
end-to-end (jsonb numerics are arbitrary-precision, so offsets above 2^53
survive). Caps: 64 maps per upload, 500k symbols per map, 50 MB body;
symbol names longer than 4096 characters are truncated rather than failing
the upload. A client may split one build's maps across several requests.

Re-uploading a binary UUID replaces its stored map **only when the new map
has at least as many symbols** — a stripped binary's sparse map can't
displace a dSYM's (or let a leaked symbols key degrade every frame to
`main`); each response reports `accepted` (new), `updated` (replaced) and
`kept` (not replaced), and API replacements are written to the audit
trail. One upload is decoded at a time per process; further uploads queue,
and past 8 queued the server answers `503` + `Retry-After`. Uploaded maps
are listed per app on Dashboard ▸ Apps.

At render time, decoded maps live in a per-process, byte-bounded LRU keyed
by (app, binary UUID): one decode is shared by every crash that references
the binary, concurrent requests share one load, and an upload invalidates
only the UUIDs it wrote. A crash page loads at most 16 maps (the attributed
thread's binaries first). Frames holding return addresses — every frame but
each root, and every frame of a non-fatal — are looked up one byte earlier,
so a call that ends its function (to `abort`, a Swift trap, …) names the
calling function rather than the next one; the displayed offset is always
the raw one. The "missing symbols" callout names only binaries whose name
this app has uploaded maps for (another build's UUID), not every system
framework in the stack.

Frames without a matching map render exactly as before (binary + offset, UUID
on hover for offline `atos`). Symbol maps contain only build artifacts —
binary UUIDs, offsets, symbol names — nothing user-identifying, and the
stored `created_on` is day-coarse.

## Privacy properties

The adversarial reading of these properties — what a malicious operator, a
dashboard viewer, a network observer, or a stolen key actually gets, with
the test that fails when each promise regresses — is
[THREAT-MODEL.md](THREAT-MODEL.md).

- No permanent identifiers anywhere in the schema. The only identifier is the
  SDK's **30-day rotating install token** (random, app-scoped, destroyed on
  rotation), which powers distinct-device counts: reports more than a month
  apart are unlinkable, and the cap is enforced client-side — nothing this
  server stores can extend it.
- Client IPs are never read (`remoteAddress` is unused), stored, or logged;
  there is no access-log middleware, and tests fail if one appears
  (`NoIPLoggingTests`). The fronting proxy must uphold this too — use the
  shipped no-access-log configs in [`deploy/`](deploy/) (Caddy and nginx).
- `received_on` is a DATE, not a timestamp; diagnostic windows are day-coarse.
- The dashboard makes zero external requests (vendored CSS, inline SVG, system
  fonts) and sends `default-src 'self'` CSP.
- Retention is automatic and cannot be disabled: on boot and every 24h the
  server deletes reports older than `RETENTION_MONTHS` months (1 month =
  30 days; default 6, clamped to 1–24 — unparseable values fall back to the
  default with a warning). `swift run App purge --older-than-days N` still
  works for one-off runs with an explicit day cutoff.

## Backups

The `postgres_data` volume is the entire durability story, so the compose
stack includes a `backup` sidecar: one `pg_dump -Fc` per day into the
`backup_data` volume (see [`deploy/backup.sh`](deploy/backup.sh)).

**Rotation is load-bearing for privacy, not just disk space.** Dump
archives are the retention leak: the app deletes reports after
`RETENTION_MONTHS`, but a dump taken before the purge still holds them.
Backup files therefore age out on the same window (set the sidecar's
`RETENTION_MONTHS` to match the app's), so nothing outlives the promise by
more than one window.

Restore path — rehearse it before you need it:

```sh
docker compose exec backup sh -c 'ls -lh /backups'   # pick a dump
docker compose stop app
docker compose exec backup pg_restore -h postgres -U admin -d debris \
    --clean --if-exists /backups/debris-2026-07-15.dump
docker compose start app
```

Restored rows that are already past the retention window self-heal: the
boot purge deletes them at the next start. That is expected behavior, not
data loss — the restore brings back the window, not the leak.

## Deployment

Serve behind TLS — and behind a proxy that keeps the no-IP promise: a
default nginx (or any proxy with access logs on) records client IP + path +
wall-clock time for every report, voiding the privacy properties above at
the first real deployment. Start from the shipped configs in
[`deploy/`](deploy/): `Caddyfile` (no access logs unless you add a `log`
directive — don't) or `nginx.conf` (`access_log off`, error log at `crit`).
Neither forwards `X-Forwarded-For`/`X-Real-IP` — the app never reads client
addresses, so strip rather than trust-and-ignore.

Set `DATABASE_URL`, `PUBLIC_BASE_URL` (public HTTPS origin,
baked into generated plists), the `OIDC_*` auth variables (see above; seed
the access list via `DASHBOARD_ALLOWED_EMAILS` before the first migration),
and optionally `LOG_LEVEL`, `INGEST_DAILY_ROW_LIMIT`, and `RETENTION_MONTHS`
(months of crash and metric reports to keep, 1 month = 30 days; default 6,
clamped to 1–24 — scheduled purges always run).
The Docker entrypoint applies migrations, then starts the server. For image
builds outside this checkout, pin `DebrisModels` to a tagged git URL instead of
the path dependency and drop the parent-directory build context.

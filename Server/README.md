# DebrisServer

Vapor 4 + Leaf & Fluent (PostgreSQL) server for [Debris](../README.md) crash reports: an ingest
API, and a self-contained web dashboard (server-rendered SVG charts, no external assets) for browsing crashes, hangs, memory exceptions (OOM terminations), and crash groups.

The SDK's DocC catalog documents the whole system: [How Debris
Works](../Sources/Debris/Debris.docc/HowDebrisWorks.md) walks the
pipeline from device to dashboard, and the [Data
Inventory](../Sources/Debris/Debris.docc/DataInventory.md) lists every
field clients send, why, and what is never collected. In this folder,
[SCREENS.md](SCREENS.md) documents every dashboard screen and the
app-first navigation model; [THREAT-MODEL.md](THREAT-MODEL.md) is the
adversarial analysis with claim-to-test cross-references.
[Running Debris at any size](../docs/scale.md) says what to run and which
settings to change from one hobby app to millions of devices a day, and
[the database schema](../docs/schema.md) what each table holds.

## Development

The server is the `Server/` folder of the Debris repository, and the
commands below run from it. `Package.swift` depends on the SDK package at
the repository root (`..`) for the shared `DebrisModels` wire contract, so
the server and the SDK always build from the same commit.

`docker-compose.yml` is the development stack only — production is
`docker-compose.prod.yml` (see Deployment).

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

CI (the repository's `.github/workflows/ci.yml`) runs the server suite on
Linux against a postgres service container — twice, the second time under
`TZ=America/Los_Angeles` so day bucketing can't depend on the host's zone —
and only then builds the Docker image from the repository root. Pull
requests run the server jobs only when they touch `Server/`, the root
`Package.swift`, `DebrisModels` or CI itself. Actions are pinned to commit
SHAs and base images to digests, with Dependabot proposing updates.
Pushes to main publish the image to GHCR as
`ghcr.io/benjaminbriggs/debris-server` tagged `sha-<short sha>` and
`latest`; `v*` tags publish the version tag — so there is always an
artifact to deploy or roll back to. The image's
`org.opencontainers.image.revision` label is the commit it was built
from.

## Dashboard authentication

The dashboard authenticates via OpenID Connect (authorization-code flow with
PKCE) — the same code path in dev and production, no password and no dev bypass.
Configure three environment variables; if any is missing the dashboard fails
closed (sign-in returns 503):

| | |
|---|---|
| `OIDC_ISSUER` | Provider issuer URL (discovery is fetched from `<issuer>/.well-known/openid-configuration`). |
| `OIDC_CLIENT_ID` / `OIDC_CLIENT_SECRET` | Confidential client credentials. |

The id_token is accepted unsigned because it arrives directly from the token
endpoint over TLS, so the server checks that TLS is real: in production the
issuer and every discovered endpoint must be `https`, and the discovery
document's `issuer` must equal `OIDC_ISSUER` (discovery is re-fetched hourly).
A token issued to several audiences must name this client in `azp`. An
explicit `email_verified: false` is always refused, and while the access list
holds any `@domain` entry the claim must be present and true — otherwise, on
an IdP that lets users pick their own address, anyone could match the domain.
IdP error text is never echoed on the sign-in page.

Authorization comes from the DB-backed access list, managed on Dashboard ▸
Access. Entries are full addresses or whole domains written as `@domain.com`
(a full-address entry wins over its domain entry), each with a role: admins
additionally manage the access list, app registration, and key rotation;
members get everything else, including triage. Changes apply immediately —
removing an entry ends that user's session on their next request, and the
last admin entry cannot be removed (removals are serialized, so two
concurrent ones can't empty the list). On an empty list the first signed-in
identity claims admin — outside production unconditionally, but in
production only while `DASHBOARD_BOOTSTRAP=true` is set: an empty list there
is as likely a forgotten seed or a restore as a fresh install, and on a
public IdP the first stranger to sign in would own the dashboard. Prefer
seeding `DASHBOARD_ALLOWED_EMAILS`; if you bootstrap instead, set the flag for
the first sign-in, then unset it (the claim is logged at `warning` and
recorded on the Ops page). `DASHBOARD_ALLOWED_EMAILS` is only
read once, by the migration that creates the table: existing entries are
seeded as admins, and the variable is ignored afterwards. The client's
redirect URI is `<PUBLIC_BASE_URL>/dashboard/auth/callback` — register it
with the provider.

Signing out ends the Debris session, and the IdP's session too when its
discovery document lists an `end_session_endpoint` (Keycloak, Okta, Entra ID
and Auth0 do; Google and dex don't). Register
`<PUBLIC_BASE_URL>/dashboard/signed-out` as a post-logout redirect URI, or the
provider shows its own error page after signing the user out.

Dashboard sessions are stored in Postgres (the `_fluent_sessions` table,
created by the migrations), so restarts and deploys keep users signed in and
multiple instances behind one database share sessions. Only `/dashboard`
routes run the sessions middleware — an API request carrying a session
cookie never creates a row — and expired sessions are purged hourly. The
cookie is HttpOnly and SameSite=Lax; in production it is named
`__Host-debris_session`, which browsers only accept Secure, host-only, and
`Path=/`. The pre-login session is deleted at sign-in. The only other
dashboard cookie is `debris_theme` (light or dark, set by the nav's theme
toggle; absent means follow the system).

The dashboard needs a browser with CSS `light-dark()`: Safari 17.5,
Chrome 123, Firefox 120 or later. Every color is a `light-dark()` pair, so
an older browser renders the pages without their colors.

To sign in with GitHub accounts, which GitHub doesn't offer over OpenID
Connect, run Dex between the two:
[`deploy/docker-compose.dex.yml`](deploy/docker-compose.dex.yml) and
[`deploy/dex.yaml`](deploy/dex.yaml), with the steps in
[Deploy on one server](../docs/deploy.md#3-make-a-github-oauth-app). Dex
reports the address a GitHub profile shows publicly, or the account's
primary one when it shows none; both are verified.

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
single jsonb payload (`metrics_reports`) and deduplicated on the
client-generated `reportID` exactly like crash reports. Once their day has
been added up (see Daily summaries) the reports go after `METRICS_RAW_DAYS`
(default 14); the daily totals stay for `RETENTION_MONTHS`. The metric
environment is optional in MetricKit, so a report without a bundle ID is
accepted and attributed to the API key's app.

Each app's Metrics page (Dashboard ▸ Apps ▸ Metrics) shows the last 30 days,
optionally filtered by version: a production crash-free session rate
headline (TestFlight reports are their own channel, exactly as on the
overview and digest) computed from foreground termination counts — every
foreground exit is a session;
bad-access, abnormal, illegal-instruction, and watchdog exits are crashes;
memory-limit (OOM) exits count as sessions but not crashes and get their own
tile — merged SVG histograms for hang time / resume time /
time to first draw / optimized first draw / extended launch, and termination
counts by cause split foreground/background, all of them production only and
weighted by sample rate. Every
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

## Daily summaries

Every list, chart and total reads small daily tables, never the raw reports,
so a page takes as long with a million devices a day as with a hundred. Raw
rows are read to build the tables, and to open one report.

The server adds up each day after it ends and never again: `received_on` is
the day a report arrived, so a past day gains no rows. Today is added up
again as reports arrive, at most once a minute, by the process with the
`jobs` role; a small server also catches up when a page is opened, so
figures there are seconds old. On a large one adding up today takes longer,
and is done less often, so that it never uses more than a fiftieth of the
time. The footer of every page says how old its figures are, and the Ops page
how long the last run took.

After upgrading from a version without summaries, the server adds up its past
days in the background, newest first, and the footer counts down the days
left. If you change reports by hand, `UPDATE summary_days SET closed = FALSE`
has every day added up again. A day whose raw metrics are gone keeps the
metrics totals it has, so leave the table's rows in place.

A search looks through the termination reasons, exception names and
non-fatal messages of up to 100 reports per group and day, and the binary
names in 20 of their stacks.

## API

The full contract, with every schema and limit and what the SDK does with
each status, is [Spec/openapi.yaml](../Spec/openapi.yaml); request bodies
for each case are in [Spec/fixtures](../Spec/fixtures). In short:

| | | |
|---|---|---|
| `POST /api/v1/reports` | `X-API-Key` | `CrashReportSubmission` JSON, wire `schemaVersion` 2 (v1 is rejected with `422`). `202 {accepted, duplicates}`; retried batches are idempotent (`reportID` dedup, per app). `400` undecodable (including a call stack deeper than `CallStackTree.Limits.maxDepth`), `401` bad key, `403` bundle mismatch, `413` >5 MB, `422` invalid — including a tree over the shared `CallStackTree.Limits` (threads/frames/binaries), an over-long version/OS/device/exception string (`WireLimits`), or a `sampleRate` outside `SampleRateLimits.range` (0.001…1) — `429` daily quota (below). |
| `POST /api/v1/metrics` | `X-API-Key` | `MetricsSubmission` JSON, wire `schemaVersion` 2. `202 {accepted, duplicates}`; idempotent (`reportID` dedup, per app). `400` undecodable, `401` bad key, `403` bundle mismatch (nil bundle ID allowed), `413` >5 MB, `422` unsupported version / empty batch / >50 reports / >100 histogram buckets / >16 metalFrameRate entries / >128-char layer names / over-long environment strings / `sampleRate` outside 0.001…1, `429` daily quota (below). |
| both of these | | `503` + `Retry-After` while the process has too many uploads in hand (below). |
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
batches can't overshoot. An app's counter for the day is spread over 16
rows, so its uploads don't queue for one another to commit. Over budget answers `429` + `Retry-After` (until UTC midnight),
which the SDK treats as transient: nothing is lost, reports arrive after the
reset. The counter is keyed `(app, day)` only — never per-install.
Request-flood control (as opposed to stored growth) belongs to the fronting
proxy, and on a large public deployment to a CDN in front of that
([Running Debris at any size](../docs/scale.md#flood-protection)).

A process works on at most `INGEST_MAX_IN_FLIGHT` uploads at once (default
512). Past that it answers `503` with a `Retry-After` of one to five minutes,
picked at random, before touching the database: the SDK keeps the reports and
comes back later, and the uploads already in hand finish. Without the cap a
burst queued for database connections until every request in it timed out.

Two settings store less without an app update. `INGEST_METRICS_SAMPLE_RATE`
(default 1) keeps the daily metrics of that fraction of devices, picked by
install token, so a device is in or out for as long as it keeps its token.
`STACKS_PER_GROUP_PER_DAY` (default unlimited) stores only the first so many
call stacks per crash group, version and day; later reports are counted in
full but their page says the stack wasn't kept. Both answer `202` as usual,
and every figure stays an estimate of the whole fleet.

Weighted counts (1/`sample_rate`) are bigint throughout, and a CHECK
constraint holds every stored rate inside 0.001…1.

`delete-app --bundle-id <id>` (dry run; add `--yes` to delete) erases one app
and every row stored for it in one transaction — every app-owned table
cascades from `apps`.

## Symbolication

Crash frames arrive as `offsetIntoTextSegment` plus a binary UUID; binary
names are resolved through the tree's deduplicated `binaryInfo` map (wire
schema v2). The dashboard symbolicates frames lazily at render time from
per-binary symbol maps, uploaded from the developer's Mac with the `debris-symbols` CLI
in the [Debris](../README.md) package (no dSYMs or Mach-O parsing server-side):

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
Bodies may be sent `Content-Encoding: gzip` (or `deflate`); inflated bodies
are capped at 64 MB before the per-route limits apply
(`RequestDecompressionTests`).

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
on hover for offline `atos`). A team that uploads no symbols can still read
a stack: the crash page's **Download JSON** link serves its diagnostic, and
`debris-symbols symbolicate crash-<id>.json MyApp.xcarchive` names the
frames in the archive's binaries, with file and line, on the developer's
machine, leaving system frames as binary + offset (see
[Symbolication](../docs/symbolication.md#symbolicate-on-your-machine)). Symbol maps contain only build artifacts —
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
- Client IPs are never read (`remoteAddress` is unused), stored, or logged.
  Vapor's default request logging is removed, and its error middleware is
  replaced by one that logs only the status and the route template
  (`401 POST /api/v1/reports`) — never the URL's query string, the
  User-Agent, or any header; 4xx log at `debug`, 5xx at `error`.
  `NoIPLoggingTests` fails if a peer address, query string, or User-Agent
  reaches the logs. `LOG_LEVEL=trace` (where Vapor's HTTP decoder dumps
  request heads) is refused in production. The fronting proxy must uphold
  this too — use the shipped configs in [`deploy/`](deploy/) (Caddy and
  nginx).
- `received_on` is a DATE, not a timestamp; diagnostic windows are day-coarse.
- The dashboard makes zero external requests (vendored CSS, inline SVG, system
  fonts) and sends a `default-src 'self'` CSP (plus `frame-ancestors 'none'`,
  `form-action 'self'`, `base-uri 'none'`), `X-Frame-Options: DENY`,
  `nosniff`, `Referrer-Policy: no-referrer`, and `Cache-Control: no-store`;
  production adds HSTS. The headers are applied app-wide, outside the error
  middleware, so error pages carry them too (`SecurityHeadersTests`).
- Retention is automatic and cannot be disabled: on boot and every 24h the
  server deletes reports older than `RETENTION_MONTHS` months (1 month =
  30 days; default 6, clamped to 1–24 — unparseable values fall back to the
  default with a warning). The same window covers the admin audit trail
  (it names people), schema-rejection counters, and symbol maps whose
  version no longer reports (uploaded before the window, with no crash or
  metric rows inside it). Expired dashboard sessions go hourly. Only
  `serve` runs the scheduler — never a CLI command — and a Postgres
  advisory lock lets one replica at a time run a pass; the rest skip
  their turn. `swift run App purge --older-than-days N` still works for
  one-off runs with an explicit day cutoff.

## Backups

The `postgres_data` volume is the entire durability story, so both compose
stacks include a `backup` sidecar: one `pg_dump -Fc` per day into the
`backup_data` volume (see [`deploy/backup.sh`](deploy/backup.sh)). A failed
dump is logged and retried an hour later — it never ends the loop — and the
production stack runs the sidecar with `restart: unless-stopped`.

**Rotation is load-bearing for privacy, not just disk space.** Dump
archives are the retention leak: the app deletes reports after
`RETENTION_MONTHS`, but a dump taken before the purge still holds them. The
sidecar keeps the last 7 daily dumps and one a week for the 4 weeks before
(`BACKUP_DAILY`, `BACKUP_WEEKLY`), so a deleted report is gone from the
backups five weeks later. Those ages count from the newest dump: if dumps
start failing, the good ones stay until a new one succeeds, so watch for the
failure in the sidecar's log. No dump is ever kept longer than
`RETENTION_MONTHS`, whatever those two say and whether or not dumps succeed.

**Copy dumps off the host.** A dump on the same disk as `postgres_data`
dies with it. [`deploy/docker-compose.offsite.yml`](deploy/docker-compose.offsite.yml)
copies the encrypted dumps to S3-compatible storage every hour and deletes
them there on the same schedule ([Deploy on one server](../docs/deploy.md)).
Otherwise sync `backup_data` to object storage or another machine (restic,
rclone, or your provider's snapshots), and delete them there on the same
schedule. To keep that copy unreadable to whoever holds the
bucket, set `BACKUP_GPG_RECIPIENT_FILE` to an armored GPG *public* key
mounted into the sidecar (commented volume in `docker-compose.prod.yml`):
dumps are then written as `debris-<day>.dump.gpg`, and the private key never
touches the server.

Restore path — rehearse it before you need it. Restore into an empty
database: `pg_restore --clean` only drops objects that are in the dump, so
tables a later migration created would survive while `_fluent_migrations`
rolled back, and the next boot would fail re-creating them.

```sh
C="docker compose -f docker-compose.prod.yml"
$C exec backup sh -c 'ls -lh /backups'             # pick a dump
$C stop app
$C exec postgres dropdb -U debris --force debris
$C exec postgres createdb -U debris debris
$C exec backup pg_restore -h postgres -U debris -d debris --no-owner \
    /backups/debris-2026-07-15.dump
# Encrypted dumps: decrypt where the private key lives, then stream in:
#   gpg -d debris-2026-07-15.dump.gpg | $C exec -T backup \
#       pg_restore -h postgres -U debris -d debris --no-owner
$C start app
```

(The dev stack is the same with `docker compose` and user `admin`.)
Restored rows that are already past the retention window self-heal: the
boot purge deletes them at the next start. That is expected behavior, not
data loss — the restore brings back the window, not the leak.

## Deployment

`docker-compose.yml` is **development only** (fixed passwords, dex,
pgAdmin, demo data). Production uses
[`docker-compose.prod.yml`](docker-compose.prod.yml): the published image,
Postgres with no published port, the backup sidecar, no pgAdmin and no dex,
the app on `127.0.0.1:8080` only (Docker's port publishing bypasses host
firewalls), `restart: unless-stopped`, size-capped logs, a 30s stop grace
period, and a readiness healthcheck:

```sh
cp deploy/prod.env.example .env && chmod 600 .env    # fill in; never commit
docker compose -f docker-compose.prod.yml up -d
```

[Deploy on one server](../docs/deploy.md) walks through it from a new Ubuntu
server: `deploy/cloud-init.yaml` and `deploy/setup-host.sh` prepare the host,
`deploy/docker-compose.dex.yml` adds GitHub sign-in, and
`deploy/docker-compose.offsite.yml` adds off-site backups.

Serve behind TLS — and behind a proxy that keeps the no-IP promise: a
default nginx (or any proxy with access logs on) records client IP + path +
wall-clock time for every report, voiding the privacy properties above at
the first real deployment. Start from the shipped configs in
[`deploy/`](deploy/):

- `Caddyfile` — no access logs (don't add a `log` directive), and a global
  block that drops Caddy's `http.log.error` logger, which otherwise records
  the full request (client IP, headers, `X-API-Key`) on every upstream error
  such as the 502s during a restart. Core Caddy has no rate limiting; see
  the file's notes.
- `nginx.conf` — `access_log off`, error log at `crit`, `limit_req` on
  `/dashboard/login` and `/api/` (keys held in memory only), and
  `listen 443 ssl http2` so it loads on distro nginx (1.22/1.24). Requests
  from private addresses skip the limits: behind a load balancer every phone
  arrives from the same few, and would be throttled together. Set a limit on
  the load balancer, and add its addresses to the file's `geo` block if they
  are public.

Both strip client-sent `X-Forwarded-For`/`X-Real-IP`/`Forwarded` (the app
never reads client addresses, so strip rather than trust-and-ignore) and
send HSTS.

Give any other proxy in front a body limit above the app's 5 MB. The SDK
deletes a report only when the app itself refuses it, so one that a proxy
keeps refusing is sent again and again.

The app refuses to start in production (and in any environment other than
`development` and `testing`, such as `staging`) unless `DATABASE_URL`, an https
`PUBLIC_BASE_URL` (baked into generated plists), an https `OIDC_ISSUER`, and
`OIDC_CLIENT_ID`/`OIDC_CLIENT_SECRET` are set, and it refuses `DEMO_SEED` and
`LOG_LEVEL=trace` — every problem is listed at once. Seed the access list via
`DASHBOARD_ALLOWED_EMAILS` before the first migration (or see
`DASHBOARD_BOOTSTRAP` above). Optional: `LOG_LEVEL` (default `notice`),
`RETENTION_MONTHS` (months of data to keep, 1 month = 30 days; default 6,
clamped to 1–24 — scheduled purges always run), `METRICS_RAW_DAYS` (days to
keep raw metric reports, default 14, at least 2), `INGEST_DAILY_ROW_LIMIT`
and `INGEST_DAILY_BYTE_LIMIT`, and for a large fleet `INGEST_MAX_IN_FLIGHT`,
`INGEST_METRICS_SAMPLE_RATE` and `STACKS_PER_GROUP_PER_DAY` (see API).
`docker-compose.prod.yml` passes them all from `.env`.

Running the dashboard apart from the endpoint devices call:

- `DEBRIS_ROLES` picks what a process serves: any of `ingest` (reports and
  metrics from devices), `dashboard` (the pages and sign-in), `symbols` (dSYM
  uploads from CI) and `jobs` (daily summaries and retention), comma-separated. Unset means all of
  them, which is right for one small server.
- A bigger deployment runs `DEBRIS_ROLES=ingest` facing the internet and
  `DEBRIS_ROLES=dashboard,symbols,jobs` for the team, on the same database, so
  a heavy page can't slow down or crash uploads. The ingest process needs no
  sign-in settings. Some process must have `jobs`, or nothing is ever deleted
  and no summaries are kept up to date.
- `DASHBOARD_BASE_URL` is the dashboard's own https origin when it differs from
  `PUBLIC_BASE_URL`; register the OIDC redirect URIs under it.
- [`deploy/docker-compose.split.yml`](deploy/docker-compose.split.yml) and
  [`deploy/Caddyfile.split`](deploy/Caddyfile.split) set this up on one host.

Database connection:

- Put `?sslmode=require` on `DATABASE_URL` for any database not on the
  same host — the driver's default (`prefer`) silently falls back to
  plaintext, so the app refuses to start without it when the host has a dot
  in it (anything but `localhost`, a loopback address or a Compose service
  name). For a managed Postgres signed by a private CA (RDS, Cloud SQL),
  point `DATABASE_CA_FILE` at the CA bundle (PEM); that forces verified TLS
  regardless of `sslmode`. On a private network you trust, set
  `DATABASE_ALLOW_PLAINTEXT=true` instead.
- `DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP` (default 4; one event loop per
  CPU) sizes the pool. A process that serves the dashboard opens up to 2 more
  per CPU for its pages, on which a query running over 30 seconds is
  cancelled and the page says so. Keep the total over all processes under
  Postgres' `max_connections`.
- Every connection runs with `TimeZone=UTC`: day buckets come from
  `CURRENT_DATE`, so they must not follow the server's default zone.

The image's entrypoint runs `migrate-locked` (migrations under a Postgres
advisory lock held on a dedicated connection, so replicas serialize and a
1-vCPU host can't starve it), then `exec`s the server so it receives
SIGTERM directly; TERM/INT during migrations are forwarded too. The image
runs as an unprivileged user with a read-only `/app`, ships Swift's
backtracer for crash backtraces, and has a `HEALTHCHECK` on
`/api/v1/ready`.

**How the image pins `DebrisModels`:** the server and the wire models
are one repository, so an image built from a commit carries that commit's
contract; nothing else to pin. Build locally the same way CI does, from
the repository root: `docker build -f Server/Dockerfile .`
(`Server/Dockerfile.dockerignore` keeps `.build`, `.git` and `.env` out of
the context). Images are only published after the test job passes.

## License

MIT — see [LICENSE](../LICENSE). The dashboard's bundled fonts (Archivo,
Geist, Geist Mono, Micro 5; Latin subsets) are under the SIL Open Font
License 1.1; each font's license sits beside it in `Public/fonts/`.

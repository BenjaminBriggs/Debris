# Debris roadmap — to production

Outstanding work across both repos, ordered by what blocks a production
deployment. Design invariants and the rejected-forever list live in the SDK
checkout's `../ROADMAP.md`; code comments referencing `roadmap #N` use that
file's original numbering.

**Definition of production-ready** (the bar every phase below serves):

1. Every claim in README.md, THREAT-MODEL.md and the SDK's Data Inventory is
   true of the code *and* has a test that fails when it regresses.
2. A real device fleet reports for 30 days against a deployed instance with
   no silent data loss and no privacy regression.
3. The server deploys from a tagged GHCR image with documented, secret-free
   configuration and a rehearsed restore.
4. Both repos' CI are green on every push.

The 2026-09-30 review found the documentation ahead of the code in several
places. Phases 1–2 close that gap; nothing ships publicly before they land.

## Phase 0 — in the working tree now (commit first)

- **Crash-free sessions counts every foreground crash kind** (bad access,
  abnormal, illegal instruction, watchdog) with every foreground exit as a
  session; OOMs are sessions but not crashes. `MetricsQueries` holds the one
  definition; `channelSums` mirrors it in SQL with a test asserting they
  agree. Previously only `abnormalTerminationCount` counted, so an
  all-SIGSEGV app read 100%.
- **OOMs are counted separately everywhere**: the Versions page and CSV gain
  an OOMs column, and crash-free *users* no longer treats a memory exception
  as a crash.
- SDK: `MetricsMapper` drops the scroll-hitch family (MetricKit 27 has none).
  The wire field stays nil. `README.md` and `DataInventory.md` still list
  scroll-hitch — fix in the same commit.

## Phase 1 — make the stated guarantees true (release blockers)

Each item is a claim the docs already make. Small unless marked.

### SDK

- **Uploads must not share the host app's cookie jar or cache.**
  `BatchUploader` builds its `URLSession` from `.default`, so a server can
  `Set-Cookie` and receive an identifier that outlives the 30-day token, and
  the app's own cookies ride along if the endpoint shares a host. Use
  `.ephemeral`, `httpShouldSetCookies = false`, `httpCookieAcceptPolicy =
  .never`, `urlCache = nil`. (`ReportUploader.swift`)
- **Reject redirects.** No delegate refuses `willPerformHTTPRedirection`, so
  a 3xx forwards `X-API-Key` (and the body on 307/308) to any host. Return
  nil from the delegate; the 3xx then lands in the permanent-rejection path.
- **Only delete queue files that fail to *decode*.** `PendingStore` deletes
  on read failure too; with protection-until-first-unlock, a background
  launch before unlock wipes the whole queue. Skip unreadable files. Same
  shape in `InstallTokenStore.read()`, which mints a fresh token per call
  while the file is unreadable.
- **Size batches by bytes and stop treating 413/408 as permanent** (medium).
  Fifty real MetricKit trees can exceed the server's 5 MB cap; today the SDK
  deletes all fifty on the 413. Split batches at ~4 MB encoded, halve on
  413, retry 408. Also require the server's JSON `{accepted, duplicates}`
  body before deleting — a captive portal's 200 HTML currently counts as
  accepted.
- **Per-bundle container on macOS.** Non-sandboxed Mac apps resolve
  `applicationSupportDirectory` to `~/Library/Application Support`, so two
  apps embedding Debris share one token, one opt-out marker and one queue.
  Append `Bundle.main.bundleIdentifier` under `Debris/`. One-time migration
  of the old path is not worth it pre-1.0; document the reset.
- **Backwards clock.** A token minted while the clock was ahead never
  rotates; a future `lastDrainDate` makes nothing ever due. Treat "persisted
  date is in the future" as expired in `InstallTokenStore.identity()` and
  `UploadCoordinator.drainIfDue()`.
- **Opt-out mid-drain, purge mid-session.** `drainNow` checks the marker
  once; with backoff a drain can still upload a minute after the user opted
  out. Re-check between batches and attempts. `purgeLocalData()` leaves
  `BreadcrumbStore` holding its in-memory trail and a dead `sessionURL`, so
  crumbs vanish for the rest of the session and a later `capture()` uploads
  the pre-purge trail. Reset the actor on purge.
- Log (don't `try?`-swallow) save failures in both consumers so disk-full is
  visible in the debug UI.

### Server

- **Cap call-stack size and charge quota by bytes** (medium). The daily
  quota counts rows and nothing caps frames or threads per tree, so the
  public ingest key can store 250k five-megabyte rows a day. Add
  `maxThreads`/`maxFramesPerThread` to `IngestController`'s validation and
  charge `ingest_quotas` by decoded bytes (or both). THREAT-MODEL's "junk
  volume is capped" is false until this lands.
- **Admin bootstrap policy.** With a public IdP and an empty access list,
  whoever completes OIDC first owns the dashboard (also after a restore to
  an empty list). In production, refuse first-login-claims-admin unless
  `DASHBOARD_ALLOWED_EMAILS` seeded the list, or require an explicit
  `DASHBOARD_BOOTSTRAP=true` that the operator unsets afterwards.
- **`email_verified` must be true when any `@domain` entry exists** (or
  unconditionally). Absence is tolerated today, which makes domain entries
  spoofable on IdPs that let users self-set email. The existing test asserts
  the permissive behaviour — invert it.
- **Enforce TLS on the OIDC path.** The id_token is accepted unsigned on the
  strength of the token endpoint being TLS, but nothing requires `https` on
  the issuer or `token_endpoint`, and discovery's `issuer` is never compared
  to the configured one. Require both in `.production`; compare issuers.
- **Digest window split.** `crashesPerDay(days: 14)` plus `>= today-7` puts
  8 days in "this week" and 6 in "prior". Make it 7/7 to match the rate
  split.
- **Pin day bucketing to UTC.** `receivedOn` uses the process-local
  `startOfDay`, is bound as timestamptz, cast to DATE in the Postgres
  session zone, and re-bucketed locally on read. Correct only when all three
  are UTC. Use a UTC calendar in the models and `paddedDays`, set the
  session timezone on connect, and run the suite once under
  `TZ=America/Los_Angeles`.
- **Make the k-floor honest.** Group detail lists every occurrence with
  version/OS/device directly under the `<5` bars, and the crashes list's
  filters enumerate any cohort. Either suppress occurrence rows while the
  group's user count is under the floor, or remove the floor from
  THREAT-MODEL's "dashboard viewer" section.
- Dedup unique keys include `app_id` (`crash_reports`, `metrics_reports`).
- Last-admin removal runs count-then-delete outside a transaction; two
  concurrent removals can leave zero admins. Lock or use a guarded DELETE.
- Retention also purges `admin_events` (actor emails) and bounds
  `symbol_maps` (per-app cap or age-out by version last-seen).

## Phase 2 — the test that fails when each promise regresses

Add the missing checks so Phase 1 stays fixed; cite each new test name from
THREAT-MODEL.md, as the existing ones are.

- SDK: an upload request carries no `Cookie`, goes only to the configured
  host, and a 3xx is not followed (URLProtocol stub). Clock skew in both
  directions. Unreadable-vs-corrupt queue files. Purge-then-capture uploads
  nothing from before the purge. A batch over the byte cap splits. The
  `roll < sampleRate` gate (duplicated in three places, tested nowhere) —
  inject the stores into `DebrisReporter` so `capture()` is testable end to
  end.
- Server: byte-volume DoS is rejected; https required and discovery issuer
  compared; last-admin race; cross-app dedup; digest 7/7 split; suite under
  a non-UTC `TZ`; `searchPattern` escaping of `%`/`_`; `purgeStaleQuotas`;
  symbol-name XSS through crash detail; a floor test that reads the
  occurrences table.
- Audit the suite for assertions that codify bugs (the crash-free rate and
  `email_verified` tests both did).

## Phase 3 — deployable

- **Production compose override.** The only compose file is dev-grade:
  `admin123` everywhere, Postgres/pgAdmin/dex published on all interfaces,
  `APP_ENV=development` (no `Secure` cookies), `DEMO_SEED=true`. Ship
  `docker-compose.prod.yml` with secrets from env/files, no pgAdmin, no
  dex, no published DB port, and a loud header on the dev file.
- **Healthcheck.** Nothing wires `/api/v1/ready` into the Dockerfile or
  compose; add `HEALTHCHECK` and a compose healthcheck so `depends_on`
  means something.
- **Pin `DebrisModels`.** Production images should build from a tagged
  `Debris` git URL with a plain context, as the Dockerfile header says;
  keep the sibling path for dev via a `Package.swift` env switch or a
  separate manifest.
- **Migration on populated tables.** `DayCoarseCrashWindows` rewrites
  `crash_reports` under `ACCESS EXCLUSIVE`; document it as the one
  migration that needs a maintenance window, or fold it into the initial
  schema before the first public release (no deployed data exists yet).
- **Indexes for the shipped query shapes.** Crashes list is app-scoped but
  the keyset index is `(received_on, id)`; add `(app_id, received_on, id)`.
- Quota row lock serializes every ingest commit per app; move the charge to
  a pre-check plus post-insert settle so a throttled client doesn't pay for
  a full insert before rollback (small now, matters in a crash storm).
- Scope the sessions middleware to the dashboard group so ingest requests
  never touch `_fluent_sessions`.
- OIDC discovery cache needs a TTL; `aud` array should check `azp`.

## Phase 4 — CI and release mechanics

- **SDK CI has never run green.** GitHub's `macos-26` images lack Xcode 27.
  A self-hosted runner on this Mac (Xcode 27.1 is installed) unblocks all
  four SDK jobs in a day; switch back when `actions/runner-images` ships
  `Xcode_27*`.
- Tag SDK **v0.2.0** only after Phases 1–2 and green CI; the README install
  snippet already references it. Bump the CHANGELOG entry from "unreleased".
- First post-publish push to DebrisServer exercises GHCR publishing
  (`sha-*` + `latest`); tag `v0.2.0` there too so the image label and the
  SDK tag line up.
- Decide whether `Debris` goes public (CI notes it is private; the README
  gives a public install URL).

## Phase 5 — first real fleet (the 30-day soak)

- Run the Example app on at least one physical device per platform
  (iOS, macOS, visionOS) against a TLS deployment behind the shipped
  Caddy/nginx config for a full token epoch. Verify: a crash arrives on the
  next launch; rotation happens on day 30 and the old token never
  reappears; `token-audit` shows one app and ≤30 days; the digest reads
  sensibly; the restore rehearsal in README ▸ Backups works.
- Watch `schema_rejections`, the ops page, and `DebrisStatusView` for the
  "rejected" outcome — the adoption failure signal.
- Exit criterion: no data loss, no privacy regression, no manual
  intervention for the month.

## Scale — deferred until a real deployment feels it

Designed now, built when a deployment hurts. All verified real against the
query shapes.

- **Metrics histograms merge in Swift over full jsonb rows** (medium · high
  when felt). `MetricsQueries.mergedHistograms` runs Fluent `.all()` over
  the 30-day window — ~3M decoded payloads per render at 100k devices.
  Buckets sum in SQL via `jsonb_array_elements(payload #>
  '{family,buckets}') GROUP BY (lower, upper)`; `terminationSums` and
  `channelSums` already extract in SQL. Retire the contrary comments in
  `MetricsQueries.swift` and `CreateMetricsReport.swift` when this lands.
- **Weighted-distinct token queries scan a device-month per request**
  (large · high when felt). `userCounts`, `versionAdoption`, `usersPerGroup`
  each run sum-over-`GROUP BY (x, install_token)` against raw rows; the
  fleet overview runs `userCounts` every render. Maintain an
  ingest-upserted per-epoch token summary keyed `(app_id, install_token)`
  with channel, crashed flag, `max(1/sample_rate)` weight, last-seen day
  and per-version presence.
- **`groups()` recomputes a full-table GROUP BY per request** (large · high
  when felt). Materialize a `crash_groups` summary upserted in the ingest
  transaction (which already does per-signature work in
  `flipRegressions`); the retention purge must decrement or rebuild it.
  Note the state CTE currently folds triage state by signature across all
  apps, so an app-scoped list can show another app's "regressed" — fix
  when materializing.
- **Every render runs unbounded scans not previously listed**:
  `latestVersions` (GROUP BY over all of `crash_reports` UNION all of
  `metrics_reports`, on three pages), `openGroupCounts`, `regressedCounts`,
  `MetricsQueries.versions` (all-time GROUP BY on the per-device-per-day
  table), and the digest's per-app `groups(limit: 10_000)` loop. Fold into
  the daily rollup below.
- **Every crash row stores the call stack twice** (medium · high when
  felt). `call_stack_tree` duplicates `diagnostic_raw.callStackTree`; the
  detail page already re-encodes, so drop the duplicate. List pages should
  select summary columns instead of full models.
- **Group detail pagination** (small · medium when felt). Adopt
  `CrashCursor` keyset + a composite index; switch the member sort to
  `(received_on DESC, id DESC)`.
- **Daily rollup table for the overview aggregates** (large · medium when
  felt). Ingest-time upsert keyed `(app_id, day, kind, app_version,
  channel, os_version, platform)` reduces each overview scan to
  days×versions rows. Distinct-token stats stay on the token summary above.
- `versionStats` orders `app_version` by text collation (9.9 above 10.0);
  use the dotted compare `latestVersions` already has.

## Considered and dropped

- **Breadcrumbs on hang reports** — `DiagnosticMapper.attach()` documents
  leaving hangs/CPU exceptions without trails as a deliberate v2 decision
  (they span sessions unpredictably); revisit only with a design that
  respects that.
- **Differential-privacy noise on small aggregates** — falsifies counts
  developers must trust while raw rows remain server-side; the k-floor
  (once made honest, Phase 1) is the right tool for the same gap.
- **Signature verification of the id_token** — unnecessary once TLS is
  enforced on the token endpoint (Phase 1); adding JWKS fetching would
  widen the dashboard's network surface for no gain.

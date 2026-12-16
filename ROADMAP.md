# Debris roadmap — to production

Outstanding work across the SDK and the server (`Server/`), ordered by
what blocks a production deployment. Ideas rejected for good are listed at
the end. Code comments citing `roadmap #N` use an earlier roadmap's
numbering, not this file's.

**Definition of production-ready** (the bar every phase below serves):

1. Every claim in README.md, THREAT-MODEL.md and the SDK's Data Inventory is
   true of the code *and* has a test that fails when it regresses.
2. A real device fleet reports for 30 days against a deployed instance with
   no silent data loss and no privacy regression.
3. The server deploys from a tagged GHCR image with documented, secret-free
   configuration and a rehearsed restore.
4. CI is green on every push.

Phases 0–3 of the 2026-09-30 review, and the follow-up findings of the
2026-10-09 review, landed on `main` on 2026-10-09 (both repos); CI and
release mechanics followed on 2026-10-17. The 2026-12-13 review's Phase 1
is below; after it come the wire contract, operations, scale, and the soak.

## Done — 2026-10-09

Every item below is in the code with a test that fails when it regresses
(cited in THREAT-MODEL.md / README.md / the SDK's Data Inventory).

- **Wire (both repos).** Call-stack frames travel as a flat per-thread
  list with a depth per frame — nested JSON failed to encode past ~150–250
  frames on a cooperative-thread stack and silently dropped deep crashes.
  `CallStackTree.Limits` is the one shape cap: the SDK trims to it, the
  server rejects past it, and decoding refuses over-deep lists. Frames
  carry no absolute `address` (the shared-cache slide linked installs
  across apps and token epochs). `SampleRateLimits` (0.001…1) is shared.
- **SDK privacy.** Batches never mix install tokens (adjacent epochs were
  linked per request); every wire date is a UTC midnight (non-fatals leaked
  the UTC offset); VM-region info is cut to its first line; uploads use an
  ephemeral, cookie-less, cache-less session that refuses redirects and
  sends a fixed `User-Agent`/`Accept-Language`; https-only endpoints
  (localhost excepted).
- **SDK reliability.** Ack-gated deletes (a captive portal's 200 is
  transient), ~4 MB byte-sized batches, 413 halves, 400/422 bisect to the
  bad report, 401/403/3xx keep the queue; unreadable (pre-unlock) files are
  skipped, never deleted or re-minted; byte-capped queues; backwards clock;
  per-bundle macOS container; opt-out re-checked mid-drain; purge resets
  breadcrumbs and keeps the opt-out marker; save failures surface in
  `DebrisStatusSnapshot`; non-trapping conversions; injectable reporter
  with one sampling gate.
- **debris-symbols.** Refuses stripped inputs, prefers dSYMs, sends
  `textSectionEnd`, gzip'd ≤8 MB requests with retries, `--soft-fail`,
  `DEBRIS_SYMBOLS_KEY`, https-only.
- **Server auth.** OIDC: https + issuer comparison in production,
  discovery TTL, `azp`; `email_verified` required with any @domain entry;
  bootstrap needs `DASHBOARD_BOOTSTRAP=true` in production; serialized
  last-admin removal; sessions on dashboard routes only, `__Host-` cookie,
  old session row deleted at login; fixed IdP error text.
- **Server hardening.** Fail-closed production config; no request details
  in logs (privacy error middleware, no route logging); HSTS, full CSP,
  `Referrer-Policy`, `no-store`, headers on error responses; bounded
  `schema_rejections`; byte + row quotas with precheck/settle; string and
  tree caps; sample-rate validation + CHECK constraints + bigint
  aggregates; app-scoped dedup keys; transactional migrations.
- **Server data.** UTC day bucketing everywhere (suite runs under UTC, Los
  Angeles and Tokyo); true 7/7 digest; production-only, SQL-rounded
  metrics rate; union denominator for crash-free users; per-app triage and
  regression state; stable orderings, keyset group pages, dotted version
  sort, honest 100%; stack stored once; lenient list decoding; cascading
  app deletes + `delete-app`; k-floor on distinct users with
  THREAT-MODEL saying exactly what it covers; CSV `\t`/`\r` guard.
- **Symbolication.** `textSectionEnd`, return-address −1 lookups, name
  truncation, keep-the-richer-map upserts (`kept`), audited API
  replacements, one decode at a time, per-map LRU, ≤16 maps per page,
  narrowed missing-symbols callout.
- **Ops.** `docker-compose.prod.yml`, healthchecks, hardened image
  (`.dockerignore`, cache mounts, backtraces, read-only binary), signal-safe
  entrypoint, `migrate-locked` deadlock fixed, retention only under `serve`
  and once per replica (advisory lock), retention of audit events /
  rejections / symbol maps, sized DB pool + CA pinning + UTC sessions,
  gzip request bodies, proxies that log no client data, resilient backups
  with optional GPG encryption, a restore that leaves the app bootable, CI
  that publishes only after tests with SHA-pinned actions.
- **Dashboard polish.** Consistent page widths, controls and spacing;
  Apps toolbar; triage form; HTML axis labels on histograms; today's
  partial bucket drawn as a dashed tail; phone-width layout.
- MIT license in both repos.

## Done — 2026-10-17: CI and release mechanics

- SDK CI is green on GitHub's hosted `xcode-27` macOS image (Xcode 27.1
  pinned): Linux DebrisModels, macOS host, iOS 27 simulator, and the tvOS
  and visionOS builds.
- SDK tagged `v0.1.0` and `v0.2.0` (CHANGELOG 0.2.0 released 2026-10-17).
- DebrisServer tagged `v0.2.0` and `v0.2.1`; `v*` tags build against the
  pinned SDK release and publish to GHCR. (Those tags stay on the archived
  DebrisServer repository; see "One repository" below.)

## Phase 1 of the 2026-12-13 review — fix first

Fixed, each with a regression test:

- Crash-free percentages use a full-width multiply: weighted sums at the
  count cap and the 0.001 sample rate used to trap the process.
- Ingest rejects U+0000 (anywhere) and control characters (in identity
  fields) with 422, and maps Postgres data errors (SQLSTATE class 22) to
  422, so a bad report no longer stalls a device's queue with 500s.
- Wire string caps count UTF-8 bytes as well as characters.
- CSV export checks Unicode scalars: CRLF is quoted and guarded, and a
  quote with a combining mark is doubled.
- Every sign-in starts from a fresh session, and the login page never
  extends a live one. Logout ends the IdP session where the provider
  supports it and lands on a signed-out page.
- Hardening applies to every environment except `development` and
  `testing`; a remote database without `sslmode=require` refuses to boot.
- 5xx logs carry only a Postgres error's SQLSTATE; production Postgres runs
  with `log_error_verbosity=terse`.
- The k-floor counts raw install tokens, not sample-weighted estimates.
- Triage updates only the fields a form submits, saves details without a
  state change, keeps them through Ignore and Reopen, and caps notes.
- Dependabot ignores Postgres majors and groups its PRs.
- SDK upload queue (in `Debris`): every data directory is excluded from
  backup at start, whoever created it; a drain sends one token epoch; a
  report saved mid-drain goes in the same drain; a transient failure
  persists a "not before" (the server's `Retry-After`, or a backoff
  doubling from a minute and capped at a day).

Still open:

- Make `Debris` and the `debris-server` GHCR package public (decided
  2026-12-13), and archive `DebrisServer` with a pointer here.
- Owner action: enable Dependabot alerts here, and close DebrisServer's
  open Dependabot PRs (Dependabot opens its updates here from now on).

## Done — 2026-12-13: one repository

- DebrisServer's history (113 commits) moved into `Server/` here, so
  `git log` and `git blame` reach back to the server's first commit.
- `Server/Package.swift` depends on the SDK package at the root (`..`):
  the server always builds the wire models from its own commit, and the
  `DEBRIS_DEPLOY_KEY`, `SDK_RELEASE` and `io.debris.sdk-commit` machinery
  is gone.
- One CI workflow: pull requests run the SDK jobs, the server jobs or both,
  by the paths they touch; main and `v*` tags run everything. The image is
  `ghcr.io/<owner>/debris-server`, built from the repository root.
- Dependabot covers the server's SwiftPM dependencies too (it resolves the
  in-repo path dependency).
- Versions move in lockstep from 0.3.0: one `v*` tag versions the SDK, the
  server and the wire schema together.

## The wire contract — any backend

A company can run Debris with DebrisServer, with only its ingest, or with
a backend of its own, because the SDK speaks a published contract.

Done (2026-12-14):

- `Spec/openapi.yaml` (OpenAPI 3.1): the three endpoints, every limit the
  server enforces, and what the SDK does with each status.
- `Spec/fixtures/`: the SDK's exact bytes for each diagnostic kind, metrics
  and symbols, and invalid bodies with the status each gets. The SDK's
  tests compare its encoder's output with the fixtures byte for byte;
  `Spec/tools/check.py` (CI) holds the fixtures to the schema.
- [docs/backend.md](docs/backend.md): answering the SDK, what arrives when,
  and a backend's privacy duties.
- Server conformance: DebrisServer's `ContractConformanceTests` post every
  fixture and check the manifest's status and response, first time and on
  replay, and that a refused body stores no report, metrics or symbol
  row.
- End to end: a CI job (`scripts/end-to-end.sh`) runs the SDK's real
  uploader and `debris-symbols` against a running server and Postgres.

Next:

- A schema-evolution policy: what may change within a `schemaVersion`, and
  how a backend learns of a new one.
- The dashboard optional: an ingest-only deployment.
- An adopter guide, and a `PrivacyInfo.xcprivacy` for the SDK.

## Decide before 1.0

- Public SDK enums (`DebrisUploadOutcome.Category`, `DebrisError`,
  `DiagnosticKind`) are exhaustive; adding a case after 1.0 breaks clients
  that switch on them.
- Backup encryption supports GPG only (`postgres:17` ships no `age`).
- The image is single-arch; add arm64 to the publish job if deployments
  need it.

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

## Rejected — do not revisit casually

- **Custom signal handlers for instant crash delivery.** Contradicts the
  MetricKit-only design that makes Debris's data trustworthy and its runtime
  footprint zero.
- **Behavioral/environmental metrics** (location activity, cellular
  condition, pixel luminance, battery, device storage). Excluded for privacy,
  not by omission — only performance/stability families are collected.
- **Custom launch ping for crash-free rate.** Superseded: termination
  metrics provide the denominator without new collection.
- **Wall-clock breadcrumb timestamps** to improve crash↔session attribution.
  Would break day-coarse reporting; attribution stays best-effort instead.

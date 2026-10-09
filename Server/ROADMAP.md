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

Phases 0–3 of the 2026-09-30 review, and the follow-up findings of the
2026-10-09 review, landed on `main` on 2026-10-09 (both repos). What remains
is release mechanics, the soak, and work deliberately deferred.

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

## Phase 4 — CI and release mechanics (owner action needed)

- **SDK CI has never run green.** GitHub's `macos-26` images lack Xcode 27.
  Register a self-hosted runner on this Mac (Xcode 27.1 is installed) and
  point the four macOS jobs at it; switch back when `actions/runner-images`
  ships `Xcode_27*`. The Linux DebrisModels job runs on hosted runners.
- Tag SDK **v0.2.0** once CI is green; bump the CHANGELOG entry from
  "unreleased".
- Push DebrisServer to exercise GHCR publishing (`sha-*` + `latest`); tag
  `v0.2.0` there too so the image label and the SDK tag line up.
- Decide whether `Debris` goes public (CI notes it is private; the README
  gives a public install URL).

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

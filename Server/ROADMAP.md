# Debris roadmap

Outstanding work across both repos. Design invariants and the
rejected-forever list live in the SDK checkout's `../ROADMAP.md`; code
comments referencing `roadmap #N` use that file's original numbering.

Everything actionable from the 2026-07-14 audit backlog (fix-first, trust &
abuse, operations, triage depth, SDK adoption, correctness, test debt, docs)
shipped on 2026-07-15. What remains is one externally blocked item, the
deliberately deferred scale work, and release mechanics.

## Blocked externally

- **SDK CI has never run green** — both repos are pushed and server CI is
  green, but the SDK jobs need Xcode 27 and GitHub's `macos-26` images ship
  only 26.x so far. The workflow fails fast with a named blocker; re-run
  when `actions/runner-images` gains an `Xcode_27*` beta, or point the
  workflow at a self-hosted runner. (The tvOS and visionOS build jobs are
  in place; visionOS verified locally against xrsimulator27.0.)

## Release mechanics (operator decisions, not code)

- Tag SDK **v0.2.0** (wire schema 2) — CHANGELOG.md already documents it as
  unreleased; the README install snippet references `from: "0.2.0"`.
- Push both repos; the server's first post-publish push exercises the new
  GHCR image publishing (git-sha + latest tags).

## Scale — deferred until a real deployment feels it

The original item-12 discipline: these are designed now, built when a
deployment hurts. All were verified real against the query shapes.

- **Metrics histograms merge in Swift over full jsonb rows**
  (medium · high when felt). `MetricsQueries.mergedHistograms` runs Fluent
  `.all()` over the 30-day window and merges buckets in Swift — ~3M rows of
  decoded payload per render at 100k devices. Buckets DO sum sanely in SQL:
  one aggregate per histogram family via
  `jsonb_array_elements(payload #> '{family,buckets}') GROUP BY (lower,
  upper)`; `terminationSums`/`channelSums` in the same file already do jsonb
  extraction in SQL. Retire the contrary comments at
  `MetricsQueries.swift` and `CreateMetricsReport.swift` when this lands.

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
  re-encoded (prettyPrinted/sortedKeys), not byte-verbatim, so dropping the
  duplicate and re-injecting loses nothing. Also: list pages load full
  models (both jsonb columns) for 50 rows just to render one-line
  summaries — select summary columns instead.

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

## Considered and dropped

- **Breadcrumbs on hang reports** — `DiagnosticMapper.attach()` documents
  leaving hangs/CPU exceptions without trails as a deliberate v2 decision
  (they span sessions unpredictably); revisit only with a design that
  respects that.
- **Differential-privacy noise on small aggregates** — falsifies counts
  developers must trust while raw rows remain server-side; the k-floor
  (shipped) is the honest tool for the same gap.

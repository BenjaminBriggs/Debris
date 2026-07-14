# Debris roadmap

What's left, after the 2026-07-14 audit: the original 14-item plan and the
dashboard-redesign follow-ups have all shipped and were verified against the
code. Design invariants and the rejected list live in the SDK checkout's
`../ROADMAP.md`; code comments referencing `roadmap #N` use that file's
original numbering.

## Product

- **Symbolication cache + dashboard upload form** — the two unshipped halves
  of original item 5. `Symbolicator` re-resolves frames on every crash-detail
  view (no cached symbolicated result anywhere); symbol maps arrive only via
  the `debris-symbols` CLI / API endpoint — the dashboard lists maps but has
  no upload form.

- **Crash detail: structured exception rows** — SCREENS.md promises exception
  type/code/signal, ObjC exception name/class, and hang/launch durations on
  the Details card. Today they surface only when the one-line summary string
  happens to carry them, or in the collapsed raw-JSON block.

- **Group detail: sample call stack** — SCREENS.md promises a sample crash's
  call stack on the group page ("the destination of most drill-downs"). The
  sample crash is already fetched but only supplies the page title; readers
  must click into an occurrence.

- **Latest-release table: render the computed columns** — `LatestReleaseRow`
  carries per-channel crash/OOM counts, but the fleet overview renders only
  App / Version / one rate / Regressed. SCREENS.md promises production
  crash/OOM counts with a muted +n for TestFlight.

- **Nav app selector on detail pages** — `CrashDetailContext` and
  `GroupDetailContext` omit `navApps`, so the selector disappears on those
  two screens; SCREENS.md says it rides on all screens.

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

# Debris roadmap

Numbered items are referenced from code comments as `roadmap #N`. The lower
numbers (#2 metrics, #10 dashboard registration, #13 key hashing, #14 access
list) are already shipped; this file also tracks data the **dashboard redesign**
(the `Debris Screens.dc.html` restyle) surfaced in the UI but the backend does
not yet compute. Where a design element needs one of these, the template renders
a graceful placeholder (an em dash, per the "missing rate is never 0%/100%"
rule) rather than a fabricated number.

## Deferred from the redesign

- **Dark theme.** The redesign shipped **light-only**; the previous
  light+dark token system was replaced. Re-derive dark values for the new
  teal/orange/green palette under `prefers-color-scheme` in `Public/styles.css`
  (constraint #4 in `DESIGN-PROMPT.md`). All tokens live in `:root`, so this is
  a second token block plus the `:root[data-theme]` overrides.

- **Per-group / per-app trend sparklines + direction.** The design shows a
  small trend line and a "climbing / steady / falling" label on group rows and
  per-app cards. Only one daily series exists today (fleet-wide
  `StatsQueries.crashesPerDay`, and now an app-filtered variant used by the
  single-app overview). A per-group daily series and a per-app-per-day grouped
  query (one query, not one-per-app) plus a trend-direction calculation are
  needed before these can be wired. The `SVGChart.area` chart is ready to
  render them.

- **Channel-split crash/OOM counts.** Crash-free *rates* split Production vs
  TestFlight today (`MetricsQueries.channelSums`), but the crash/OOM *counts* on
  the overview and per-app cards are aggregated across both channels. Split the
  counts so beta noise never reads as production regressions.

- **Per-version adoption % and true release date.** The mockup shows
  "62% adoption · shipped 3d ago". Debris stores no install/active-session
  denominator and no release date; the closest proxy is a version's `firstSeen`
  (min `received_on`). Needs an adoption denominator and a release-date source
  (e.g. an explicit release marker) before it can be shown.

- **Crash-free *users* and distinct-users-per-group.** *Privacy tension —
  needs an explicit decision.* Both require a per-user / per-device identity
  that Debris **deliberately never collects** (day-coarse timestamps, no user
  key; see `DESIGN-PROMPT.md` "Privacy properties"). The design's
  "crash-free users 99.2%" and group "Users" column are therefore rendered as
  em-dash placeholders. Implementing them means either a privacy-preserving
  cohort/aggregate approach or an explicit decision to collect a rotating
  device token — do not add user identity without that decision.

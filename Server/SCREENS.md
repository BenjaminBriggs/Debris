# Dashboard screens

Living documentation of the shipped dashboard — what each screen shows and
how the navigation fits together. It describes what *is*, verified by the
tests in `Tests/AppTests`; when a screen changes, this file changes in the
same commit.

Every screen is server-rendered Leaf, zero JavaScript, no external assets,
inline SVG for charts. All screens except sign-in require an OIDC session;
all state-changing actions are CSRF-protected POST forms. Client-submitted
strings (versions, breadcrumb messages, termination reasons, non-fatal
messages/context) are always HTML-escaped. Admin-only surfaces (access list,
Ops, app registration, key rotation, symbol upload, sampling, release dates)
hide their controls from members and 403 the POSTs.

Global display rules:

- A missing rate renders an em dash with a quiet caption — never 0%/100%.
- Under install-cohort sampling, counts are estimates scaled by 1/rate
  (rates and ratios need no correction).
- Distinct-user counts and signature-scoped breakdown buckets below the
  k-suppression floor render `<5`, never exact (privacy).
- All dates are day-coarse; breadcrumb times are offsets from session start.

Visual language (all in `Public/styles.css` tokens, light and dark):

- **Type** — Bricolage Grotesque for headings and figures, Hanken Grotesk
  for everything else (its digits are tabular, so tables line up without a
  mono face), JetBrains Mono only for code: stack frames, signatures, bundle
  IDs, CLI commands. Labels are sentence case.
- **Tone** — crash-free rates are tinted green ≥ 99.5%, amber ≥ 98%, red
  below, everywhere they appear; text uses the darker `-ink` variant of each
  tone for contrast. Open is the quiet default state; only `regressed`
  shouts.
- **Ledger** — headline figures sit in one ruled strip rather than separate
  tiles.
- **Debris field** — the diagnostics-per-day chart stacks fragments (each
  worth a round number of reports, keyed under the chart), with a remainder
  as a tilted shard on top; today's column is outlined because it is still
  filling.

## Navigation

The nav is **app-first**: there is no app selector control — the all-apps
Overview *is* the app switcher, and the tab row changes with context.

```
no app in context:   [logo]  Overview                                    More ⌄   email · Logout
app in context:      [logo]  Overview  ┃ ◆ App Name │ Crashes  Releases ┃ More ⌄   email · Logout
                                        └───────── app pill ───────────┘
```

- **Overview** always links to `/dashboard`, the all-apps view. Its active
  treatment is a bottom underline sitting on the bar's own border — the
  only underline in the nav.
- **The app pill** appears once an app is in context (`?app=<id>` rides the
  URLs; there is no session-stored selection): a bordered rounded group
  holding the **app name** (bold, with a leading teal fragment — a tilted
  square from the wordmark — that always marks app context), a hairline divider, then **Crashes** and **Releases**.
  Items inside the pill mark active with teal text + weight, never an
  underline — everything inside the pill is "this app", Overview outside
  it is "all apps".
- **App name** links to the app's overview; teal when that screen is open.
- **Crashes** links to the app's **groups list** (`/dashboard/groups?app=`)
  — groups are the unit of triage; the raw crash list is one click further
  ("See every crash" on the groups page). Active on the groups list/detail
  and crashes list/detail.
- **Releases** links to the app's versions page
  (`/dashboard/apps/<id>/versions`). Active there and on the metrics page.
- **More** (with a drawn chevron) sits in the right cluster before the email: a zero-JS
  `details`/`summary` menu holding the secondary screens — Digest, Apps,
  Access, Ops. Its summary goes bold-ink while one of them is open.
- **email · Logout** far right. Logout stays a CSRF-checked POST, styled
  as a link.

Scope rules: Crashes, Groups, and Releases are **single-app screens**. With
exactly one registered app they auto-scope to it; on a multi-app server an
unscoped URL 303s to the Overview to pick an app. Detail pages carry the app
context (`?app=`) through every link — lists, pagination, breadcrumb trails,
the crash page's group link — so the nav never loses the app.

## Sign-in / auth error — `/dashboard/login`, `/dashboard/auth/callback`

Redirects to the configured OIDC issuer (dex in dev); no local form. The
page renders only in failure states: provider error, access denied (email
not on the DB access list), unverified email, or missing OIDC configuration
(503). On a fresh install with an empty access list, the first signed-in
identity claims admin.

## Overview (all apps) — `/dashboard`

The landing page and the app switcher.

Shows: a **fleet ledger** of four figures — fleet crash-free sessions
(production session sums weighted across every app, tinted by the traffic
thresholds), diagnostics (30 days), open groups, regressed count — then the
**Apps** list, one row per app in a single card (paginated at 50), each a
four-column grid:

- **identity** — name, a `version latest` pill (teal; grey before the app
  has signal), a red `regressed n` badge when the latest release brought a
  group back, bundle id, and "N diagnostics, shipped 3d ago" (release
  marker; falls back to the registration date).
- **crash-free sessions** — the app-wide production rate at display size,
  tinted green ≥ 99.5% / amber ≥ 98% / red below, with the TestFlight rate
  and production session count as separate labeled figures — beta never
  blends into the headline.
- **reports, 30 days** — a sparkline tinted by direction (climbing orange /
  falling green / steady and new neutral), captioned "Climbing, 2,190
  total". No arrowhead: it followed the last day's slope and could point
  up beside "falling".
- **counts** — production crashes (red ink while regressed), OOMs, open
  groups.

An app with neither sessions nor reports collapses the last three columns
into a "no session metrics yet" explainer. The whole row links to the
app's overview. Below the list: the fleet **diagnostics-per-day** debris
field under a Climbing/Steady/Falling/New headline and a "5,921 reports in
the last 30 days, up 6% week on week" caption.

Every trend word on every page follows one rule (`Trend`): the last 7
complete days against the 7 before — today is still filling, so it's left
out. Climbing at +25%, falling at −20%. **New** (neutral) when the subject
wasn't observed for both weeks: an app registered, or a group first seen,
less than 14 days ago — never "climbing" for want of a baseline.

## Overview (single app) — `/dashboard?app=<id>`

The app's home; where selecting a card lands.

Shows: **hero** — production crash-free session rate at display size,
tinted by threshold with a word verdict beside it (Healthy / Watch / Below
target), then crash-free users, TestFlight rate, and total diagnostics; a
**latest release card** (version, regressed badge, that version's *own*
production crash-free rate from its termination sums — a dash for a
TestFlight-only build — device-share adoption, "shipped Nd ago" from the
release marker, link to Releases); a **ledger** (crashes, out-of-memory reports, open
groups, production sessions — production counts with a "Plus n on
TestFlight" caption, never blended); the **diagnostics-per-day** debris
field with the same trend headline as the fleet page; **top crash groups**
for this app (direction-tinted trend sparkline, k-floored users column, a
"View all groups" link, links carrying the app scope); then **by-kind bars**
(each bar tinted like its kind badge), **OS-major / app-version donuts**
with the total in the hole, and an uncapped full-OS-version breakdown.

## Crashes (groups list) — `/dashboard/groups?app=<id>`

The nav's "Crashes" destination: the app's crash groups, one row per
signature.

Shows: state filter (open+regressed default / all / open / regressed /
resolved / ignored), **free-text search** (`?q=` over termination reasons,
exception names, non-fatal messages/keys, and stack binary names — a group
matches when any member report matches; signatures are deliberately not
searchable), a "See every crash" link, and a **CSV export** honoring the
current filters. Rows: title (sample summary), kind and state badges,
**assignee**, 30-day trend sparkline with direction label, estimated count,
distinct users (k-floored, em dash for pre-token clients), versions,
first/last seen. Resolved and ignored rows render dimmed so open work reads
first. Paginated at 50.

## All crashes — `/dashboard/crashes?app=<id>`

Individual diagnostics, newest first, keyset-paginated on
`(received_on, id)`.

Shows: filters for kind, version, device model, and channel (production
deliberately includes reports with no channel flag), the same free-text
search, a by-kind chart (tinted per kind), and rows of summary / kind badge / version / OS /
device / received date. Filter and search state rides the pagination links.

## Crash detail — `/dashboard/crashes/<id>`

Shows: **Details card** — app version/build (TestFlight badge), platform +
OS, device, received date, day-coarse window, termination reason and
category, and the structured exception rows where applicable: signal (name
+ number), exception type, exception code (hex; > 2^63 codes survive), ObjC
exception name/class, hang and launch durations, Low Power Mode, VM region,
and a link to the crash's group (app-scoped). **Context card** for
developer-set non-fatal pairs. **Breadcrumbs** with humanized pacing
("1h 2m 3s", the delta since the previous crumb, sub-10s keeps a decimal)
and the last crumb before termination badged. **Call stacks** — frames
numbered from 0 as in a crash log, lazily
symbolicated (cached per crash; any symbol upload invalidates), resolved
symbols beside raw `binary + offset`, plus a callout naming exactly which of
this build's binaries lack symbol maps, and a **Download JSON** link
(`/dashboard/crashes/<id>/diagnostic.json`, an attachment named
`crash-<id>.json`) with the `debris-symbols symbolicate` command that names
the frames from the build's archive on the developer's machine. Collapsed
**raw diagnostic JSON**.

## Group detail — `/dashboard/groups/<signature>?app=<id>`

Scoped to the app in context: counts, charts, sample, and occurrences all
filter to it. Unscoped deep links resolve the signature's only app; a
signature genuinely spanning apps falls back to the cross-app view so old
bookmarks keep working.

Shows: title with state badge, occurrence count and signature; **triage card** — read-only
assignee / issue link (validated https, plain anchor) / notes when set, and
the Resolve form (fixed-in version, assignee, issue URL, notes) plus Ignore
and Reopen. Resolving without a version means resolved for good; the ingest
regression flip preserves the workflow fields. **Sample call stack** of the
most recent occurrence (symbolicated, linked to its full detail) — directly
under triage, since it's what a fix starts from. **By app version / OS /
device charts**, k-floored. **Recent occurrences** table (received date as
the link, then version / OS / device), paginated, app scope carried.

## Releases (versions) — `/dashboard/apps/<id>/versions`

The nav's "Releases" destination. Per `(version, build)` rows, newest
last-seen first, paginated: a **channel** column from the SDK flag on each
report (a version shows only TestFlight while it's beta-only and gains Prod
once App Store builds report in), crashes, OOMs (counted separately), hangs,
distinct groups, groups that first appeared in that version, adoption
(device share of distinct production tokens), release date (stamped by the
first `debris-symbols` upload or set manually — admin form), and **symbols
coverage** (uploaded binary count, or a "no maps" badge). The latest
release carries a teal `latest` pill; a TestFlight-only version carries a
purple `beta` pill instead, and its bar on the reports-by-version chart
takes the same purple. Crash counts link into the app-scoped crashes list;
CSV export; link to the performance metrics page.

## Metrics — `/dashboard/apps/<id>/metrics`

"Performance metrics": daily MetricKit families with an optional version
filter. Shows a ledger of the production crash-free session rate (tinted by
threshold) and out-of-memory terminations (MetricKit's counts — not the
overview's OOM diagnostic reports, which is why the labels differ), then histograms in two sections — Responsiveness
(hang time, resume time) and Launch (time to first draw, prewarmed first
draw, extended launch), each captioned with its unit — and Terminations
(foreground/background bars with counts).

## Digest — `/dashboard/digest` (More)

"What changed since last Monday": per app, the last 7 complete days
(today−7…today−1; today is still filling) vs the 7 before —
report counts, production crash-free rate per window, groups first seen this
week (from the group's first report ever, not version attribution),
currently regressed groups, and the top 5 fastest-growing groups (week-over-week delta,
gated on a climbing trend), linked into the app-scoped group pages.

## Apps — `/dashboard/apps` (More)

App management. Shows per app: report count, registration date, links to
Releases/Metrics/Overview, **wire-schema rejection warnings** (fielded
builds whose submissions the server 422s), uploaded symbol maps, and the
admin controls: sampling percent, **Rotate key** (ingest `dbr_…`),
**Rotate symbols key** (CI-side `dbrs_…`), and a **symbols upload** form
accepting `debris-symbols --output` JSON. Registration form (admin) at the
top. Keys and the generated `DebrisConfig.plist` are shown **once** on a
dedicated page — storage holds digests only.

## Access — `/dashboard/access` (More, admin)

The DB-backed access list: full addresses or `@domain` entries, each admin
or member. Changes apply immediately; the last admin entry cannot be
removed.

## Ops — `/dashboard/ops` (More, admin)

Operational state that otherwise lives only in logs: the last retention
purge's outcome (day-coarse date, per-purge counts, failure text when it
failed — a nightly-failing purge is a retention-promise incident), the
configured retention window and ingest quota, and the **admin activity**
audit table (actor, action, target, day-coarse date; latest 200).

## CSV exports

`/dashboard/groups.csv` (honors state/app/search filters),
`/dashboard/reports-per-day.csv`, `/dashboard/apps/<id>/versions.csv` —
session-gated, day-coarse aggregates only: no install tokens, no row-level
payloads, no sample pointers. Formula-triggering characters are neutralized
for spreadsheets.

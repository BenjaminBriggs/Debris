# Dashboard Screens

Every screen is server-rendered Leaf, zero JavaScript, no external assets,
inline SVG for charts. All screens except sign-in require an OIDC session;
all state-changing actions are CSRF-protected POST forms. Client-submitted
strings (versions, breadcrumb messages, termination reasons, non-fatal
messages/context) are always HTML-escaped. Admin-only surfaces (access
list, app registration, key rotation, sampling, release dates) hide their
controls from members and 403 the POSTs.

Counts follow two global rules: a missing rate renders an em dash with a
quiet caption, never 0%/100%; and under install-cohort sampling, counts are
estimates scaled by 1/rate (rates and ratios need no correction).

## Sign-in / auth error — `/dashboard/login`, `/dashboard/auth/callback`
Redirects to the configured OIDC issuer (Dex in dev); no local form. The
page renders only in failure states.
Shows: provider error or access-denied message (email not on the DB access
list, unverified email, missing OIDC configuration → 503 explanation). On a
fresh install with an empty access list, the first signed-in identity
claims admin.

## Overview (fleet) — `/dashboard`
Landing page; fleet health first, crash-free sessions leading.
Shows: **hero card** — fleet crash-free session rate (production, weighted,
30 days) with crash-free users (distinct production install tokens with no
crash/OOM ÷ active tokens), total reports, open groups, and regressed
counts; **latest release table** (each app's most recently seen version by
last-seen date, dotted-numeric tie-break, with per-channel crash-free
rates, production crash/OOM counts with a muted `+n` for TestFlight, and a
red **regressed** badge); **reports-per-day** SVG area chart with a
climbing/steady/falling trend headline; **OS and app version donuts**;
**app health table** (one row per app, paginated at 50: per-channel rates
and session counts, channel-split crash/OOM counts, open groups, and a
30-day sparkline with trend label); **top crash groups** with trend
sparkline, count, and distinct users. All stats load as one grouped query
per family (no per-app queries). Signed-in email + logout in the header;
the nav carries an app selector (all screens).

## Overview (single app) — `/dashboard?app=<id>`
The nav selector's target; everything above scoped to one app.
Shows: crash-free sessions hero with crash-free users, TestFlight rate, and
diagnostics count; **latest release card** with adoption (device share of
distinct production tokens, 30 days) and "shipped Nd ago" from the release
marker; stat tiles (crashes and OOMs — production, with TestFlight
captioned — open groups, prod sessions); per-day chart; kind/OS/version
donuts; top groups with trend and users.

## Crashes — `/dashboard/crashes`
Filterable list of individual diagnostics, newest first, **keyset
paginated** (cursor on `(received_on, id)` in `after`/`before` parameters —
no page numbers; malformed cursors fall back to the first page).
Shows per row: summary (exception/signal, or the non-fatal message), kind
badge, app version, OS version, device model, received date.
Controls: filter by kind (including `nonFatal`), app version, and channel
(all / production / TestFlight — production includes reports with no
channel flag); Newer/Older links round-trip the filters.

## Crash detail — `/dashboard/crashes/:id`
Everything about one diagnostic.
Shows: full metadata (versions, OS, device model, day-coarse reporting
window, channel); exception type/code/signal, termination reason/category,
ObjC exception name/class, hang/launch durations where applicable; a
**Context** card for non-fatals (developer-set key/value pairs); the call
stack per thread with the attributed thread marked — frames render as
`binary + offset`, with symbol names resolved when a matching symbol map is
uploaded; **breadcrumbs** (`+offset s message`, oldest first) when the
report carries a trail; link to its group; collapsible raw diagnostic JSON.

## Groups — `/dashboard/groups`
Crash groups (same signature = same failure), paginated.
Shows per row: title, kind badge, state badge (open / resolved / ignored /
regressed), **trend** (30-day sparkline + climbing/steady/falling label),
occurrence count, **users** (distinct install tokens, 30 days; em dash for
pre-token clients), affected version count, first/last seen dates.
Controls: state filter (default hides resolved + ignored); pagination.

## Group detail — `/dashboard/groups/:signature`
One failure across all its occurrences, plus triage.
Shows: state badge with resolved-in version when set, notes; sample crash's
call stack; version and OS breakdown charts; paginated occurrence list.
Actions: Resolve (prefills current version), Ignore, Reopen, save notes —
all POST forms. A resolved group automatically flips to **regressed** when
the signature reappears in a strictly newer app version (checked at ingest).

## Apps — `/dashboard/apps`
Registered apps and their integration material; registration lives here
(the CLI commands remain for scripted setups, sharing the same code path).
Shows per app: name, bundle ID, diagnostics count, registered date, links
to versions/metrics/overview, uploaded symbol maps (version, binary count,
upload date).
Actions (admin): **Register an app** form (trimmed, non-empty, duplicate
bundle IDs rejected with a friendly re-render); per-app **Rotate key**
(single click, inline warning — the old key dies immediately); per-app
**Sampling %** (install-cohort rate baked into newly issued plists, for
large fleets). Keys are stored hashed: registering or rotating renders the
**show-once key page** instead of a redirect.

## Key shown once — response of register / rotate-key
The only place the plaintext API key and `DebrisConfig.plist` ever appear.
Shows: the key, a `data:` URI plist download (no regenerable endpoint —
keys are hashed at rest), and a shown-once warning; back link to Apps.

## Versions — `/dashboard/apps/:id/versions`
Release-centric health comparison for one app.
Shows per version (latest first, paginated): version + build, **adoption**
(device share of distinct production tokens, 30 days), **released** (from
the release marker — stamped by the first `debris-symbols` upload or set
manually), crash count, hang count, distinct group count, **new** group
count, first/last seen dates; rows link to the crashes list pre-filtered.
Actions (admin): **Set release date** form (version + date; overrides the
symbols stamp and is never clawed back by re-uploads).

## Metrics — `/dashboard/apps/:id/metrics`
Performance/stability aggregates from daily `metricReports`, over the last
30 days, optionally filtered to one app version (the metric environment
reports the *latest* version in the window, so per-version attribution is
approximate).
Shows: **crash-free session rate** headline (foreground normal vs abnormal
terminations only); OOM termination count; SVG histograms with per-bucket
second-range labels for hang time, resume time, time to first draw,
optimized first draw, and extended launch (bucket counts merged across
reports server-side); foreground and background termination counts as bar
charts plus full tables by cause.

## Access — `/dashboard/access` (admin)
Who can sign in, and as what role (the DB access list that replaced
`DASHBOARD_ALLOWED_EMAILS`).
Shows: entries (full address or `@domain.com`; an address entry wins over
its domain) with role badge and added date.
Actions: add entry (email/domain + admin/member role, validated,
duplicates rejected), remove entry (immediate — the user's session ends on
their next request; the last admin entry cannot be removed).

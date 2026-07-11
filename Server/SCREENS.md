# Dashboard Screens

Every screen is server-rendered Leaf, zero JavaScript, no external assets,
inline SVG for charts. All screens except sign-in require an OIDC session;
all state-changing actions are CSRF-protected POST forms. Client-submitted
strings (versions, breadcrumb messages, termination reasons) are always
HTML-escaped.

## Sign-in / auth error — `/dashboard/login`, `/dashboard/auth/callback`
Redirects to the configured OIDC issuer (Dex in dev); no local form. The
page renders only in failure states.
Shows: provider error or access-denied message (email not on the allowlist,
unverified email, missing OIDC configuration → 503 explanation).

## Overview — `/dashboard`
Landing page; per-app health first, crash-free sessions leading.
Shows: **App health table** (one row per registered app, sorted by name,
paginated at 50): 30-day crash-free session rate and session count split
into **Production and TestFlight columns** (from daily metric reports;
reports without a channel flag count as Production — footnoted; a missing
denominator renders an em dash with a quiet caption, never 0%/100%), crash
and OOM counts (30 days), open + regressed group count, app name linking
to the app's metrics page. **Latest release table**: each app's most
recently seen version (by last-seen date across crash and metric reports,
dotted-numeric version tie-break on same-day dates — so 10.0 outranks 9.9,
matching regression detection) with that version's own 30-day
Production/TestFlight crash-free rates where metric rows carry the version
(attribution is approximate, as on the Metrics page), its crash/OOM
counts, and a red **regressed** badge with a count when a resolved group
reappeared in it; version links to the app's versions page. Below the
tables: diagnostics-per-day SVG chart (last 30 days) and top crash groups
by occurrence with links. The former all-time total, count-by-kind chart,
and stat tiles were dropped: per-app rates lead per the
information-hierarchy rules, and kind breakdowns live in the Crashes
filter. All stats load as one grouped query per family (no per-app
queries). Signed-in email + logout in the header (all screens).

## Crashes — `/dashboard/crashes`
Filterable, paginated list of individual diagnostics, newest first.
Shows per row: received date, kind badge, app, app version + build,
OS version, device model, exception/signal summary, link to detail.
Controls: filter by kind, by app version, and by channel (all /
production / TestFlight — production includes reports that carry no
channel flag); page next/previous. Filters round-trip through the
pagination links.

## Crash detail — `/dashboard/crashes/:id`
Everything about one diagnostic.
Shows: full metadata (app, bundle ID, versions, OS, device model,
architecture, day-coarse reporting window); exception type/code/signal,
termination reason, ObjC exception name/class, hang/launch durations where
applicable; the call stack per thread with the attributed thread marked —
frames render as `binary + offset`, with symbol names resolved when a
matching symbol map is uploaded; **breadcrumbs** section (`+offset s
message`, oldest first) when the crash carries a trail; link to its group;
collapsible raw diagnostic JSON.

## Groups — `/dashboard/groups`
Crash groups (same signature = same failure), paginated.
Shows per row: state badge (open / resolved / ignored / regressed),
occurrence count, affected app + versions range, first/last seen dates,
top frame summary, link to detail.
Controls: state filter (default hides resolved + ignored); pagination.

## Group detail — `/dashboard/groups/:signature`
One failure across all its occurrences, plus triage.
Shows: state badge with resolved-in version when set, notes; sample crash's
call stack; paginated occurrence list (date, version, OS, device, link to
each crash detail).
Actions: Resolve (prefills current version), Ignore, Reopen, save notes —
all POST forms. A resolved group automatically flips to **regressed** when
the signature reappears in a newer app version.

## Apps — `/dashboard/apps`
Registered apps and their integration material; registration lives here
(the CLI commands remain for scripted setups, sharing the same code path).
Shows per app: name, bundle ID, report count, created date;
`DebrisConfig.plist` download (endpoint URL, API key, collect kinds);
uploaded symbol maps (app version, binary count, upload date); link to the
app's versions page.
Actions: **Register an app** form (name + bundle ID, trimmed and
non-empty, duplicate bundle IDs rejected with a friendly re-render that
preserves the inputs); per-app **Rotate key** — a single click, no
confirmation, with an inline warning that the old key stops working
immediately and the plist must be re-downloaded. Both are CSRF-protected
POSTs; success returns to this page where the new plist link is ready.

## Versions — `/dashboard/apps/:id/versions`
Release-centric health comparison for one app.
Shows per version (latest first, paginated): app version + build, crash
count, hang count, distinct group count, **new** group count (signatures
first seen in that version), first/last seen dates; each row links to the
crashes list pre-filtered to that version. Crash-free rate lives on the
Metrics page — it comes from Apple's daily termination aggregates, not a
launch ping.

## Metrics — `/dashboard/apps/:id/metrics`
Performance/stability aggregates from daily `metricReports` (roadmap #2),
over the last 30 days, optionally filtered to one app version (the metric
environment reports the *latest* version in the window, so per-version
attribution is approximate).
Shows: **crash-free session rate** headline (foreground normal vs abnormal
terminations only — a "session" is foreground use; nil-safe: renders a dash
until there is a denominator); OOM termination count (memory-limit,
foreground + background); SVG histograms with per-bucket second-range
labels for hang time, application resume time, time to first draw,
optimized time to first draw, and extended launch (bucket counts merged
across reports server-side); foreground and background termination counts
as bar charts plus full tables by cause. Zero JS, all server-rendered SVG.

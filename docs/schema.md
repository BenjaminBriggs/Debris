# The database

What each of DebrisServer's tables holds, for anyone who wants to read them
directly: a report of your own, a warehouse import, or Debris run without
its dashboard.

Read only. Triage, limits and deletion depend on changes that the server
makes together. Connect as a role with nothing but `SELECT`, and remember
that a copy you take is a copy retention can't reach: delete it on the same
schedule, and never join on anything that would tie one install token to
another.

The tables are not a frozen interface. A release may add tables and columns
at any time; the [changelog](../CHANGELOG.md) says when one is renamed or
removed, which only happens in a release that doesn't need the old name
while it is being rolled out. The [wire contract](../Spec/README.md) is the
interface that is versioned.

## Conventions

- Every date is a UTC day, as a `date`. Two columns hold a time of day:
  `summary_state.refreshed_at` and `dashboard_access.created_on`. Both are
  about the server or your team, not about anyone's phone.
- `received_on` is the day a report arrived. `window_start` is the day it is
  about, which is usually one to a few days earlier.
- `is_testflight_app` is null when the phone didn't know. Treat that as
  production, as the dashboard does.
- A report from a sampled device carries its `sample_rate`. Count it as
  `1 / sample_rate` devices; null means 1. `weight` columns have that applied
  already. They are fractions, so round after adding up.
- `install_token` changes on the phone every 30 days. Counting distinct ones
  over more than 30 days counts some devices twice.

## Reports

| Table | One row per | Notes |
|---|---|---|
| `crash_reports` | diagnostic: crash, hang, memory or other exception, slow launch, non-fatal | Unique on `(app_id, client_report_id, diagnostic_index)`. `signature` names its group. `diagnostic_raw` is the whole diagnostic with its call stack, as [`Diagnostic`](../Spec/openapi.yaml) describes. `stack_omitted` means the stack wasn't kept (`STACKS_PER_GROUP_PER_DAY`). |
| `metrics_reports` | device and day of use | Unique on `(app_id, client_report_id)`. `payload` is `MetricsPayload`. Deleted after `METRICS_RAW_DAYS`, so read totals from the summaries. |

## Daily summaries

Built from the reports by the process with the `jobs` role, each day once it
has ended and today as reports arrive. `summary_days.closed` is true for a
day whose figures are final.

| Table | One row per | Figures |
|---|---|---|
| `metrics_daily` | app, day, app version, channel | Reports, sessions, sessions that crashed, and every exit count by cause (`fg_` in the foreground, `bg_` in the background) |
| `histogram_daily` | the same, and histogram (`family`) and bucket | `count` in the bucket from `lower` to `upper` |
| `group_daily` | app, day, group, kind, version, build, channel | Reports, and their weight. `signature` is `''` for a report with no group |
| `environment_daily` | app, day, and OS version or device model (`dimension`) | Weight of its diagnostics |
| `crash_groups` | app and group | Totals over the reports kept, first and last day seen, versions, users in the last 30 days, and a report to open as the example |
| `group_terms` | app, group and text | The texts a search finds the group by |
| `install_tokens` | app and install token seen in the last 30 days | The last day it sent metrics and the last day it crashed, the weight of each, and its newest version. Nothing a report doesn't hold; deleted 30 days after it was last seen |
| `app_users`, `version_users` | app, or app and version | Devices in the last 30 days counted from those tokens, weighted; `crashed` is how many of them crashed |
| `summary_days` | day | Whether it is final, and whether its raw metrics are still there |
| `summary_state` | one row | When the last run was and how long it took |

`crash_groups.users` is an estimate and `user_tokens` the number of tokens
behind it. Don't show a count of users when `user_tokens` is under 5: the
dashboard shows "<5".

Crash-free sessions for each version, last 30 days:

```sql
SELECT app_version,
       round(sum(sessions)) AS sessions,
       100 * (1 - sum(crashes) / NULLIF(sum(sessions), 0)) AS crash_free_percent
FROM metrics_daily
WHERE app_id = (SELECT id FROM apps WHERE bundle_id = 'com.example.app')
  AND day > CURRENT_DATE - 30
  AND NOT is_testflight
GROUP BY app_version
ORDER BY sessions DESC;
```

## Everything else

| Table | What it holds |
|---|---|
| `apps` | Name, bundle ID, digests of the two keys (never the keys), sampling rates |
| `group_states` | Triage: state, fixed-in version, notes, assignee, issue link. No row means open |
| `release_markers` | When each version shipped |
| `symbol_maps` | Function names by offset, per binary UUID |
| `ingest_quota_shards` | What each app has stored today, over 16 rows; add them up |
| `ingest_quotas` | The same from before it was spread out. No longer written; its days go with retention |
| `schema_rejections` | Reports refused for a wire version this server doesn't speak |
| `retention_state` | When retention last ran and what it deleted |
| `admin_events` | Who changed what on the dashboard, by day |
| `dashboard_access`, `_fluent_sessions` | Who may sign in, and who has |
| `_fluent_migrations` | Which migrations have run |

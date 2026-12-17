# How Debris Works

The pipeline from a crash on a device to a row on the dashboard, stage by
stage — including where each privacy and reliability property is enforced.

## 1. Collection (MetricKit)

`DebrisReporter.start()` creates one `MetricManager` and consumes its two
async sequences for the app's lifetime:

- `diagnosticReports` — crashes, hangs, CPU/disk-write exceptions, slow
  launches, and OOM terminations. MetricKit persists these on-device and
  delivers them on a launch *after* the incident, typically the next day.
- `metricReports` — one aggregate payload per device per day of use:
  launch/resume/hang histograms, hitch rates, and termination counts.

There are no signal handlers and no crash-time code: if MetricKit didn't see
it, Debris doesn't report it. This is a deliberate trade — data that is
day-delayed but trustworthy, with zero runtime risk. The one exception is
non-fatals: `capture(_:key:context:)` is an explicit developer API call that
records a synthetic stack (return addresses resolved to binary + offset via
`dladdr`, no symbol names) at the call site.

## 2. Mapping (privacy boundary)

`DiagnosticMapper` and `MetricsMapper` convert MetricKit's types to the wire
structs in `DebrisModels` — struct to struct, so Apple's key names never
reach the wire. This is where exclusions are enforced: the mappers never
read `regionFormat`, `pid`, `signpostData`, `states`, or NSException
message strings, and the wire types have no fields to smuggle them in. See
<doc:DataInventory>.

Breadcrumbs attach here: crashes and OOMs get the *previous* session's
trail (the delivery is a launch late); non-fatals get the *current*
session's (they happen mid-session).

Mapping also trims every call-stack tree to the limits shared with the
server (`CallStackTree.Limits`: 200 frames deep, keeping the innermost; 10,000
frames; 256 threads), drops MetricKit's absolute frame addresses (only the
binary UUID and offset into `__TEXT` are kept), keeps only the summary line
of the VM region description with large addresses redacted, and truncates
the reporting window to UTC midnights.

## 3. Identity and sampling (queue time)

Each queued report is stamped with the install token and, when sampling is
on, the sampling rate. The token is a random, app-scoped UUID rotated every
30 days with the old value destroyed — the linkability cap lives in this
SDK's code, where it is verifiable, not in server policy. While the token
file can't be read (data protection before the first unlock), stamping
waits rather than minting a throwaway token.

Sampling (`sample_rate` in the plist) is decided per install per epoch:
the install rolls once, and while `roll < rate` it reports everything;
otherwise it queues nothing at all. The roll re-happens at each token
rotation, so no install is silently excluded forever, and each report
carries the rate it was sampled under so the server can scale counts even
across rate changes.

Daily metrics can have a lower rate of their own (`metrics_sample_rate`),
decided by the same roll: every install that sends metrics also sends its
crashes. A large app keeps every crash this way and takes metrics from a
share of its installs, which measures them as well.

## 4. Queueing (disk)

Reports persist as one JSON file each under Application Support (in a
per-app `Debris/<bundle id>/` directory on macOS) — diagnostics capped at
100 pending and 20 MB, metrics at 30 (~a month offline) and 2 MB, oldest
evicted first. The client-generated `reportID` is stored with the file, so
retries reuse it and the server can deduplicate. A file that can't be read
is left alone (it may just be locked until the first unlock); only one that
reads but fails to decode is deleted.

## 5. Upload (batched, throttled)

A drain is attempted at `start()`, on foreground, and after each MetricKit
delivery — but runs only when the last completed drain is older than
`upload_interval` (default: daily), and not while backing off after a
transient failure. A drain sends the oldest install-token epoch pending —
diagnostics and metrics to their own endpoints, in batches of at most 50
reports and 4 MB — and leaves any other epoch for a later drain, so two
tokens never upload back to back. A report saved while a drain runs goes
out in that drain.

Daily metrics wait a random time, up to `metrics_upload_spread` seconds
(default 300), so a push notification that opens an app on a million phones
doesn't bring all their metrics in the same minute. Diagnostics never wait.
The wait is persisted: an app closed before it ends sends the metrics the
next time it opens. Until that upload has been tried, no report from a later
token epoch is sent.

Requests use a session with no cookie jar or
cache, never follow redirects, and carry a fixed `User-Agent` and
`Accept-Language`. Opting out stops the drain before its next request. The
outcome contract:

- 2xx with the server's `{accepted, duplicates}` body — accepted
  (duplicates count as accepted): pending files deleted. A 2xx without
  that body (a captive portal) is transient.
- 408 / 429 / 5xx / network error — transient: files kept, up to 3
  attempts per drain. Automatic drains then wait for the server's
  `Retry-After` (a value over 30 s ends the drain at once; capped at a day)
  or a backoff that doubles from one minute, whichever is longer. The wait
  is persisted, so relaunching doesn't skip it.
- 413 — the batch is halved and retried; a single report still too large
  is deleted.
- 400 / 422 — the batch is bisected so only the report(s) the server can
  never accept are deleted.
- 400 / 413 / 422 without the server's `{error, reason}` body — something
  in front of the server answered, such as a proxy with a smaller body
  limit. The batch is still split, but nothing is deleted: the first report
  refused alone moves to the back of the queue, and the next attempt waits a
  full interval.
- 3xx / 401 / 403 / other 4xx — refused, a configuration problem: files
  kept for a fixed configuration, the rejection recorded for the debug UI,
  and the next attempt waits a full interval.

## 6. Ingest (server)

`POST /api/v1/reports` and `/api/v1/metrics` authenticate via `X-API-Key`
(stored hashed; the key only submits for its own bundle ID), validate
developer-set fields against caps (breadcrumbs, non-fatal message/key/
context, sampling rate), and insert rows transactionally with
`ON CONFLICT DO NOTHING` on the client `reportID` — a retried batch is
idempotent. Client IPs are never read or logged; `received_on` is a DATE.

## 7. Grouping and triage

Each diagnostic gets a deterministic signature at ingest (shared
`CrashSignature`, testable in both repos): SHA-256 over the kind, exception
identity, and the top 8 frames of the attributed stack — or, for
non-fatals, over the developer key (else the message). Same signature =
same group. Triage state (resolve / ignore / notes) is an overlay; a
resolved signature reappearing in a strictly newer version flips to
**regressed** during ingest.

## 8. Dashboard

Server-rendered, zero JavaScript, no external requests. Everything is
day-coarse. Counts under sampling are scaled estimates (each row weighted
by 1/its rate); rates and ratios need no correction because numerator and
denominator sample together. "Users" figures are distinct install tokens
over 30 days; adoption is a version's share of distinct production devices;
release dates come from the first symbol upload or a manual dashboard entry.

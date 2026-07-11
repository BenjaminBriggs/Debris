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

## 3. Identity and sampling (queue time)

Each queued report is stamped with the install token and, when sampling is
on, the sampling rate. The token is a random, app-scoped UUID rotated every
30 days with the old value destroyed — the linkability cap lives in this
SDK's code, where it is verifiable, not in server policy.

Sampling (`sample_rate` in the plist) is decided per install per epoch:
the install rolls once, and while `roll < rate` it reports everything;
otherwise it queues nothing at all. The roll re-happens at each token
rotation, so no install is silently excluded forever, and each report
carries the rate it was sampled under so the server can scale counts even
across rate changes.

## 4. Queueing (disk)

Reports persist as one JSON file each under Application Support —
diagnostics capped at 100 pending, metrics at 30 (~a month offline). The
client-generated `reportID` is stored with the file, so retries reuse it and
the server can deduplicate.

## 5. Upload (batched, throttled)

A drain is attempted at `start()`, on foreground, and after each MetricKit
delivery — but runs only when the last *successful* upload is older than
`upload_interval` (default: daily). A drain sends everything pending in
batches of up to 50 reports per request, diagnostics and metrics to their
own endpoints. The outcome contract:

- 2xx — accepted (duplicates count as accepted): pending files deleted.
- 429 / 5xx / network error — transient: files kept, retried on a later
  drain (up to 3 attempts per drain).
- other 4xx — permanently rejected: files deleted; retrying can't help.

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

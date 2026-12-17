# Your own backend

The Debris SDK doesn't need DebrisServer. It posts JSON to two URLs and
reads the status codes, so any service that meets the
[wire contract](../Spec/openapi.yaml) can receive its reports: a function
that writes them to your warehouse, a route in an existing API, or a
forwarder to the tools you already use. DebrisServer is one such backend,
with a dashboard on top; you can run it, run its ingest without looking at
its dashboard, or write your own.

This page covers what the schema can't: how to answer so no report is lost
or double-counted, what arrives and when, and the privacy promises Debris
makes to the people whose devices report, which a backend has to keep.

## What to implement

| Endpoint | Needed for |
|---|---|
| `POST /api/v1/reports` | Diagnostics: crashes, hangs, exceptions, slow launches, non-fatals. |
| `POST /api/v1/metrics` | Daily performance metrics. The SDK derives this URL from the reports URL, replacing its last path component with `metrics`. |
| `POST /api/v1/symbols` | Optional: only if you symbolicate stack frames. Called by `debris-symbols` from CI, never by apps. |

Point the SDK at the reports URL with `endpoint_url` in the app's
`DebrisConfig.plist`, and give each app an ingest key for `api_key`. The
SDK sends that key in `X-API-Key`. It ships inside every copy of the app,
so it is public: it says which app a report claims to be from and proves
nothing about the sender. Refuse a report whose `appBundleID` isn't the
key's app (403), and bound what a key can store per day. DebrisServer
answers 429 past a daily quota of rows and bytes.

The exact paths are a convention, not a requirement: the SDK only needs
the reports URL, with the metrics URL beside it.

## Answering

The SDK decides what to do with a batch from the status code, and deletes
a report only when the body shows the answer is the backend's own. The
table in [openapi.yaml](../Spec/openapi.yaml) has every case; the rules
that matter when writing a backend are these.

- **Acknowledge with a 2xx and `{"accepted": n, "duplicates": m}`.** The
  SDK deletes a batch only when it gets that body. A 2xx with anything
  else, such as a captive portal's page, counts as not delivered, and the
  batch is sent again.
- **Be idempotent.** The SDK sends a batch again whenever it can't be sure
  it arrived, so the same report will reach you more than once. Key each
  diagnostic on `(app, reportID, its index in diagnostics)` and each
  metrics report on `(app, reportID)`. Answer a replay with 2xx, count its
  rows as `duplicates`, and don't charge them to any quota.
- **400 and 422 delete reports, if the body is
  `{"error": true, "reason": "…"}`.** The SDK splits the batch until it
  finds the reports you refuse, then deletes them for good. Use these only
  for a body you will never accept. A problem that may pass, such as a
  database that is down, a deploy in progress or a full queue, must be a
  5xx, 429 or 408, which keep the batch for later.
- **Without that body, a 400, 413 or 422 deletes nothing.** Proxies, CDNs
  and firewalls answer with these codes themselves, and can't speak for
  your backend. The SDK moves the report to the back of its queue and
  sends it again at a later drain, so a backend that leaves the body out is
  sent the same refused report again and again.
- **401, 403 and 3xx keep reports, and stop the upload.** The SDK reads
  them as a configuration problem (a wrong key or URL) and tries again at
  its next interval. It never follows a redirect: that would send the key,
  and for a 307 or 308 the body, wherever `Location` points.
- **`Retry-After` is in seconds.** The SDK waits out up to 30 seconds
  within a request. A longer one ends the upload and delays the next, by
  up to a day. It ignores HTTP dates.
- **Turn uploads away before you're overwhelmed.** Answer 503 with a
  `Retry-After` over 30 seconds, and pick it at random so the phones don't
  all return together. DebrisServer uses 60 to 300. The phones keep their
  reports.
- **Read `schemaVersion` first.** Decode it before the rest of the body,
  and answer 422 to a version you don't support. The SDK deletes those
  reports, so upgrade the backend before shipping an app with a newer SDK.
  [CHANGELOG.md](../CHANGELOG.md) lists the schema each release speaks.
- **Bodies are at most 5 MB.** The SDK keeps a batch to 50 reports and
  about 4 MB. Over your limit, answer 413 with the body above: the SDK
  splits the batch, and a single report still too large is deleted. Give
  any proxy in front a higher limit than your own, so the answer is yours.

## What arrives, and when

- **Late, by days or weeks.** MetricKit delivers a day's diagnostics at the
  app's next launch, the SDK uploads at most once a day by default, and it
  keeps reports through outages and refusals. Count reports by their
  `windowStart`, not by when they arrived, and expect a day's totals to
  keep growing for a while.
- **Day-coarse.** Every date is a UTC midnight. Nothing on the wire is
  finer than a day; store dates, not timestamps.
- **One token epoch per batch.** Each report carries the install token of
  the 30-day epoch it was recorded in. A batch never mixes tokens, and one
  upload never sends two epochs back to back.
- **In bursts.** Phones upload when their app is opened, so a push
  notification brings many at once. The SDK holds daily metrics back for a
  random time up to `metrics_upload_spread` seconds (default 300); crashes
  come straight away.
- **Sampled.** A report with `sampleRate` comes from an install sampled at
  that rate. Weight each row by `1 / sampleRate` to estimate fleet totals.
  Absent means 1. Metrics can have a lower rate than diagnostics from the
  same install, so a device's crashes and its metrics need a weight each.
- **Unsymbolicated.** Frames are a binary UUID and an offset into that
  binary's `__TEXT` segment. To name one, find the symbol map with that
  UUID, take the last symbol whose offset is at or below the frame's, and
  give up at or past `textSectionEnd`. Apple's own binaries have no maps,
  so show their frames as binary name plus offset.

## Privacy duties

Debris tells the people whose devices report that no permanent identifier
leaves the device, and that what does leave can't be tied to them. The SDK
enforces its half: what never leaves the device is listed in the
[Data Inventory](../Sources/Debris/Debris.docc/DataInventory.md). A backend
holds the other half. If yours breaks one of these, Debris's privacy claims
stop being true for your app.

- **Don't read or log client IP addresses**, in the service or in front of
  it: load balancers, proxies and CDNs keep access logs by default. An IP
  address next to an install token identifies a household.
  [Running Debris at any size](scale.md#flood-protection) covers flood
  protection that keeps none, whichever backend is behind it.
- **Never link install tokens.** The token changes every 30 days and the
  old value is destroyed, so reports from different epochs can't be tied
  together. Don't try: no table mapping one token to another, and no
  joining on other fields to the same end.
- **Don't show small counts of devices.** DebrisServer shows any
  distinct-device count under 5 as "<5", so a figure never points at one
  person.
- **Store only the schema's fields.** Decode into types and store those,
  not the raw body, so a modified client can't get anything else stored.
- **Delete on a schedule.** DebrisServer deletes reports after 6 months by
  default (`RETENTION_MONTHS`, at most 24), and backups with them.
- **Keep dates day-coarse.** Record when a report arrived as a date, not a
  time.

[Server/THREAT-MODEL.md](../Server/THREAT-MODEL.md) explains why each of
these matters and how DebrisServer keeps it, test by test.

## Checking a backend

[`Spec/fixtures`](../Spec/fixtures) holds request bodies, valid and
invalid, and `manifest.json` gives the status DebrisServer answers to each.
Post each one to your backend and compare. The valid fixtures are exactly
what the SDK sends, so a backend that accepts them all, and refuses the
invalid ones, speaks the same contract. [Spec/README.md](../Spec/README.md)
shows how.

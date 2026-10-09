# Changelog

Debris follows semantic versioning. Because the server rejects unknown wire
`schemaVersion`s (422) and the SDK deletes permanently rejected reports,
**deploy a DebrisServer that speaks a release's wire schema before shipping
app builds with that release** — the table below records which SDK versions
speak which schema. The dashboard's Apps page shows a per-app counter of
schema-rejected submissions, so an outdated fleet is attributable rather
than silent traffic decay.

| SDK release | Wire schema | Server requirement |
|---|---|---|
| 0.2.0 | 2 | DebrisServer speaking schema 2 |
| 0.1.0 | 1 | DebrisServer speaking schema 1 |

## 0.2.0 (unreleased — tag pending)

Wire schema **2**: typed call-stack tree with deduplicated `binaryInfo`,
environment fields (platform, TestFlight flag, low-power mode), breadcrumbs,
non-fatal events with keys and context, install token + sampling rate.

Each thread's frames travel as a flat pre-order list with a `depth` per
frame, not nested `subFrames` objects — nesting failed to encode past ~250
frames and silently dropped deep crashes. Frames carry no absolute
`address` (only binary UUID + offset into __TEXT). Trees are trimmed to the
shared `CallStackTree.Limits` before queueing, and the server rejects trees
over them.

- Install-cohort sampling (`sample_rate`) and non-fatal `capture(_:key:context:)`.
- 30-day rotating install token for distinct-device counts; rotation is
  client-enforced.
- Upload outcome recorded in status: a rejected upload is never shown as a
  successful one, and rejections are logged.
- User opt-out (`setCollectionEnabled(_:)`) and local purge
  (`purgeLocalData()`).
- `start()` is a deliberate no-op in app extensions.
- visionOS 27 support (diagnostics; daily metrics are unavailable there).
- macOS: Debris's files move from `Application Support/Debris/` to
  `Application Support/Debris/<bundle identifier>/`, so non-sandboxed apps
  no longer share one token, opt-out, and queue. One-time reset on
  upgrade: a Mac app's previously queued reports, upload status, and install
  token are left behind in the old location (a fresh token is minted), and
  a user's opt-out must be set again. Delete the old `Debris/` files if
  desired; nothing reads them.
- `debris-symbols` uploads authenticate with the server's symbols key
  (`dbrs_…`), not the bundled ingest key.

## 0.1.0

Wire schema **1**: initial MetricKit collection (crashes, hangs, memory
exceptions), raw MetricKit call-stack payloads, disk queue, throttled
uploader.

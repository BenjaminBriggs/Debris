# Debris threat model

What each adversary can learn or do, and — the part that keeps this document
honest — **the machine check that fails when a promise regresses**. The
[Data Inventory](../Sources/Debris/Debris.docc/DataInventory.md)
lists every field that leaves a device; this document is the adversarial
reading of it. Test names cite the server suite (`Server/Tests`) unless
marked *(SDK)*.

The design stance throughout: privacy guarantees live in **what the client
sends**, verifiably, not in server policy. A promise enforced only
server-side would ask users to trust the operator; Debris's strongest
properties hold even against the operator.

## Adversary: a malicious (or compromised) server operator

Sees everything the server sees: every stored row, every request.

**What they get per install: at most ~30 days of linkable, day-coarse
reports for one app.** The only identifier is the install token, and its
rotation is client-enforced — the SDK destroys the old value every 30 days
(`tokenRotatesAfterThirtyDaysAndOldValueIsGone` *(SDK)*), so no server
behavior can link reports across an epoch boundary. Retention (6 months by
default) therefore stores several epochs of *unlinkable* slices, not a
6-month profile: keeping data longer never extends linkability, only volume.

**What they never get, because it never arrives:**

- No IPs: the app never reads `remoteAddress` and no log line carries a
  peer address even at trace (`NoIPLoggingTests.testNoClientAddressReachesTheLogsAtTrace`,
  `testNoCodeReferencesRemoteAddress`); the shipped reverse-proxy configs
  (`deploy/`) keep access logs off in front of the app, Caddy's config also
  drops its `http.log.error` logger (which records the client IP and headers
  on every upstream error), and both strip client-sent forwarding headers.
  These configs are not machine-checked by the suite; they are validated
  with `caddy validate` / `nginx -t` when changed. `deploy/setup-host.sh`
  turns the host firewall's log off, because it lists blocked packets with
  their sender's address, and a phone's late packets after a connection
  closes are among them. Dex (`deploy/docker-compose.dex.yml`) only ever
  sees the proxy's address, since the proxy strips the forwarding headers.
- No request details in logs: errors log status and route template only —
  no query string (OIDC `code`/`state` included) and no User-Agent (which
  names the app, build and OS) at any level from debug up (same test);
  production refuses `LOG_LEVEL=trace`
  (`ProductionConfigTests.testPlainHTTPDemoSeedAndTraceLoggingAreRefused`).
- No wall-clock times: reports carry day-coarse dates only, enforced by
  DATE column types, not client good behavior
  (`IngestTests.testCrashWindowsAreDayCoarsedServerSide`), and every day is
  a UTC day whatever the host's time zone
  (`UTCBucketingTests.testIngestStampsPostgresCurrentDate`); breadcrumbs are
  offsets from session start (`onlyWallClockValuesAreTheDayCoarseWindowDates` *(SDK)*).
- No absolute frame addresses: for shared-cache frames they expose the
  per-boot shared-cache slide, which would link installs across apps and
  token epochs. The wire has no field for them, and a client that still
  sends one stores none
  (`NegativePersistenceTests.testAbsoluteFrameAddressesNeverPersist`).
- No smuggled fields: a hostile/buggy client sending latitude or an email
  in the payload cannot get it stored — ingest re-encodes typed structs,
  and `NegativePersistenceTests` asserts the stored jsonb key sets are
  exactly the wire schema. The SDK proves the same for the wire itself
  (`PrivacyExclusionTests`, `MetricsPrivacyExclusionTests` *(SDK)*; CI fails
  loudly if those suites silently skip).
- No behavioral/environmental data (location, cellular, battery, luminance,
  storage): the wire types have no fields for them — see the Data
  Inventory's never-collected list.

Retention reaches every table that grows with use: reports, metrics, daily
summaries, sessions, triage rows, quotas, the admin audit trail (actor
emails), schema-rejection counters, and symbol maps for versions that stopped
reporting (`RetentionPurgeTests`,
`SummariesTests.testSummariesAgeOutWithTheReports`). Raw metric reports go
sooner: two weeks after they arrive, once their day has been added up
(`testRawMetricsGoOnceTheirDayIsClosed`).

**The daily summaries add no new fact about a phone.** They hold day-level
counts, and one table of install tokens (`install_tokens`) with the last day
each was seen, the last day it crashed and its newest version: all of it
already in the reports, for one app, and deleted 30 days after the token was
last seen (`testInstallTokensGoAfterThirtyDays`). Erasing a token rebuilds
every figure it was part of (`testErasingATokenLowersTheFigures`), except
metrics totals whose raw reports are gone, where its share of a day's counts
stays and can't be told apart. The one time of day stored,
`summary_state.refreshed_at`, is when the server last did the sums.

**Operator accountability tooling:** `token-audit <uuid> [--purge]`
demonstrates a token's full blast radius, and its purge counts exactly what
it deletes (`UserCountsTests.testTokenAuditCollectsAndPurgesOnlyTheToken`);
`delete-app --bundle-id <id> --yes` erases one app and everything stored
for it (`AppDeletionTests.testDeleteAppErasesEveryOwnedRowAndNothingElse`);
backup archives rotate within five weeks (`deploy/backup.sh`: 7 daily and 4
weekly; if dumps fail the good ones stay, never longer than the retention
window) because a dump taken before a purge is the retention leak. Dumps can
be written encrypted to an off-host public key, so the off-host copy is
unreadable to whoever holds the bucket. `deploy/docker-compose.offsite.yml`
copies only encrypted dumps off the host. It thins the copies by
`backup.sh`'s rules, applied to the dumps on the host and the copies
together, so no copy outlives the retention window. A copy is never
replaced, and a server rebuilt or rolled back to an older snapshot doesn't
delete copies for being newer than its own dumps. These rules are not
machine-checked by the suite; when written, they were checked against
`backup.sh`'s own prune of the same dumps, planted and random.

## Adversary: a stranger with an account at the identity provider

On a public IdP anyone can complete OIDC; only the access list decides who
gets in. GitHub through Dex (`deploy/docker-compose.dex.yml`) is public in
this sense unless `GITHUB_ORG` limits it to one organization's members. Dex
marks every GitHub address verified, so an `@domain` entry admits any GitHub
account that shows an address at that domain. GitHub lets an account show
only an address it has verified, so that means anyone who can receive
mail there. An empty list is the dangerous state. In production the
first-login bootstrap needs an explicit `DASHBOARD_BOOTSTRAP=true`
(`AdminSafetyTests.testProductionRefusesFirstLoginBootstrapWithoutTheFlag`,
`testProductionBootstrapsWithTheFlagAndAuditsIt`), and admin removals are
serialized so concurrent removals can't empty the list and re-open it
(`testConcurrentRemovalsNeverLeaveZeroAdmins`). Production also refuses to
boot without https `PUBLIC_BASE_URL`/`OIDC_ISSUER`, OIDC credentials and a
`DATABASE_URL`, or with `DEMO_SEED` set
(`ProductionConfigTests.testProductionBootFailsClosed`).

## Adversary: a dashboard viewer (insider with read access)

Authenticated via OIDC against the DB-backed access list; members cannot
touch admin surfaces (`AccessListTests.testMemberCannotManageAccessOrApps`).

- **Small-cohort identification** is the real risk: "1 user" plus an
  `iPhone15,3 / iOS 27.1 / v3.2` breakdown identifies a person to a viewer
  with out-of-band knowledge. The display floor covers **aggregates**:
  - distinct-user counts render `<5` below the floor
    (`GroupTriageTests.testSmallUserCountsRenderFloored`);
  - a crash group's version/OS/device breakdown bars render `<5` when the
    bucket holds fewer than 5 distinct users — users, not reports, so one
    person crashing six times stays floored, and token-less reports never
    lift a bucket over it (`GroupTriageTests.testGroupDetailBreakdownsAreFloored`,
    `KFloorTests.testOneUserCrashingRepeatedlyStaysFloored`,
    `testFiveUsersShowTheExactReportCount`, `testTokenlessReportsStayFloored`).
    Floored buckets sort after the rest, by label, so neither their place in
    the list nor the 12-bucket cut-off ranks them by their hidden report
    count (`KFloorTests.testFlooredBucketsSortLastWhateverTheirReportCount`).
  - both floors count raw install tokens, never the sample-weighted
    estimate: at a 0.1 sample rate one device estimates as "10 users", so
    flooring the estimate let a single device through. Above the floor the
    page shows the estimate (`KFloorTests.testOneSampledUserStaysFlooredOnTheGroupPage`,
    `testOneSampledUserStaysFlooredInTheGroupList`, `testFiveSampledUsersShowTheEstimate`).
- **What members see by design:** individual reports. The crashes list,
  its version/device/kind filters, a group's "Recent occurrences" table and
  crash detail show each report's app version, OS, device model and
  day-coarse date, whatever the group's size
  (`KFloorTests.testOccurrenceRowsStayVisibleUnderTheFloor`). Members are
  the developers debugging the crash; a report they can't read is a report
  they can't fix. So the floor stops a *glance* at a chart from singling
  out a cohort; it does not stop a member who sets out to enumerate one.
  Who is a member is the access list's job.
- Differential-privacy noise was considered and rejected: it falsifies
  counts developers must trust while the raw rows remain server-side; the
  display floor is honest about what it hides.
- CSV exports carry day-coarse aggregates only — no tokens, no row-level
  payloads (`DashboardTests.testCSVExportsCarryAggregatesOnly`).
- A crash's **Download JSON** (`/dashboard/crashes/<id>/diagnostic.json`,
  for `debris-symbols symbolicate` on a developer's machine) is the one
  diagnostic the crash page already shows as raw JSON, behind the same
  sign-in: not the report around it, so no install token
  (`DashboardTests.testCrashDiagnosticDownloadsAsJSONForLocalSymbolication`).
- Admin actions are audited (who rotated which key, who resolved which
  group): `DashboardTests.testAdminActionsAppearOnTheOpsPage`.

## Adversary: someone between the server and the identity provider

The id_token is not signature-checked; it is trusted because it comes
straight from the token endpoint over TLS. In production the issuer and
every discovered endpoint must be `https` and discovery must name the
configured issuer
(`OIDCHardeningTests.testProductionRequiresHTTPSOnIssuerAndEveryEndpoint`,
`testDiscoveryIssuerMustMatchConfiguredIssuer`,
`testDiscoveryForAnotherIssuerIsRefusedAtLogin`). Tokens minted for several
audiences must name this client as `azp`
(`testMultipleAudiencesRequireThisClientAsAuthorizedParty`), and an
`@domain` access entry is only matched by a verified address
(`testUnverifiedEmailCannotMatchADomainEntry`). The pre-login session row
is deleted at sign-in, so a planted pre-login cookie never becomes an
authenticated one (`testLoginDeletesThePreLoginSessionRow`).

## Adversary: a network observer

- Report content rides TLS (deployment requirement; the shipped proxy
  configs terminate it). What remains is traffic analysis: an observer can
  see that a device talks to a Debris host and roughly when/how much.
  Mitigations: uploads are batched and throttled (default one drain per
  day), so timing reveals "app launched at most once today", not incident
  times — incidents themselves are already day-coarse in the payload.
- The dashboard makes zero external requests (self-hosted CSS/fonts, inline
  SVG) and sends `default-src 'self'` CSP, machine-checked at
  `DashboardTests.testAllowedEmailLogsIn` — no third party learns who views
  crash data. Framing, foreign form targets, `<base>` rewrites and referrer
  leaks are refused, dashboard pages are `no-store`, and production sends
  HSTS — on error responses too
  (`SecurityHeadersTests.testHeadersOnPagesRedirectsAndErrorResponses`,
  `testProductionSendsHSTS`).

## Adversary: someone holding the bundled ingest key

The `dbr_…` key ships in every app bundle: **assume it is public.**

- It can submit reports **for its own bundle ID only**
  (`IngestTests.testBundleIDMismatchIs403`), so the blast radius is junk
  data in the key's own app. That includes triage: a group is (app,
  signature), so minting another app's signature (a non-fatal's is just a
  hash of its key) neither regresses nor reopens that app's group
  (`CrossAppTriageTests.testAnotherAppsKeyCannotRegressAResolvedGroup`,
  `testResolveAndReopenTouchOnlyTheScopedApp`), and reusing another app's
  report IDs can't suppress its reports as "duplicates"
  (`DedupScopeTests`).
- Junk volume is capped per app per day in rows **and stored bytes**, with
  idempotent retries staying free
  (`IngestTests.testDailyQuotaRejectsOverBudgetBatchesAndKeepsRetriesFree`,
  `IngestLimitsTests.testByteVolumeIsRejectedOnceTheDailyBudgetIsSpent`,
  `testOnlyNewRowsAreChargedBytes`, `testMetricsPayloadsAreChargedBytes`).
  Each tree is held to the shared `CallStackTree.Limits` — threads, frames
  and binaries 422, depth is refused at decode
  (`IngestLimitsTests.testTreeOverTheThreadOrFrameLimitIs422`,
  `testTreeOverTheDepthLimitIsRefusedAtDecode`) — and identity strings to
  `WireLimits` (`testOverlongIdentityStringsAre422`).
- It can't break the dashboard through the numbers: count-valued fields are
  range-checked (`MetricsIngestTests`), and `sampleRate` must sit in
  0.001…1 on both endpoints and in the schema — a 0 used to divide every
  session aggregate by zero and a 1e-300 overflowed the crash counts
  (`SampleRateValidationTests.testOutOfRangeRatesAreRejectedOnBothEndpoints`,
  `testDatabaseRefusesOutOfRangeRates`,
  `testDashboardRendersAfterRejectedAndFloorRateIngest`). A row the
  dashboard can't decode can't take list pages down with it
  (`LenientListTests.testUndecodableRowsDoNotBreakListPages`).
- It **cannot** rewrite the symbol names the team reads during triage,
  stamp bogus release dates, or grow symbol storage: symbol upload requires
  the separate CI-side `dbrs_…` key
  (`SymbolsTests.testBundledIngestKeyCannotUploadSymbols`), and that key in
  turn cannot ingest reports (`testSymbolsKeyCannotIngestReports`). Even a
  leaked symbols key can't degrade a stored map with a sparser one
  (`SymbolicationTests.testSparserReuploadIsKeptOut`), and every replacement
  it makes is audited (`testAPIReplacementIsAudited`).
- A report listing every binary UUID of an app's past builds loads at most
  16 symbol maps per crash page
  (`SymbolicationTests.testCrashDetailLoadsAtMostSixteenMaps`).
- It cannot grow the schema-rejection counters without bound: only
  versions an SDK could plausibly send are counted, so cycling
  `schemaVersion` integers still gets 422s but stores nothing
  (`SchemaRejectionBoundsTests.testJunkVersionThroughIngestIs422ButNotStored`).
- It cannot grow the sessions table: only dashboard routes run the
  sessions middleware, so a forged session cookie on the API inserts nothing
  (`SessionScopeTests.testNonDashboardRoutesNeverCreateSessionRows`).
- It can flood the endpoint, as anyone can. A process works on a fixed
  number of uploads at once and answers the rest `503`
  (`IngestScaleTests.testUploadsPastTheCapAreToldToComeBack`); it can spend
  the app's daily limit, after which real reports get `429`. Either way
  phones keep their reports and try again, so an attack delays reports and
  never touches the app. Absorbing a large flood is the job of what's in
  front, and [docs/scale.md](../docs/scale.md#flood-protection) says which
  services can do it without keeping addresses.
- Rotation invalidates a leaked key immediately
  (`DashboardTests.testRotateKeyInvalidatesOldKeyAndShowsNewOnce`); keys are
  stored as SHA-256 digests, so a database read yields no usable keys.

## The user's own controls (SDK)

- Persisted opt-out stops new collection AND stops previously queued
  reports from uploading on the next launch
  (`OptOutTests.optedOutCoordinatorNeverUploadsQueuedReports` *(SDK)*).
- Local purge deletes queues, breadcrumbs, status, and the install token;
  a later opt-in starts from a fresh token, so nothing links across the
  purge (`OptOutTests.purgeDeletesEverythingButKeepsTheOptOut` *(SDK)*).

## Known residual risks

- **Traffic analysis** (above): existence and coarse timing of uploads is
  visible to a network observer; content and incident times are not.
- **Flood protection sees addresses.** A CDN in front of the device endpoint
  decrypts the traffic, so address, token and report pass through it
  together. The layout in [docs/scale.md](../docs/scale.md#flood-protection)
  turns off everything it would record, but AWS WAF still holds the
  addresses it is rate-limiting while it limits them, and the operator can
  read them. They are never tied to a report. Deployments without a CDN
  don't have this.
- **Breadcrumb/non-fatal misuse:** these are developer-set strings uploaded
  verbatim. A developer who writes user content into them defeats the
  inventory — the docs say so at every call site, but no machine check can
  read intent. Sizes and counts are capped at ingest.
- **Insider with out-of-band knowledge** can sometimes attribute a small
  cohort despite the display floor: members read per-report rows by design
  and the operator holds the database. The floor protects aggregate views
  from casual identification, not against a member or operator who sets
  out to enumerate; the token-rotation cap is what bounds what any of them
  can link.
- **In-window linkability:** within one 30-day epoch, one install's reports
  are linkable to each other by design — that is what distinct-user counts
  cost. The cap is the mitigation, and it is client-enforced.

# Debris threat model

What each adversary can learn or do, and — the part that keeps this document
honest — **the machine check that fails when a promise regresses**. The
[Data Inventory](https://github.com/BenjaminBriggs/Debris/blob/main/Sources/Debris/Debris.docc/DataInventory.md)
lists every field that leaves a device; this document is the adversarial
reading of it. Test names cite the suite in this repo unless marked *(SDK)*.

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
  with `caddy validate` / `nginx -t` when changed.
- No request details in logs: errors log status and route template only —
  no query string (OIDC `code`/`state` included) and no User-Agent (which
  names the app, build and OS) at any level from debug up (same test);
  production refuses `LOG_LEVEL=trace`
  (`ProductionConfigTests.testPlainHTTPDemoSeedAndTraceLoggingAreRefused`).
- No wall-clock times: reports carry day-coarse dates only, enforced by
  DATE column types, not client good behavior
  (`IngestTests.testCrashWindowsAreDayCoarsedServerSide`); breadcrumbs are
  offsets from session start (`onlyWallClockValuesAreTheDayCoarseWindowDates` *(SDK)*).
- No smuggled fields: a hostile/buggy client sending latitude or an email
  in the payload cannot get it stored — ingest re-encodes typed structs,
  and `NegativePersistenceTests` asserts the stored jsonb key sets are
  exactly the wire schema. The SDK proves the same for the wire itself
  (`PrivacyExclusionTests`, `MetricsPrivacyExclusionTests` *(SDK)*; CI fails
  loudly if those suites silently skip).
- No behavioral/environmental data (location, cellular, battery, luminance,
  storage): the wire types have no fields for them — see the Data
  Inventory's never-collected list.

Retention reaches every table that grows with use: reports, metrics,
sessions, triage rows, quotas, the admin audit trail (actor emails),
schema-rejection counters, and symbol maps for versions that stopped
reporting (`RetentionPurgeTests`).

**Operator accountability tooling:** `token-audit <uuid> [--purge]`
demonstrates a token's full blast radius (`UserCountsTests.testTokenAuditCollectsAndPurgesOnlyTheToken`);
backup archives rotate on the retention window (`deploy/backup.sh`) because
a dump taken before a purge is the retention leak — pruning continues even
while dumps fail, and dumps can be written encrypted to an off-host public
key so the off-host copy is unreadable to whoever holds the bucket.

## Adversary: a stranger with an account at the identity provider

On a public IdP anyone can complete OIDC; only the access list decides who
gets in. An empty list is the dangerous state. In production the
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
  with out-of-band knowledge. Distinct-user counts and signature-scoped
  breakdown buckets render `<5` below the floor
  (`GroupTriageTests.testSmallUserCountsRenderFloored`,
  `testGroupDetailBreakdownsAreFloored`). Differential-privacy noise was
  considered and rejected: it falsifies counts developers must trust while
  the raw rows remain server-side; the display floor is honest about what
  it hides.
- CSV exports carry day-coarse aggregates only — no tokens, no row-level
  payloads (`DashboardTests.testCSVExportsCarryAggregatesOnly`).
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
  data in the key's own app.
- Junk volume is capped by the per-app daily row quota with idempotent
  retries staying free
  (`IngestTests.testDailyQuotaRejectsOverBudgetBatchesAndKeepsRetriesFree`);
  count-valued fields are range-checked so aggregates can't be corrupted or
  overflowed (`MetricsIngestTests`).
- It **cannot** rewrite the symbol names the team reads during triage,
  stamp bogus release dates, or grow symbol storage: symbol upload requires
  the separate CI-side `dbrs_…` key
  (`SymbolsTests.testBundledIngestKeyCannotUploadSymbols`), and that key in
  turn cannot ingest reports (`testSymbolsKeyCannotIngestReports`).
- It cannot grow the schema-rejection counters without bound: only
  versions an SDK could plausibly send are counted, so cycling
  `schemaVersion` integers still gets 422s but stores nothing
  (`SchemaRejectionBoundsTests.testJunkVersionThroughIngestIs422ButNotStored`).
- It cannot grow the sessions table: only dashboard routes run the
  sessions middleware, so a forged session cookie on the API inserts nothing
  (`SessionScopeTests.testNonDashboardRoutesNeverCreateSessionRows`).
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
- **Breadcrumb/non-fatal misuse:** these are developer-set strings uploaded
  verbatim. A developer who writes user content into them defeats the
  inventory — the docs say so at every call site, but no machine check can
  read intent. Sizes and counts are capped at ingest.
- **Operator with out-of-band knowledge** can sometimes attribute a small
  cohort despite the display floor, because raw rows exist server-side for
  triage. The floor protects against casual viewers, not the database
  owner; the token-rotation cap is what bounds the database owner.
- **In-window linkability:** within one 30-day epoch, one install's reports
  are linkable to each other by design — that is what distinct-user counts
  cost. The cap is the mitigation, and it is client-enforced.

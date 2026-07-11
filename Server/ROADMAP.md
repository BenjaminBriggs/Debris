# Debris roadmap

Numbered items are referenced from code comments as `roadmap #N`. The lower
numbers (#2 metrics, #10 dashboard registration, #13 key hashing, #14 access
list) are already shipped; this file also tracks data the **dashboard redesign**
(the `Debris Screens.dc.html` restyle) surfaced in the UI but the backend does
not yet compute. Where a design element needs one of these, the template renders
a graceful placeholder (an em dash, per the "missing rate is never 0%/100%"
rule) rather than a fabricated number.

## Shipped

- **Dark theme** (from `Debris Screens Dark.dc.html`). Both light and dark now
  derive from one token set under `prefers-color-scheme` in `Public/styles.css`;
  the inline wordmark and SVG charts are token-driven and flip automatically.

- **Crash-free users and distinct-users-per-group** — via a **30-day rotating
  install token** (decision made 2026-07-11, superseding the "no identifiers
  ever" phrasing). The SDK's `InstallTokenStore` generates a random,
  app-scoped UUID and rotates it every 30 days, destroying the old value: the
  linkability cap is enforced client-side where it is verifiable, so reports
  more than an epoch apart are unlinkable no matter what the server stores.
  Never hardware-derived, never cross-app, resets on reinstall; nothing links
  a token to a person. Trade-off accepted: a device reporting across a
  rotation counts twice that month. Group tables show distinct users (30d);
  the single-app overview shows crash-free users (production tokens with no
  crash/OOM ÷ active tokens). Pre-token clients render as em dashes.

- **Per-version adoption % and release date** — shipped as decided
  2026-07-11: adoption is device share (distinct production install tokens
  per version ÷ per app, 30 days, day-delayed by metric delivery — accepted);
  release dates live in `release_markers`, stamped by the first
  `debris-symbols` upload and settable/overridable on the Versions page.

- **Install-cohort sampling** — shipped (decision 2026-07-11): per-app
  `sample_rate` set on the apps page (admin), baked into generated plists,
  enforced client-side — each install rolls once per token epoch and reports
  wholesale or not at all, re-rolling at rotation. Rows carry their rate;
  count aggregates scale by 1/rate (weighted distinct for users), ratios need
  no correction. For large fleets only: sampled counts are estimates, and
  rare crashes may go unreported — small fleets stay at 100%.

- **Non-fatal events** — `DebrisReporter.capture(_:key:context:)`, shipped. A
  `nonFatal` diagnostic kind on the existing wire/table: synthetic
  unsymbolicated stack from the calling thread (dladdr + LC_UUID, same
  binary+offset shape as MetricKit), current-session breadcrumbs, grouping by
  developer key (else message) in the shared CrashSignature, 100-per-session
  cap, `non_fatals` collect flag (default on). Triage, trends, users-affected
  and symbolication work unchanged.

- **Documentation** — shipped: a DocC catalog on the Debris package
  (`Sources/Debris/Debris.docc`, directive-light so GitHub renders it) with
  Getting Started, How Debris Works (the pipeline stage by stage, with where
  each property is enforced), and the Data Inventory — every wire field, its
  MetricKit source, why it's collected, the never-collected list, and the
  install-token/sampling contracts, written to be verified against the
  mappers. Both READMEs link in.



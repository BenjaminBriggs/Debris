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

## Deferred from the redesign

- **Per-version adoption % and true release date.** The mockup shows
  "62% adoption · shipped 3d ago". Approach decided 2026-07-11:
  - *Adoption* = device share from install tokens — distinct tokens carrying
    a version in metric reports ÷ distinct tokens for the app, production
    only, trailing 30 days. Metric delivery is day-delayed, which is accepted
    for totals; the denominator is "devices still using the app", the right
    one for adoption. Label honestly ("device share", not installs).
  - *Release date* = stamped by the first `debris-symbols` upload for a
    version (CI runs it at release time), with a manual set/override on the
    dashboard and `firstSeen` as the fallback proxy. App Store Connect
    integration rejected (external requests, credential coupling).

## Planned

- **Documentation.** Top-notch docs covering three things, kept distinct:
  *how to use the SDK* (integrate, configure DebrisConfig.plist, breadcrumbs,
  debug UI, symbol upload from CI), *what Debris does* (the pipeline:
  MetricKit delivery → wire mapping → disk queue → batched upload → ingest →
  grouping/triage → dashboard), and *what data it collects and how* — a full
  data inventory: every field on the wire, where MetricKit sources it, why
  it's collected, alongside the explicit not-collected list and the
  install-token rotation contract. Likely shape: a DocC catalog on the
  Debris package (API reference + articles) plus a data-inventory page the
  READMEs link to; the privacy claims should be verifiable by reading it
  next to `DiagnosticMapper`/`MetricsMapper`.

- **Non-fatal events.** A developer API on `DebrisReporter` — e.g.
  `capture("payment decode failed")` / `capture(error)` — that records a
  developer-defined event, queues it in the pending store, and uploads it
  with the same batched drain as the system reports. Design constraints and
  open questions for when this is picked up:
  - Same privacy rules as breadcrumbs: messages are developer-authored, no
    user content (documented, and the server caps lengths); day-coarse
    timestamps; the install token attaches like any other report.
  - MetricKit-only stays true for *crashes* — a non-fatal is an explicit API
    call, not a signal handler. Capturing a synthetic call stack at the call
    site (`Thread.callStackReturnAddresses`, unsymbolicated binary+offset
    like everything else) is compatible with the invariants; decide whether
    the stack is default-on or opt-in per call.
  - Grouping: signature from a developer-supplied key when given (stable
    grouping across releases), else from the capture call stack. New
    diagnostic kind (`nonFatal`) on the existing wire/table so triage,
    trends, and users-affected work unchanged; a collect flag
    (`non_fatals`) in DebrisConfig.plist like the other kinds.
  - Rate limiting: a hot loop calling `capture` must not flood the queue —
    cap pending non-fatals per session (breadcrumbs already set the
    precedent, 100/session).


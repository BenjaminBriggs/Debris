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
  "62% adoption · shipped 3d ago". Debris stores no install/active-session
  denominator and no release date; the closest proxy is a version's `firstSeen`
  (min `received_on`). Needs an adoption denominator and a release-date source
  (e.g. an explicit release marker) before it can be shown.


# Debris Dashboard — design prompt

Use this prompt when asking Claude (or any design tool) to design or restyle
Debris dashboard screens. Pair it with [SCREENS.md](SCREENS.md), which is the
authoritative inventory of screens and the information each must show.

---

## The product

Debris is a **privacy-preserving crash reporter** for iOS and macOS apps.
Developers self-host it. The dashboard is where a small team (often one
person) checks whether their app is healthy: crash-free rate, new crash
groups, whether the latest release made things worse, and what led up to an
individual crash (call stack, breadcrumbs). It is a working tool, not a
marketing surface — the audience is the app's own developers, several times
a day, often mid-incident.

**Personality**: calm, dense-but-legible, engineering-grade. Numbers first.
No decoration that doesn't carry information. Closer to a well-set technical
report than a SaaS analytics product. The privacy stance is a brand feature:
the design should feel like software that collects the minimum and shows it
plainly.

## Hard constraints (non-negotiable)

1. **Zero JavaScript.** Every screen is server-rendered HTML (Leaf
   templates). Interactions are links and `POST` forms only. No charting
   libraries, no tooltips that need JS, no client-side sorting/filtering.
   Anything interactive must be expressible as a link or form round-trip.
2. **Self-contained.** No external assets of any kind: one vendored
   stylesheet (`Public/styles.css`), system font stack
   (`-apple-system, system-ui, sans-serif`), inline SVG for all charts.
   CSP is `default-src 'self'`. No icon fonts, no web fonts, no images.
3. **Charts are server-generated inline SVG** (see
   `Sources/App/Services/SVGChart.swift`): column charts, row/bar charts,
   histograms. Designs must be drawable with static SVG — no hover states,
   no animation. Values that matter must also be readable as text (labels
   or an adjacent table), never encoded only in geometry or color.
4. **Light and dark via CSS custom properties only** — both themes derive
   from one set of `--surface/--border/--text/--series` tokens under
   `prefers-color-scheme`. Any new color must be specified for both.
5. **All state-changing actions are CSRF-protected POST forms**; design
   them as visible buttons/forms, not disclosure menus.
6. **Every client-submitted string is hostile** (app names, versions,
   breadcrumb messages, termination reasons). Designs must tolerate long,
   weird strings: truncation with title-attribute fallback, table layouts
   that don't explode.

## Current visual system (extend, don't replace)

- Tokens: `--surface-1` (page) / `--surface-2` (cards), `--border`,
  `--text-primary/secondary/muted`, `--accent`+`--series-1` (blue
  `#2a78d6` light / `#3987e5` dark), `--error` (red). 8px-radius bordered
  cards on a 960px max-width single column; 15px system type; h1 1.4rem,
  h2 1rem secondary.
- Components in use: cards, data tables (muted header row), state badges
  (`open / resolved / ignored / regressed`, plus a TestFlight badge),
  kind badges (crash / hang / cpuException / diskWriteException /
  appLaunch / memoryException), stat tiles (headline number + caption),
  SVG column/row charts with bucket labels, monospace blocks for call
  stacks and raw JSON, breadcrumb ordered list (`+12.5s message`),
  pagination (older/newer links), simple filter forms (selects + submit).
- Density: tables over cards-per-row; a screen should answer its question
  above the fold at 960px.

## Information hierarchy rules

- **Crash-free sessions is the number.** Wherever health is summarized
  (overview, per-app, per-version), the crash-free rate leads at display
  size; supporting counts (crashes, OOMs, hangs) are secondary. A missing
  rate renders as an em dash with a quiet explanation, never 0% or 100%.
- **Latest release stability** is the second question: newest version,
  its rate/counts, and whether anything regressed in it.
- **Beta vs production must never blend silently.** TestFlight data is
  either split into its own column/row or explicitly badged; a reader
  should never mistake beta noise for production health.
- Timestamps are day-coarse everywhere by design (privacy) — show dates,
  never times; recency windows are 30 days and should say so ("last 30
  days") rather than implying real-time.
- Empty states are first-class: a new app with no reports, a version with
  no metrics, a group list with everything resolved. Each needs a short,
  concrete instruction (e.g. "No reports yet — bundle DebrisConfig.plist
  and crash once on a device"), not an illustration.
- Call stacks are the destination of most drill-downs: monospace,
  attributed thread first and visually marked, symbolicated names when
  present with `binary + offset` fallback — both forms must look
  intentional.

## What to produce

For each screen you design, deliver:
1. Layout as semantic HTML structure (headings, tables, forms) mappable
   to Leaf templates — no div-soup, no components that require JS.
2. Any new CSS as additions to the existing token system, with light and
   dark values.
3. Chart specs as data → static SVG descriptions (chart type, axes,
   labels, which values get text labels) implementable in
   `SVGChart.swift`.
4. The empty, error, and long-string states for every data region.
5. A note of anything in SCREENS.md the design intentionally reorders or
   demotes, with the reasoning.

Do not propose: client-side interactivity, external assets, additional
pages beyond SCREENS.md without flagging them as new scope, colors outside
the token system, or any element whose information disappears without
color vision (badges and series need shape/label redundancy).

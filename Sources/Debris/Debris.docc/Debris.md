# ``Debris``

Privacy-first crash and performance reporting for iOS 27+, macOS 27+, and
visionOS 27+ (diagnostics only — MetricKit has no daily metrics there),
built exclusively on MetricKit, reporting to your own DebrisServer
(the `Server/` folder of the Debris repository).

## Overview

Debris collects what Apple's MetricKit already gathers — crashes, hangs, OOM
terminations, and daily performance aggregates — maps it to a typed wire
format, queues it on disk, and uploads it in batches to a server you run.
There are no signal handlers, no method swizzling, and no runtime footprint
beyond consuming two MetricKit async sequences.

The privacy properties are structural, not policy:

- **No permanent identifiers.** The only identifier is a random, app-scoped
  install token the SDK rotates every 30 days, destroying the old value —
  reports more than an epoch apart are unlinkable no matter what the server
  stores. See <doc:DataInventory>.
- **Day-coarse time.** Every date on the wire is a UTC midnight — even
  MetricKit's reporting windows are truncated to one; breadcrumbs carry
  offsets from session start.
- **Exclusions enforced by types.** The wire structs have no fields for
  location, cellular condition, battery, luminance, disk capacity,
  NSException message strings, or region/locale — they cannot be encoded.

Start with <doc:GettingStarted>. To understand the pipeline end to end, read
<doc:HowDebrisWorks>. For the complete list of what leaves the device and
why, read <doc:DataInventory> — it is written to be verified against
`DiagnosticMapper` and `MetricsMapper`, not merely believed.

## Topics

### Essentials

- <doc:GettingStarted>
- ``DebrisReporter``
- ``DebrisConfiguration``

### Understanding Debris

- <doc:HowDebrisWorks>
- <doc:DataInventory>

### Configuration

- ``DiagnosticCollection``
- ``MetricsCollection``
- ``DebrisError``

### Debugging

- ``DebrisStatusSnapshot``

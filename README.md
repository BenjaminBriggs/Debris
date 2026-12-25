![Debris](docs/images/banner.svg)

**Privacy-preserving crash reporting for iOS, macOS, and visionOS, built on
MetricKit.**

Debris collects the diagnostics Apple already records on the device
(crashes, hangs and memory exceptions) and its daily performance metrics,
and uploads them to [DebrisServer](Server/README.md), which you run
yourself and which lives in this repository, or to any backend that speaks
the published [wire contract](Spec/README.md).

- **No permanent identifiers.** No device ID, no user identity, no IP
  addresses stored. The only identifier is a random install token the SDK
  rotates every 30 days, so reports more than a month apart can't be
  linked.
- **Offline-safe.** Reports queue on disk through network failures and
  server errors, and are deleted only once the server acknowledges them.
- **iOS 27+, macOS 27+ and visionOS 27+.** Swift 6, no dependencies.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/dashboard-dark.png">
  <img src="docs/images/dashboard-light.png" alt="The DebrisServer dashboard's overview: fleet crash-free sessions, diagnostics, open and regressed groups, then a row per app with its crash-free rate, a 30-day pixel trend, and crash, OOM and group counts.">
</picture>

*The DebrisServer dashboard, with demo data.*

## Quick start

1. Add the package, and link the `Debris` product into your app target:

   ```swift
   .package(url: "https://github.com/BenjaminBriggs/Debris.git", .upToNextMinor(from: "0.2.0"))
   ```

   Pin the minor version: before 1.0 a minor release may change the wire
   schema, and then DebrisServer must be upgraded first. The
   [changelog](CHANGELOG.md) records which schema each release speaks.
2. On your DebrisServer dashboard, register the app (**Apps ▸ Register an
   app**) and download its `DebrisConfig.plist`, which is shown once. Add
   it to your app target.
3. Start the reporter early in launch:

   ```swift
   import Debris
   import os

   @main
   struct DemoApp: App {
       init() {
           do {
               try DebrisReporter.shared.start()
           } catch {
               // A missing or malformed DebrisConfig.plist is the most common
               // integration failure — never swallow it with try?.
               Logger(subsystem: "com.example.demo", category: "Debris")
                   .error("Debris not started: \(String(describing: error))")
           }
       }
       ...
   }
   ```

Diagnostics reach the dashboard a day or two after the event: MetricKit
delivers them on a later launch, and the SDK uploads once a day by default.
[Getting Started](Sources/Debris/Debris.docc/GettingStarted.md) covers the
rest, including what to collect, user opt-out, breadcrumbs, non-fatals, the
debug screen, and seeing a first crash in minutes.

## Documentation

- [Getting Started](Sources/Debris/Debris.docc/GettingStarted.md): integrate
  and configure the SDK.
- [How Debris Works](Sources/Debris/Debris.docc/HowDebrisWorks.md): the
  pipeline stage by stage, and where each privacy and reliability property
  is enforced.
- [Data Inventory](Sources/Debris/Debris.docc/DataInventory.md): every field
  that leaves the device, and what never does.
- [Symbolication](docs/symbolication.md): upload symbols from CI, or name a
  crash's frames on your machine.
- [DebrisServer](Server/README.md): run, deploy and back up the server and
  its dashboard.
- [Deploy on one server](docs/deploy.md): from a new server to a signed-in
  dashboard, with GitHub sign-in and encrypted off-site backups.
- [Running Debris at any size](docs/scale.md): what to run and change from one
  small app to millions of devices a day, flood protection included, without
  keeping an IP address anywhere.
- [The database](docs/schema.md): what each table holds, for reading it
  yourself.
- For a backend of your own: the [wire contract](Spec/README.md) and
  [Your own backend](docs/backend.md).

The first three are the SDK's DocC catalog, which Xcode can also browse.
Adding Debris with SwiftPM builds only the products your app uses:
DebrisServer is a separate package in `Server/` and never becomes part of
an app.

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) covers the repository, building, testing
and what a pull request needs, and [ROADMAP.md](ROADMAP.md) what's planned.
Report vulnerabilities privately, as [SECURITY.md](SECURITY.md) describes.

## License

MIT — see [LICENSE](LICENSE).

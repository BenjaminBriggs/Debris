# Contributing to Debris

Thanks for helping. Debris is a crash reporter whose main promise is what
it doesn't collect, so changes are judged first on whether that promise
still holds, then on everything else.

Before you start on something large, open an issue to talk it through.
Check [ROADMAP.md](ROADMAP.md) first: it lists what is planned, and its
last section lists ideas already turned down, with the reasons.

For a security or privacy vulnerability, don't open an issue: follow
[SECURITY.md](SECURITY.md).

## The repository

| Path | What | Toolchain |
|---|---|---|
| `Sources/`, `Tests/` | The SDK package: the reporter, `DebrisModels`, `DebrisDebugUI`, `debris-symbols` | Xcode 27.1 or later |
| `Server/` | DebrisServer | Swift 6.4 (as CI and the Docker image), Docker (for Postgres) |
| `Spec/` | The wire contract and its fixtures | Python 3.12 or later |

## Building and testing

The SDK, from the repository root:

```sh
swift test
xcodebuild test -scheme Debris-Package \
  -destination 'platform=iOS Simulator,name=iPhone 17'
```

The MetricKit mapper tests need a macOS 27 host, or an iOS 27 simulator;
on older hosts they report skipped. CI also builds for tvOS and visionOS.

The server, from `Server/`:

```sh
docker compose up -d postgres
swift test
```

See [Server/README.md](Server/README.md#development) for running the
dashboard locally.

End to end, from the repository root: the SDK's uploader and
`debris-symbols` against a server the script builds and starts, on a
throwaway Postgres database (named `*_e2e` or `*_test`). With the compose
Postgres running, create one once, then run the script:

```sh
docker exec debris-postgres createdb -U admin debris_e2e
DATABASE_URL=postgres://admin:admin123@localhost:5433/debris_e2e scripts/end-to-end.sh
```

The contract, from the repository root. The `python3` that comes with
Xcode's command-line tools is too old; use 3.12 or later:

```sh
python3 -m venv .venv
.venv/bin/pip install --require-hashes -r Spec/tools/requirements.txt
.venv/bin/python Spec/tools/check.py
```

## What a change needs

- **Tests.** Every claim the README, the Data Inventory or the threat model
  makes is backed by a test that fails when it stops being true. A change
  that adds or alters such a claim adds or alters its test.
- **Privacy review, if data moves.** A change to what leaves the device, or
  to what the server stores or logs, updates the
  [Data Inventory](Sources/Debris/Debris.docc/DataInventory.md),
  [Server/THREAT-MODEL.md](Server/THREAT-MODEL.md) and the
  privacy-exclusion tests in the same pull request.
- **The contract, if the wire changes.** Update the fixtures and
  `Spec/openapi.yaml` as [Spec/README.md](Spec/README.md) describes. A
  change that a backend running the current schema would refuse needs a
  new `schemaVersion`.
- **A changelog line** under "Unreleased" in [CHANGELOG.md](CHANGELOG.md)
  for anything a user, an operator or a backend would notice.
- **No new SDK dependencies.** The SDK has none, and apps that adopt it
  rely on that. The server may add one when it earns its place; say why in
  the pull request.

## Pull requests

Keep each one to one change, with commits that say why as well as what.
CI runs the jobs your change can reach: the SDK on macOS, an iOS
simulator, tvOS, visionOS and Linux; the server against Postgres; and the
contract checker. A pull request merges when CI is green and a maintainer
has approved it.

Contributions are licensed under the [MIT License](LICENSE), the same as
the project.

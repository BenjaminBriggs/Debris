# The Debris wire contract

What the Debris SDK sends, and what it expects back. DebrisServer
(`Server/`) implements it, and so can your own backend: see
[docs/backend.md](../docs/backend.md).

| File | What |
|---|---|
| [`openapi.yaml`](openapi.yaml) | The contract, as OpenAPI 3.1: the endpoints, the request schemas with every limit, each status code and what the SDK does with it. |
| [`fixtures/`](fixtures/) | Request bodies. Each valid fixture is exactly what the SDK (or `debris-symbols`) sends for one case, indented. Each invalid fixture is a body a backend must refuse. |
| [`fixtures/manifest.json`](fixtures/manifest.json) | For each fixture: the request, the status DebrisServer answers, the response body for a valid one and its answer on replay, whether it matches the schema, and why. |
| [`tools/check.py`](tools/check.py) | Checks that the three agree. |

## How it stays true

Four checks hold the contract to the code that speaks it, each in CI.

| Claim | Checked by |
|---|---|
| The valid fixtures are what the SDK sends. | `ContractFixtureTests` in `Tests/DebrisModelsTests` and `Tests/DebrisSymbolsKitTests` build each case from the wire models, encode it with the SDK's encoder, and compare the bytes with the fixture minus its whitespace. |
| `openapi.yaml` is valid, and each fixture passes or fails its schema as the manifest says. A valid fixture uses no field the schema leaves out. | `tools/check.py`, the "Spec" CI job. |
| DebrisServer answers each fixture as the manifest says, first time and on replay, and stores no report, metrics or symbol row from a refused one. | `ContractConformanceTests` in `Server/Tests/AppTests`, the "Server" CI job. |
| The SDK's real uploader and `debris-symbols` deliver the fixtures to a running server, which stores them; a bad report is split out and deleted alone; a wrong key or app keeps the queue. | `EndToEndTests` and `SymbolsEndToEndTests`, run by [`scripts/end-to-end.sh`](../scripts/end-to-end.sh) in the "End to end" CI job. |

The schema's limits are written from the server's validation code. Each
invalid fixture breaks one, so the conformance tests hold those to the
server; a limit with no fixture is held only by review.

The SDK encodes canonically (keys sorted, no whitespace, slashes
unescaped), so a given report always encodes to the same bytes. A backend
must not depend on that: key order and whitespace carry no meaning.

Some rules are beyond JSON Schema, so the schema accepts a few bodies a
backend must still refuse: U+0000 in any string, frame depths that skip a
level, more than 10,000 frames in one call stack tree across all its
threads, symbol offsets out of order, a binary UUID twice in one symbols
upload, an integer beyond a signed 64-bit one, and a report for another
app's bundle ID. Those with fixtures are marked `"matchesSchema": true` and
carry a 4xx status. The schema's `maxLength` counts code points, never
fewer than the characters the server counts, so a string within it is
within the server's limit; the SDK trims free text to that many code
points.

## Testing a backend with the fixtures

Register an app with the bundle ID `com.example.demo`, then post each
fixture with its key and compare the status with the manifest's:

```sh
curl -s -o /dev/null -w '%{http_code}\n' \
  -H 'Content-Type: application/json' -H "X-API-Key: $INGEST_KEY" \
  --data-binary @Spec/fixtures/reports/crash.json \
  https://debris.example.com/api/v1/reports
```

A backend may answer 400 or 422 to any body the manifest gives either: the
SDK treats them alike. Either needs the contract's `Error` body, or the SDK
keeps the report and sends it again. Post a valid fixture again and the
answer is its `replay`: every report row counted as a duplicate, or the
symbol map replaced by its copy. Symbol fixtures need the symbols key.

DebrisServer's `ContractConformanceTests` (in `Server/Tests/AppTests`) do
exactly this on every CI run that touches the server or `Spec/`.

## Changing the contract

1. Change the wire models in `Sources/DebrisModels` (or
   `Sources/DebrisSymbolsKit` for symbols), and the server's validation to
   match.
2. Change the fixture values in
   `Tests/DebrisModelsTests/ContractFixtures.swift` (or the symbols
   suite), then write the fixtures again:

   ```sh
   DEBRIS_WRITE_FIXTURES=1 swift test --filter ContractFixtureTests
   ```

   That run only writes; run it again without the variable to check the
   new fixtures. Three invalid fixtures are hand-written, because the SDK can't produce
   them (`reports-truncated`, `reports-missing-app-version` and
   `reports-frame-depth-gap`); the writer leaves them alone, and
   `ContractFixtures.handWritten` lists them. The tests fail on any
   fixture in the manifest that is neither generated nor listed there.
3. Update `openapi.yaml` and `fixtures/manifest.json`, then run the
   checker. It needs Python 3.12 or later; the `python3` that comes with
   Xcode's command-line tools is older.

   ```sh
   python3 -m venv .venv
   .venv/bin/pip install --require-hashes -r Spec/tools/requirements.txt
   .venv/bin/python Spec/tools/check.py
   ```

4. A change that a backend running the current contract would refuse needs
   a new `schemaVersion`. Record each schema change in
   [CHANGELOG.md](../CHANGELOG.md), with the releases that speak it.

`tools/requirements.txt` pins the checker's dependencies with hashes.
Change `tools/requirements.in` and regenerate it with
`uv pip compile --generate-hashes --python-version 3.12 requirements.in -o requirements.txt`
(in `tools/`).

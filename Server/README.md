# DebrisServer

Vapor 4 + PostgreSQL server for [Debris](../Debris) crash reports: an ingest
API, and a self-contained web dashboard (server-rendered SVG charts, zero
JavaScript, no external assets) for browsing crashes, hangs, and crash groups.

## Development

The repos must be checked out as siblings — `Package.swift` depends on
`../Debris` for the shared `DebrisModels` wire contract.

```sh
docker compose up -d          # app :8080, postgres :5433, pgadmin :5051
open http://localhost:8080    # dashboard (password: DASHBOARD_PASSWORD)
```

The compose app container is for full-environment parity. The fast inner loop
is native, against the compose postgres:

```sh
docker compose up -d postgres
swift run App migrate --yes
DASHBOARD_PASSWORD=... swift run App serve
swift test                    # uses the debris_test database
```

Host ports 5433/5051 leave the defaults (5432/5050) free for a Postgres or
pgAdmin already running on your machine.

## Registering an app

```sh
swift run App register-app --name Demo --bundle-id com.example.demo
```

Then open Dashboard ▸ Apps and download the generated `DebrisConfig.plist`
(endpoint URL from `PUBLIC_BASE_URL`, the API key, and the collected kinds) —
bundle it with the iOS app. `rotate-key --bundle-id ...` invalidates a leaked
key. The key is a low-privilege ingest token: it can only submit reports for
its own bundle ID.

## API

| | | |
|---|---|---|
| `POST /api/v1/reports` | `X-API-Key` | `CrashReportSubmission` JSON. `202 {accepted, duplicates}`; retried batches are idempotent (`reportID` dedup). `400` undecodable, `401` bad key, `403` bundle mismatch, `413` >5 MB, `422` invalid. |
| `GET /api/v1/health` | — | Liveness. |

## Privacy properties

- No device or install identifiers anywhere in the schema; reports are
  uncorrelatable across launches.
- Client IPs are never read (`remoteAddress` is unused), stored, or logged;
  there is no access-log middleware. Configure any fronting proxy accordingly.
- `received_on` is a DATE, not a timestamp; diagnostic windows are day-coarse.
- The dashboard makes zero external requests (vendored CSS, inline SVG, system
  fonts) and sends `default-src 'self'` CSP.
- Retention: `swift run App purge --older-than-days 90` (cron it).

## Deployment

Serve behind TLS. Set `DATABASE_URL`, `DASHBOARD_PASSWORD`, `PUBLIC_BASE_URL`
(public HTTPS origin, baked into generated plists), and optionally `LOG_LEVEL`.
The Docker entrypoint applies migrations, then starts the server. For image
builds outside this checkout, pin `DebrisModels` to a tagged git URL instead of
the path dependency and drop the parent-directory build context.

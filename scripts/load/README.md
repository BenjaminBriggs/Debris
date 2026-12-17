# Load tools

What the scale plan's numbers were measured with. They run against a
throwaway database only: the seeding script drops and recreates it.

| File | What it does |
| --- | --- |
| `seed-pool.sql` | Builds pools of realistic payloads once, in a template database |
| `seed-fleet.sh` | Seeds one app's reports for a synthetic fleet: daily devices × days |
| `ingest_load.py` | Uploads like the SDK does, flat out or at a fixed rate |
| `dashboard_times.py` | Times each dashboard page |
| `prototypes/` | Measured designs that are not part of the server (below) |

```sh
docker network create debris-bench
docker run -d --name debris-bench-pg --network debris-bench --shm-size 64m \
  -e POSTGRES_USER=debris -e POSTGRES_PASSWORD=bench -e POSTGRES_DB=debris postgres:17.12
docker build -f Server/Dockerfile -t debris-server:bench .

# The template: the schema, then the payload pools.
docker run --rm --network debris-bench \
  -e DATABASE_URL=postgres://debris:bench@debris-bench-pg:5432/debris \
  --entrypoint ./App debris-server:bench migrate-locked --env development
docker exec -i debris-bench-pg psql -U debris -d debris < scripts/load/seed-pool.sql

# 10,000 daily devices, 180 days, 50 diagnostics a day per 1,000 devices: about 3 GB.
scripts/load/seed-fleet.sh bench_s 10000 180 50
```

Then run the server against `bench_s` with `INGEST_DAILY_ROW_LIMIT` and
`INGEST_DAILY_BYTE_LIMIT` raised, and point the two Python scripts at it.
Seeded apps use the key `dbr_bench0` (bundle `com.example.bench0`) up to
`dbr_bench39`, and the dashboard session cookie is `bench-session`.

Prototypes:

- `rollup.sql`, `rollup-read.sql`: daily summaries rebuilt from a day's raw
  rows, and the dashboard's questions asked of them.
- `sharded-quota.diff`: the per-app quota counter spread over 16 rows. Needs a
  `shard smallint NOT NULL DEFAULT 0` column and `UNIQUE (app_id, day, shard)`.
- `mixed-rates.sql`: what one weight per device does to crash-free users when
  metrics and crashes are sampled at different rates.

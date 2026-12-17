# Load tools

What the numbers in [docs/scale.md](../../docs/scale.md) were measured with. They run against a
throwaway database only: the seeding script drops and recreates it.

| File | What it does |
| --- | --- |
| `seed-pool.sql` | Builds pools of realistic payloads once, in a template database |
| `seed-fleet.sh` | Seeds one app's reports for a synthetic fleet: daily devices × days |
| `ingest_load.py` | Uploads like the SDK does, flat out or at a fixed rate |
| `dashboard_times.py` | Times each dashboard page |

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

Then run the server on that database, with the daily limits out of the way
and as much CPU and memory as you want to test:

```sh
docker run -d --name debris-bench --network debris-bench --cpus 2 --memory 512m \
  -p 127.0.0.1:18080:8080 \
  -e DATABASE_URL=postgres://debris:bench@debris-bench-pg:5432/bench_s \
  -e INGEST_DAILY_ROW_LIMIT=2000000000 -e INGEST_DAILY_BYTE_LIMIT=2000000000000 \
  --entrypoint ./App debris-server:bench serve --env development --hostname 0.0.0.0 --port 8080
```

Its first job is to add up every seeded day; the log says when it is done.
Raw metrics older than `METRICS_RAW_DAYS` are then deleted, as in real use.

```sh
scripts/load/dashboard_times.py --url http://127.0.0.1:18080 --session bench-session \
  --app 00000000-0000-4000-8000-000000000000
scripts/load/ingest_load.py --url http://127.0.0.1:18080 --key dbr_bench0 \
  --bundle-id com.example.bench0 --connections 64 --duration 20
```

Seeded apps use the key `dbr_bench0` (bundle `com.example.bench0`) up to
`dbr_bench39`, and the dashboard session cookie is `bench-session`.

A laptop's disk commits faster than a cloud database with a standby. To add
2 ms to every commit:

```sql
ALTER SYSTEM SET commit_delay = 2000;
ALTER SYSTEM SET commit_siblings = 0;
SELECT pg_reload_conf();
```

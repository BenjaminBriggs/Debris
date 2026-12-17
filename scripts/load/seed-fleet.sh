#!/usr/bin/env bash
# Seeds one app's reports for a synthetic fleet, day by day as ingest would.
#   seed-fleet.sh <db> <daily devices> <days> <diagnostics per 1000 devices> [workers]
set -euo pipefail
export BENCH_PG=${BENCH_PG:-debris-bench-pg}
db=$1 dau=$2 days=$3 per1000=$4 workers=${5:-8}
psqlc() { docker exec -i "$BENCH_PG" psql -U debris -d "$db" -q -v ON_ERROR_STOP=1 "$@"; }
docker exec "$BENCH_PG" psql -U debris -d debris -q -c "DROP DATABASE IF EXISTS $db" -c "CREATE DATABASE $db TEMPLATE debris"
psqlc <<SQL
INSERT INTO apps (id, name, bundle_id, created_on, api_key_digest, sample_rate)
SELECT ('00000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid, 'Bench ' || n, 'com.example.bench' || n,
       CURRENT_DATE - 365, encode(sha256(convert_to('dbr_bench' || n, 'UTF8')), 'hex'), 1 FROM generate_series(0, 39) n;
INSERT INTO dashboard_access VALUES (gen_random_uuid(), 'bench@example.com', 'admin', now());
INSERT INTO _fluent_sessions VALUES (gen_random_uuid(), 'bench-session', jsonb_build_object('debris_authenticated','true','debris_email','bench@example.com','debris_expires', (extract(epoch from now()) + 604800)::text));
CREATE SCHEMA seedidx;
CREATE TABLE seedidx.defs AS SELECT indexrelid::regclass::text AS name, pg_get_indexdef(indexrelid) AS def
  FROM pg_index WHERE indrelid IN ('crash_reports'::regclass,'metrics_reports'::regclass)
  AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = indexrelid);
CREATE TABLE seedidx.cons AS SELECT conname, conrelid::regclass::text AS tbl, pg_get_constraintdef(oid) AS def FROM pg_constraint
  WHERE conrelid IN ('crash_reports'::regclass,'metrics_reports'::regclass) AND contype IN ('p','u','f');
DO \$\$ DECLARE r record; BEGIN
  FOR r IN SELECT * FROM seedidx.cons LOOP EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', r.tbl, r.conname); END LOOP;
  FOR r IN SELECT * FROM seedidx.defs LOOP EXECUTE 'DROP INDEX ' || r.name; END LOOP; END \$\$;
-- A device's token for the 30-day epoch that day falls in; epochs are staggered per device.
CREATE FUNCTION seedidx.token(device bigint, day int) RETURNS uuid LANGUAGE sql IMMUTABLE AS
  \$\$ SELECT md5(device::text || ':' || ((day + device % 30) / 30)::text)::uuid \$\$;
-- 40% of a day's devices are a loyal core; the rest are drawn from 3.1x as many occasional ones.
CREATE FUNCTION seedidx.device(k bigint, dau bigint) RETURNS bigint LANGUAGE sql VOLATILE AS
  \$\$ SELECT CASE WHEN k <= dau * 0.4 THEN k ELSE (dau * 0.4)::bigint + (random() * dau * 3.1)::bigint END \$\$;
-- A release every 14 days: 70% on the current one, then geometric.
CREATE FUNCTION seedidx.version(day int) RETURNS int LANGUAGE sql VOLATILE AS
  \$\$ SELECT GREATEST(day / 14 - LEAST(floor(-ln(1 - random()) / 1.2)::int, 8), 0) \$\$;
SQL
load_day() {
  local ago=$1 day=$((400 - $1))
  psqlc <<SQL
SET jit = off; SET synchronous_commit = off; SET work_mem = '256MB'; SET max_parallel_workers_per_gather = 0;
INSERT INTO metrics_reports
SELECT gen_random_uuid(), gen_random_uuid(), '00000000-0000-4000-8000-000000000000', CURRENT_DATE - $ago, CURRENT_DATE - $ago - 1, CURRENT_DATE - $ago,
  '9.' || v || '.0', (1000 + v)::text, '27.' || (o % 4), 'iOS', 'iPhone' || (12 + m % 8) || ',' || (1 + m % 4), b < 0.01, false, p.payload, seedidx.token(dev, $day), NULL
FROM (SELECT (floor(random() * 5000))::int AS pi, seedidx.version($day) AS v, (random()*9)::int AS o, (random()*31)::int AS m, random() AS b, seedidx.device(k, $dau) AS dev
      FROM generate_series(1, $dau) k OFFSET 0) d JOIN seedpool.metrics p ON p.i = d.pi;
INSERT INTO crash_reports
SELECT gen_random_uuid(), gen_random_uuid(), 0, '00000000-0000-4000-8000-000000000000', p.kind, '9.' || v || '.0', (1000 + v)::text, '27.' || (o % 4), 'iPhone' || (12 + m % 8) || ',' || (1 + m % 4),
  (p.raw->>'signal')::int, (p.raw->>'exceptionType')::int, (p.raw->>'exceptionCode')::int, p.raw->>'terminationReason', (p.raw->>'hangDurationSeconds')::float8,
  encode(sha256(convert_to(p.kind || (p.i / 8), 'UTF8')), 'hex'), CURRENT_DATE - $ago - 1, CURRENT_DATE - $ago, CURRENT_DATE - $ago, p.raw, p.crumbs, p.raw->>'terminationCategory', b < 0.01, 'iOS', b < 0.2,
  seedidx.token(dev, $day), NULL
-- kinds 8% crash, 60% hang, 12% memory, 20% non-fatal; signatures follow a power law
FROM (SELECT (4 * floor(1000 * power(random(), 3)))::int + CASE WHEN r < 0.08 THEN 0 WHEN r < 0.68 THEN 1 WHEN r < 0.8 THEN 2 ELSE 3 END AS pi, v, o, m, b, dev FROM (
      SELECT random() AS r, seedidx.version($day) AS v, (random()*9)::int AS o, (random()*31)::int AS m, random() AS b, seedidx.device((random()*$dau)::bigint, $dau) AS dev
      FROM generate_series(1, ($dau::bigint * $per1000 / 1000)) k OFFSET 0) x OFFSET 0) d JOIN seedpool.diag p ON p.i = d.pi;
SQL
}
export -f load_day psqlc; export db dau per1000
seq 0 $((days - 1)) | sort -rn | xargs -P "$workers" -I{} bash -c 'load_day {}'
psqlc <<SQL
SET maintenance_work_mem = '2GB'; SET max_parallel_maintenance_workers = 4;
DO \$\$ DECLARE r record; BEGIN
  FOR r IN SELECT * FROM seedidx.cons WHERE def NOT LIKE 'FOREIGN%' LOOP EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I %s', r.tbl, r.conname, r.def); END LOOP;
  FOR r IN SELECT * FROM seedidx.cons WHERE def LIKE 'FOREIGN%' LOOP EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I %s', r.tbl, r.conname, r.def); END LOOP;
  FOR r IN SELECT * FROM seedidx.defs LOOP EXECUTE r.def; END LOOP; END \$\$;
INSERT INTO group_states (id, app_id, signature, state, resolved_in_app_version, updated_on)
SELECT gen_random_uuid(), '00000000-0000-4000-8000-000000000000', signature, (ARRAY['resolved','ignored','regressed'])[1 + (row_number() OVER ()) % 3], '9.26.0', CURRENT_DATE
FROM (SELECT DISTINCT signature FROM crash_reports TABLESAMPLE SYSTEM (5) LIMIT 60) s;
VACUUM (ANALYZE) metrics_reports; VACUUM (ANALYZE) crash_reports;
SQL
psqlc -c "SELECT relname, n_live_tup, pg_size_pretty(pg_table_size(relid)) AS heap_toast, pg_size_pretty(pg_indexes_size(relid)) AS indexes FROM pg_stat_user_tables WHERE relname IN ('metrics_reports','crash_reports')"

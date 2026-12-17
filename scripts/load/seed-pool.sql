SET jit = off; SET work_mem = '256MB';
-- Pools of realistic payloads, so loading 10^7 rows doesn't build jsonb per row.
-- A day of use: 2-12 foreground exits, a few launches and resumes, some hangs.
-- MetricKit histogram buckets are narrow (10 ms), so a device's day has about
-- one bucket per event.
CREATE SCHEMA IF NOT EXISTS seedpool;
CREATE OR REPLACE FUNCTION seedpool.hist(n int, lo numeric, spread numeric) RETURNS jsonb LANGUAGE sql VOLATILE AS $$
  SELECT jsonb_build_object('buckets', COALESCE(jsonb_agg(jsonb_build_object('lower', b/100.0, 'upper', (b+1)/100.0, 'count', c) ORDER BY b), '[]'::jsonb))
  FROM (SELECT floor((lo + spread * power(random(), 3)) * 100)::int AS b, count(*)::int AS c FROM generate_series(1, n) GROUP BY 1) x
$$;
DROP TABLE IF EXISTS seedpool.metrics;
CREATE TABLE seedpool.metrics AS
SELECT i, jsonb_strip_nulls(jsonb_build_object(
  'hangTime', CASE WHEN random() < 0.5 THEN seedpool.hist(1 + (random()*3 + i*0)::int, 0.25, 2) END,
  'hitchTime', jsonb_build_object('hitchRatio', round((random()*0.03)::numeric,5), 'totalAnimationTimeSeconds', round((random()*300)::numeric,2), 'totalHitchTimeSeconds', round((random()*3)::numeric,3)),
  'scrollHitchTime', jsonb_build_object('hitchRatio', round((random()*0.03)::numeric,5), 'totalScrollTimeSeconds', round((random()*100)::numeric,2), 'totalHitchTimeSeconds', round((random()*2)::numeric,3)),
  'applicationResumeTime', seedpool.hist(2 + (random()*8 + i*0)::int, 0.05, 1),
  'timeToFirstDraw', seedpool.hist(1 + (random()*3 + i*0)::int, 0.3, 2),
  'optimizedTimeToFirstDraw', CASE WHEN random() < 0.6 THEN seedpool.hist(1 + (random()*2 + i*0)::int, 0.2, 1) END,
  'extendedLaunch', CASE WHEN random() < 0.3 THEN seedpool.hist(1 + (random()*2 + i*0)::int, 0.5, 3) END)
  || jsonb_build_object(
  'foregroundTermination', jsonb_build_object('normalTerminationCount', 1 + (random()*6)::int, 'memoryLimitTerminationCount', (random() < 0.01)::int,
     'badAccessTerminationCount', (random() < 0.004)::int, 'abnormalTerminationCount', (random() < 0.003)::int, 'illegalInstructionTerminationCount', (random() < 0.002)::int, 'watchdogTerminationCount', (random() < 0.002)::int),
  'backgroundTermination', jsonb_build_object('normalTerminationCount', (random()*4)::int, 'memoryLimitTerminationCount', (random() < 0.02)::int, 'highCPUTerminationCount', 0, 'systemPressureTerminationCount', (random()*2)::int,
     'badAccessTerminationCount', 0, 'abnormalTerminationCount', 0, 'illegalInstructionTerminationCount', 0, 'watchdogTerminationCount', (random() < 0.005)::int, 'fileLockTerminationCount', 0, 'taskTimeoutTerminationCount', (random() < 0.01)::int))) AS payload
FROM generate_series(0, 4999) i;
ALTER TABLE seedpool.metrics ADD PRIMARY KEY (i);

-- Call stacks: 40 binaries. A crash carries every thread (12-34 threads,
-- 4-30 frames each); a hang or CPU exception one deep main thread; an OOM or
-- non-fatal one shorter stack.
DROP TABLE IF EXISTS seedpool.bin;
CREATE TABLE seedpool.bin AS SELECT b, upper(md5('bin'||b)::uuid::text) AS uuid,
  (ARRAY['NewsApp','UIKitCore','SwiftUI','CoreFoundation','libdispatch.dylib','libsystem_kernel.dylib','libsystem_pthread.dylib','Foundation','CFNetwork','QuartzCore'])[1 + b % 10] || CASE WHEN b >= 10 THEN b::text ELSE '' END AS name
FROM generate_series(0, 39) b;
CREATE OR REPLACE FUNCTION seedpool.tree(threads int, minf int, maxf int, salt int) RETURNS jsonb LANGUAGE sql VOLATILE AS $$
  WITH f AS (
    SELECT t, d, (floor(40 * power(random(), 2)))::int AS b, (random()*20000000)::bigint AS o
    FROM generate_series(1, threads) t, LATERAL generate_series(0, minf + (floor(random()*(maxf-minf+1)) + t*0 + salt*0)::int - 1) d
  ), th AS (
    SELECT t, jsonb_agg(jsonb_build_object('binaryUUID', bin.uuid, 'depth', d, 'offsetIntoBinaryTextSegment', o) ORDER BY d) AS frames
    FROM f JOIN seedpool.bin bin ON bin.b = f.b GROUP BY t)
  SELECT jsonb_build_object('callStackPerThread', true,
    'threads', (SELECT jsonb_agg(CASE WHEN t = 1 THEN jsonb_build_object('frames', frames, 'threadAttributed', true) ELSE jsonb_build_object('frames', frames) END ORDER BY t) FROM th),
    'binaryInfo', (SELECT jsonb_object_agg(uuid, jsonb_build_object('name', name)) FROM seedpool.bin WHERE b IN (SELECT b FROM f)))
$$;
DROP TABLE IF EXISTS seedpool.diag;
CREATE TABLE seedpool.diag AS
SELECT i, kind,
  jsonb_strip_nulls(jsonb_build_object('kind', kind,
    'terminationReason', CASE WHEN kind='crash' THEN 'Namespace SIGNAL, Code 11 Segmentation fault: 11' END,
    'terminationCategory', CASE WHEN kind='crash' THEN 'badAccess' WHEN kind='memoryException' THEN 'memoryResourceLimit' END,
    'exceptionType', CASE WHEN kind='crash' THEN 1 END, 'exceptionCode', CASE WHEN kind='crash' THEN 1 END, 'signal', CASE WHEN kind='crash' THEN 11 END,
    'hangDurationSeconds', CASE WHEN kind='hang' THEN round((1+random()*8)::numeric,2) END,
    'nonFatalMessage', CASE WHEN kind='nonFatal' THEN 'Image decode failed for lead asset' END,
    'nonFatalKey', CASE WHEN kind='nonFatal' THEN 'image.decode.'||(i%20) END,
    'callStackTree', CASE kind WHEN 'crash' THEN seedpool.tree(12+(random()*22)::int, 4, 30, i) WHEN 'hang' THEN seedpool.tree(1, 30, 70, i) ELSE seedpool.tree(1, 15, 40, i) END)) AS raw,
  CASE WHEN kind <> 'hang' THEN (SELECT jsonb_agg(jsonb_build_object('message','screen.'||(random()*50)::int||' opened','sessionOffsetSeconds',round((s*7.3)::numeric,1))) FROM generate_series(1, 20 + i*0) s) END AS crumbs
FROM (SELECT i, (ARRAY['crash','hang','memoryException','nonFatal'])[1 + i % 4] AS kind FROM generate_series(0, 3999) i) k;
ALTER TABLE seedpool.diag ADD PRIMARY KEY (i);
SELECT kind, count(*), round(avg(length(raw::text))) AS json_chars, round(avg(pg_column_size(raw))) AS stored_bytes, round(avg((SELECT sum(jsonb_array_length(t->'frames')) FROM jsonb_array_elements(raw->'callStackTree'->'threads') t))) AS frames FROM seedpool.diag GROUP BY 1;
SELECT round(avg(length(payload::text))) AS json_chars, round(avg(pg_column_size(payload))) AS stored_bytes FROM seedpool.metrics;

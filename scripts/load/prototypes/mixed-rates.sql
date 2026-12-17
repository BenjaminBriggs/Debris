-- 200,000 devices, 2% of which crashed. Each device has one roll (the SDK's
-- install-cohort roll); it sends metrics when roll < metrics rate and crashes
-- when roll < crash rate. Then the server's own userCounts query (StatsQueries.swift).
\set QUIET on
CREATE TEMP TABLE fleet AS SELECT i, md5('t'||i)::uuid AS token, random() AS roll, random() < 0.02 AS crashed, random() < 0.9 AS uses_metrics FROM generate_series(1, 200000) i;
CREATE TEMP TABLE result(metrics_rate numeric, crash_rate numeric, estimator text, active bigint, crashed bigint);
DO $$ DECLARE r record; BEGIN
 FOR r IN SELECT * FROM (VALUES (1.0,1.0),(0.1,0.1),(0.5,1.0),(0.1,1.0),(0.02,1.0)) v(m,c) LOOP
  -- today's query: max(1/rate) per token over both tables
  INSERT INTO result SELECT r.m, r.c, 'today', round(sum(w)), round(sum(w) FILTER (WHERE crashed)) FROM (
    SELECT token, max(w) AS w, bool_or(crashed) AS crashed FROM (
      SELECT token, 1/r.m AS w, false AS crashed FROM fleet WHERE roll < r.m
      UNION ALL SELECT token, 1/r.c, true FROM fleet WHERE crashed AND roll < r.c) s GROUP BY token) t;
  -- proposed: each side weighted by its own table's rate
  INSERT INTO result SELECT r.m, r.c, 'own rates', (SELECT round(count(*)/r.m) FROM fleet WHERE roll < r.m), (SELECT round(count(*)/r.c) FROM fleet WHERE crashed AND roll < r.c);
 END LOOP; END $$;
SELECT 'true' AS estimator, count(*) AS active, count(*) FILTER (WHERE crashed) AS crashed, round(100.0*(1 - count(*) FILTER (WHERE crashed)::numeric/count(*)),2) AS crash_free_users FROM fleet;
SELECT estimator, metrics_rate, crash_rate, active, crashed, round(100*(1-crashed::numeric/active),2) AS crash_free_users FROM result ORDER BY 1 DESC, 3, 2 DESC;

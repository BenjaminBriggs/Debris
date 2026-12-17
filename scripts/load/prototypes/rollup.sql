-- Prototype: summaries rebuilt one day at a time from the day's raw rows.
-- received_on is the day a row arrived, so a past day never gains rows: it is
-- summarized once, and only today is ever rebuilt.
CREATE SCHEMA IF NOT EXISTS proto;
CREATE TABLE IF NOT EXISTS proto.metrics_daily (app_id uuid, day date, app_version text, testflight bool, reports bigint, sessions bigint, crashes bigint, fg bigint[], bg bigint[], PRIMARY KEY (app_id, day, app_version, testflight));
CREATE TABLE IF NOT EXISTS proto.histogram_daily (app_id uuid, day date, app_version text, testflight bool, family text, lower float8, upper float8, count bigint);
CREATE INDEX IF NOT EXISTS h_app_day ON proto.histogram_daily (app_id, day);
CREATE TABLE IF NOT EXISTS proto.reports_daily (app_id uuid, day date, signature text, kind text, app_version text, build_number text, os_version text, device_model text, testflight bool, count bigint);
CREATE INDEX IF NOT EXISTS r_app_day ON proto.reports_daily (app_id, day);
-- One row per install token, so distinct devices never need the raw rows.
-- Two weights: metrics and crashes may be sampled at different rates. They are
-- float8 because a sum of real stops counting past 16.7 million devices.
CREATE TABLE IF NOT EXISTS proto.device_tokens (app_id uuid, install_token uuid, last_day date, app_version text, metrics_weight float8, crash_weight float8, crashed_on date, PRIMARY KEY (app_id, install_token));
CREATE OR REPLACE PROCEDURE proto.rebuild(d date) LANGUAGE plpgsql AS $$
DECLARE t timestamptz := clock_timestamp(); BEGIN
  DELETE FROM proto.metrics_daily WHERE day = d; DELETE FROM proto.histogram_daily WHERE day = d; DELETE FROM proto.reports_daily WHERE day = d;
  INSERT INTO proto.metrics_daily
  SELECT app_id, received_on, COALESCE(app_version, ''), COALESCE(is_testflight_app, false), round(sum(w)),
    round(sum(w*(f[1]+f[2]+f[3]+f[4]+f[5]+f[6]))), round(sum(w*(f[3]+f[4]+f[5]+f[6]))),
    ARRAY[round(sum(w*f[1])), round(sum(w*f[2])), round(sum(w*f[3])), round(sum(w*f[4])), round(sum(w*f[5])), round(sum(w*f[6]))]::bigint[], NULL
  FROM (SELECT app_id, received_on, app_version, is_testflight_app, 1/COALESCE(sample_rate,1) AS w,
      ARRAY[(p->>'normalTerminationCount')::bigint,(p->>'memoryLimitTerminationCount')::bigint,(p->>'badAccessTerminationCount')::bigint,(p->>'abnormalTerminationCount')::bigint,(p->>'illegalInstructionTerminationCount')::bigint,(p->>'watchdogTerminationCount')::bigint] AS f
    FROM metrics_reports, LATERAL (SELECT payload->'foregroundTermination' AS p) x WHERE received_on = d OFFSET 0) s
  GROUP BY 1,2,3,4;
  RAISE NOTICE 'terminations %', clock_timestamp() - t; t := clock_timestamp();
  INSERT INTO proto.histogram_daily
  SELECT app_id, received_on, app_version, COALESCE(is_testflight_app,false), family, (b->>'lower')::float8, (b->>'upper')::float8, round(sum((b->>'count')::bigint / COALESCE(sample_rate,1)))
  FROM metrics_reports, LATERAL (VALUES ('hangTime'),('applicationResumeTime'),('timeToFirstDraw'),('optimizedTimeToFirstDraw'),('extendedLaunch')) fam(family), LATERAL jsonb_array_elements(payload->family->'buckets') b
  WHERE received_on = d GROUP BY 1,2,3,4,5,6,7;
  RAISE NOTICE 'histograms %', clock_timestamp() - t; t := clock_timestamp();
  INSERT INTO proto.reports_daily
  SELECT app_id, received_on, signature, kind, app_version, build_number, os_version, device_model, COALESCE(is_testflight_app,false), round(sum(1/COALESCE(sample_rate,1)))
  FROM crash_reports WHERE received_on = d GROUP BY 1,2,3,4,5,6,7,8,9;
  RAISE NOTICE 'diagnostics %', clock_timestamp() - t; t := clock_timestamp();
  INSERT INTO proto.device_tokens AS t
  SELECT app_id, install_token, d, max(app_version), max(mw), max(cw), CASE WHEN bool_or(crashed) THEN d END FROM (
    SELECT app_id, install_token, app_version, 1/COALESCE(sample_rate,1) AS mw, NULL::float8 AS cw, false AS crashed FROM metrics_reports WHERE received_on = d AND install_token IS NOT NULL AND COALESCE(is_testflight_app,false) = false
    UNION ALL SELECT app_id, install_token, app_version, NULL, 1/COALESCE(sample_rate,1), kind = 'crash' FROM crash_reports WHERE received_on = d AND install_token IS NOT NULL AND COALESCE(is_testflight_app,false) = false) s
  GROUP BY app_id, install_token
  ON CONFLICT (app_id, install_token) DO UPDATE SET last_day = EXCLUDED.last_day, app_version = EXCLUDED.app_version,
    metrics_weight = GREATEST(t.metrics_weight, EXCLUDED.metrics_weight), crash_weight = GREATEST(t.crash_weight, EXCLUDED.crash_weight), crashed_on = COALESCE(EXCLUDED.crashed_on, t.crashed_on);
  RAISE NOTICE 'tokens %', clock_timestamp() - t;
END $$;

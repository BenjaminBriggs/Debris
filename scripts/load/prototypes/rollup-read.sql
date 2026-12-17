\timing on
\echo '1 crash-free sessions, 30 days, per app/version/channel (today: channelSums)'
SELECT count(*) FROM (SELECT app_id, app_version, testflight, sum(sessions), sum(crashes) FROM proto.metrics_daily WHERE day > CURRENT_DATE - 30 GROUP BY 1,2,3) x;
\echo '2 latest version per app (today: latestVersions + testFlightOnly)'
SELECT count(*) FROM (SELECT app_id, app_version, max(day), bool_and(testflight) FROM proto.metrics_daily GROUP BY 1,2) x;
\echo '3 five merged histograms, 30 days (today: mergedHistograms)'
SELECT family, count(*) FROM (SELECT family, lower, upper, sum(count) FROM proto.histogram_daily WHERE app_id = '00000000-0000-4000-8000-000000000000' AND day > CURRENT_DATE - 30 GROUP BY 1,2,3) x GROUP BY 1;
\echo '4 crash groups, 30 days, top 100 (today: groups)'
SELECT count(*) FROM (SELECT app_id, signature, min(kind), sum(count) c, min(day), max(day), count(DISTINCT app_version) FROM proto.reports_daily WHERE app_id = '00000000-0000-4000-8000-000000000000' GROUP BY 1,2 ORDER BY c DESC LIMIT 100) x;
\echo '5 crash-free users, 30 days, own rates (today: userCounts)'
SELECT round(sum(metrics_weight)) AS active, round(sum(crash_weight) FILTER (WHERE crashed_on > CURRENT_DATE - 30)) AS crashed, count(*) AS tokens FROM proto.device_tokens WHERE app_id = '00000000-0000-4000-8000-000000000000' AND last_day > CURRENT_DATE - 30;

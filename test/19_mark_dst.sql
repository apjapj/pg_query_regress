-- 19_mark_dst.sql: 0.3.0. query_regress_since() must take the mark's own snapshot as the baseline
-- even when a daylight saving change falls between the mark and the call. A window counted in days
-- would step the local calendar and land an hour off: on a snapshot after the deploy (spring) or
-- before the mark (autumn). The fixture rows are rolled back with this transaction.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

BEGIN;

SELECT plan(4);

-- Snapshots 60 minutes before the mark, at the mark, 30 minutes after it, and now.
CREATE TEMP TABLE t19_at AS
SELECT x.k, x.at FROM (VALUES
    ('before', now() - interval '100 days' - interval '60 minutes'),
    ('mark',   now() - interval '100 days'),
    ('after',  now() - interval '100 days' + interval '30 minutes'),
    ('now',    now())) AS x(k, at);
-- Make the times exact seconds apart regardless of the session TimeZone.
UPDATE t19_at SET at = now() - make_interval(secs => 8640000 + 3600) WHERE k = 'before';
UPDATE t19_at SET at = now() - make_interval(secs => 8640000) WHERE k = 'mark';
UPDATE t19_at SET at = now() - make_interval(secs => 8640000 - 1800) WHERE k = 'after';

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
SELECT at, now() - interval '200 days', 0 FROM t19_at;
WITH ids AS (SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT t.at, ids.dbid, 19001, true,
       CASE t.k WHEN 'before' THEN 100 WHEN 'mark' THEN 200 WHEN 'after' THEN 300 ELSE 400 END, 0,
       CASE t.k WHEN 'before' THEN 100 WHEN 'mark' THEN 200 WHEN 'after' THEN 1200 ELSE 1300 END,
       0, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL
  FROM t19_at t, ids;
INSERT INTO public.query_regress_mark (label, marked_at, sampled_at)
SELECT 'release dst', at, at FROM t19_at WHERE k = 'mark';

SET LOCAL TimeZone = 'Australia/Sydney';
SELECT is((SELECT baseline_at FROM public.query_regress_since('release dst') WHERE queryid = 19001),
          (SELECT at FROM t19_at WHERE k = 'mark'), 'Sydney: the baseline is the mark''s snapshot');
SET LOCAL TimeZone = 'Europe/Warsaw';
SELECT is((SELECT baseline_at FROM public.query_regress_since('release dst') WHERE queryid = 19001),
          (SELECT at FROM t19_at WHERE k = 'mark'), 'Warsaw: the baseline is the mark''s snapshot');
SET LOCAL TimeZone = 'America/New_York';
SELECT is((SELECT baseline_at FROM public.query_regress_since('release dst') WHERE queryid = 19001),
          (SELECT at FROM t19_at WHERE k = 'mark'), 'New York: the baseline is the mark''s snapshot');
-- From the mark: 200 calls and 1100 ms added, 5.5 ms per call against 1 ms before.
SELECT is((SELECT round(per_call_ratio::numeric, 2) FROM public.query_regress_since('release dst') WHERE queryid = 19001),
          5.50::numeric, 'the per-call ratio covers the whole time since the mark');

SELECT * FROM finish();
ROLLBACK;

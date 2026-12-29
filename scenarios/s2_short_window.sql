-- A window older than the first sample falls back to the oldest sample and says the comparison is
-- shorter than requested. The real interval is shown. The fixture is rolled back.
BEGIN;

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '1 day', 0),
       (now(), now() - interval '1 day', 0);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() - interval '2 days', ids.dbid, 9003, true,
       10, 10, 100, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 9003, true,
       20, 20, 500, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT queryid, shorter_than_window, observed_interval,
       round(added_total_ms::numeric, 3) AS added_ms,
       certainty, unknowns
  FROM public.query_regress('3 days')
 ORDER BY rank NULLS LAST;

SELECT * FROM public.query_regress_text('3 days');

ROLLBACK;

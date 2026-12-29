-- A global pg_stat_statements reset between the snapshots makes the comparison not established, even
-- when the counters happen to be higher. The fixture is rolled back.
BEGIN;

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '3 days', 0),
       (now(), now() - interval '1 day', 0);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() - interval '2 days', ids.dbid, 9004, true,
       10, 10, 100, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 9004, true,
       20, 20, 500, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT queryid, certainty, added_total_ms, unknowns
  FROM public.query_regress()
 WHERE queryid = 9004;

SELECT * FROM public.query_regress_text();

ROLLBACK;

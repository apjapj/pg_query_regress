-- The ranking is by added total time, not by the largest per-call regression. A busy unchanged
-- statement can sit above a statement that became much slower. The fixture is rolled back.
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
SELECT now() - interval '2 days', ids.dbid, 9001, true,
       10000, 100000, 100000, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 9001, true,
       20000, 200000, 200000, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now() - interval '2 days', ids.dbid, 9002, true,
       10, 10, 100, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 9002, true,
       20, 10, 1000, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT rank, queryid, round(added_total_ms::numeric, 3) AS added_ms,
       round(per_call_ratio::numeric, 2) AS per_call_ratio, kind
  FROM public.query_regress()
 ORDER BY rank NULLS LAST;

SELECT * FROM public.query_regress_text();

ROLLBACK;

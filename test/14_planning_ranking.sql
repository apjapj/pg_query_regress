-- 14_planning_ranking.sql: added total time includes planning time and the ranking uses it.
-- A planning-heavy statement ranks above a statement with smaller added execution time.
-- The snapshot and history fixture rows are rolled back with this transaction.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

BEGIN;

SELECT plan(2);

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '3 days', 0),
       (now(), now() - interval '3 days', 0);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() - interval '2 days', ids.dbid, 14001, true,
       100, 100, 1000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 14001, true,
       200, 200, 1000, 500, 20, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now() - interval '2 days', ids.dbid, 14002, true,
       100, 100, 1000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 14002, true,
       200, 200, 1400, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT is(
    (SELECT round(added_total_ms::numeric, 3) FROM public.query_regress()
      WHERE queryid = 14001),
    500.000::numeric,
    'added total time includes planning time'
);

SELECT is(
    (SELECT rank FROM public.query_regress() WHERE queryid = 14001),
    1,
    'ranking uses added total time including planning time'
);

SELECT * FROM finish();
ROLLBACK;

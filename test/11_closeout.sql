-- 11_closeout.sql: the 2026-12-14 close-out findings that are behaviour, not documentation.
-- PQR-04: a NULL or negative prune interval is rejected and cannot delete current history.
-- PQR-07: the sampler refuses a standby or a read-only transaction with a clear prerequisite error.
-- PQR-08: the 35-day default removes only the snapshot older than 35 days.
-- The fixture is inserted inside this transaction and rolls back with it.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

BEGIN;

SELECT plan(9);

-- PQR-04 and PQR-08. The 36-day row is older than the default, the 34-day row and the current row
-- are inside it.
INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '36 days', now() - interval '40 days', 0),
       (now() - interval '34 days', now() - interval '40 days', 0),
       (now(), now() - interval '40 days', 0);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT s.sampled_at, ids.dbid, 11001, true,
       1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids, public.query_regress_snapshot s;

SELECT throws_ok(
    'SELECT * FROM public.query_regress_prune(NULL)',
    '22023', NULL,
    'a NULL prune interval is rejected'
);

SELECT throws_ok(
    'SELECT * FROM public.query_regress_prune(''-1 day'')',
    '22023', NULL,
    'a negative prune interval is rejected'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_snapshot),
    3::bigint,
    'the rejected intervals deleted no snapshot, including the current one'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_history WHERE queryid = 11001),
    3::bigint,
    'the rejected intervals deleted no history, including the current row'
);

SELECT is(
    (SELECT snapshots FROM public.query_regress_prune()),
    1::bigint,
    'the 35-day default removes exactly the snapshot older than 35 days'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_snapshot
      WHERE sampled_at >= now() - interval '35 days'),
    2::bigint,
    'the 34-day and current snapshots survive the default'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_history WHERE queryid = 11001),
    2::bigint,
    'the default keeps the history rows inside 35 days'
);

-- PQR-07. A read-only transaction is the primary-side half of the standby condition; the recovery
-- half is pg_is_in_recovery(), which a primary cannot set. The savepoint restores the GUC and the
-- rows the throwing statement would not have written.
SAVEPOINT read_only_probe;
SET LOCAL transaction_read_only = on;
SELECT throws_ok(
    'SELECT * FROM public.query_regress_sample(now())',
    '55000',
    NULL,
    'the sampler refuses a read-only transaction with a prerequisite error'
);
ROLLBACK TO SAVEPOINT read_only_probe;

SELECT ok(
    (SELECT count(*) FROM public.query_regress_snapshot) = 2,
    'the refused sample wrote no header row'
);

SELECT * FROM finish();
ROLLBACK;

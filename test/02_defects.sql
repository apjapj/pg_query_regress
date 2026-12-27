-- 02_defects.sql: the cases where the reader must say not established instead of inventing a
-- comparison. The snapshot and history inserts are rolled back.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

BEGIN;

SELECT plan(7);

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '3 days', 0);

SELECT is(
    (SELECT count(*) FROM public.query_regress()
      WHERE certainty = 'not established'
        AND 'fewer than two snapshots are present; the sample history does not cover the question' = ANY (unknowns)),
    1::bigint,
    'one snapshot is not established'
);

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now(), now() - interval '1 day', 0);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() - interval '2 days', ids.dbid, 1001, true,
       10, 10, 100, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 1001, true,
       20, 10, 400, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT is(
    (SELECT certainty FROM public.query_regress() WHERE queryid = 1001),
    'not established',
    'a global stats reset is not established'
);

DELETE FROM public.query_regress_history;
DELETE FROM public.query_regress_snapshot;
INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '1 day', 0),
       (now(), now() - interval '1 day', 1);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now(), ids.dbid, 1002, true,
       10, 10, 100, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT ok(
    (SELECT certainty = 'not established'
            AND 'pg_stat_statements deallocated entries; the statement may be new, evicted or both' = ANY (unknowns)
       FROM public.query_regress() WHERE queryid = 1002),
    'a statement absent at baseline after a deallocation is not established'
);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() - interval '2 days', ids.dbid, 1003, true,
       10, 10, 100, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 1003, true,
       10, 10, 200, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, now()
  FROM ids;

SELECT ok(
    (SELECT certainty = 'not established'
            AND 'the current counters started after the baseline; they are not comparable' = ANY (unknowns)
       FROM public.query_regress() WHERE queryid = 1003),
    'current counters that started after the baseline are not established'
);

CREATE ROLE qr_owner;
CREATE ROLE qr_reader;
GRANT EXECUTE ON FUNCTION public.query_regress(interval, double precision) TO qr_reader;
GRANT SELECT ON public.query_regress_snapshot, public.query_regress_history TO qr_reader;
SET LOCAL ROLE qr_owner;
SELECT count(*) FROM pg_catalog.pg_class;
RESET ROLE;
SET LOCAL ROLE qr_reader;

SELECT ok(
    EXISTS (
        SELECT 1 FROM public.query_regress()
         WHERE unattributed_rows > 0
    ),
    'without pg_read_all_stats the hidden current rows are not established'
);

RESET ROLE;

DROP EXTENSION pg_stat_statements;

SELECT is(
    (SELECT count(*) FROM public.query_regress()
      WHERE certainty = 'not established'
        AND 'pg_stat_statements is not installed; install and preload it, which this extension cannot do' = ANY (unknowns)),
    1::bigint,
    'a missing pg_stat_statements is not established'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_text() AS t(line)
      WHERE t.line LIKE 'not established:%'),
    1::bigint,
    'the text reader says why there is no comparison'
);

SELECT * FROM finish();
ROLLBACK;

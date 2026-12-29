-- 03_review_fixes.sql: the cross-review cases that are not covered by the first two test files.
-- The history inserts are rolled back.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
SET pg_stat_statements.track_utility = on;
CREATE TEMP TABLE qr_utility_probe (id int);

BEGIN;

SELECT plan(6);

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
SELECT now() - interval '2 days', ids.dbid, 0, true,
       10, 10, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 0, true,
       10, 10, 200, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now() - interval '2 days', ids.dbid, NULL, true,
       10, 10, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, NULL, true,
       10, 10, 200, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now() - interval '2 days', ids.dbid, 2001, true,
       100, 100, 1000, 0, 0, 0, 0, 0, 0, 0, 1, 0, 8192, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 2001, true,
       200, 100, 2100, 0, 0, 0, 0, 0, 0, 0, 100, 0, 819200, NULL::timestamptz
  FROM ids;

SELECT is(
    (SELECT count(*) FROM public.query_regress()
      WHERE unattributed_rows = 4),
    1::bigint,
    'the history rows with queryid NULL or 0 produce one counted not-established row'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress() WHERE queryid = 0),
    0::bigint,
    'queryid 0 history rows are never ranked'
);

SELECT is(
    (SELECT kind FROM public.query_regress() WHERE queryid = 2001),
    'more I/O',
    'WAL per call is part of the I/O classification'
);

SELECT ok(
    (SELECT hint LIKE '%WAL%' FROM public.query_regress() WHERE queryid = 2001),
    'the I/O hint names WAL'
);

SELECT is(
    (SELECT bool_and(certainty = 'not established')
       FROM public.query_regress('3 days')),
    true,
    'a short history is reported with certainty below derived'
);

SELECT ok(
    EXISTS (
        SELECT 1 FROM public.query_regress()
         WHERE unattributed_rows > 0
           AND array_to_string(unknowns, ' ') LIKE '%utility%'
    ),
    'the unattributed message names utility statements'
);

SELECT * FROM finish();
ROLLBACK;

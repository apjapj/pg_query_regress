-- 12_clean.sql: the "clean server with no regression" output decided 2026-12-14.
-- A clean row is emitted only when every reading the verdict depends on succeeded. Missing history,
-- zero calls, hidden rows, a reset, and a real regression must all suppress it.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

BEGIN;

SELECT plan(10);

-- Keep this transaction's own utility statements out of the live attribution check.
SELECT pg_stat_statements_reset();
SET LOCAL pg_stat_statements.track_utility = off;

-- No history yet: not established, and never clean.
SELECT is(
    (SELECT count(*) FROM public.query_regress() WHERE kind = 'no regression'),
    0::bigint,
    'no history yet is not clean'
);
SELECT is(
    (SELECT count(*) FROM public.query_regress() WHERE certainty = 'not established'),
    1::bigint,
    'no history yet is not established'
);

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '3 days', 0),
       (now(), now() - interval '3 days', 0);

WITH ids AS (SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows, total_exec_time, total_plan_time,
 shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
 temp_blks_read, temp_blks_written, wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() - interval '2 days', ids.dbid, 12001, true, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 12001, true, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT is(
    (SELECT count(*) FROM public.query_regress() WHERE kind = 'no regression'),
    0::bigint,
    'too few calls to compare is not clean'
);

DELETE FROM public.query_regress_history;

WITH ids AS (SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows, total_exec_time, total_plan_time,
 shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
 temp_blks_read, temp_blks_written, wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() - interval '2 days', ids.dbid, 12002, true, 10, 10, 100, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 12002, true, 20, 10, 200, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT is(
    (SELECT count(*) FROM public.query_regress() WHERE kind = 'no regression'),
    1::bigint,
    'a clean comparison emits one clean row'
);
SELECT ok(
    (SELECT certainty = 'measured'
            AND query LIKE 'no regression found:%compared 1 statement(s)%'
            AND query LIKE '%1 day%'
       FROM public.query_regress() WHERE kind = 'no regression'),
    'the clean row names the readers, window and statements compared'
);
SELECT ok(
    (SELECT bool_or(line LIKE 'no regression found:%compared 1 statement(s)%')
       FROM public.query_regress_text() AS t(line)),
    'the text reader prints the clean row'
);

-- A real regression must suppress the clean row.
UPDATE public.query_regress_history
   SET total_exec_time = 400
 WHERE queryid = 12002 AND sampled_at = now();

SELECT is(
    (SELECT count(*) FROM public.query_regress() WHERE kind = 'no regression'),
    0::bigint,
    'a real regression is not clean'
);
SELECT is(
    (SELECT count(*) FROM public.query_regress() WHERE queryid = 12002 AND certainty = 'derived'),
    1::bigint,
    'the regression is still reported as derived'
);

-- A stats reset suppresses it too.
UPDATE public.query_regress_snapshot SET stats_reset = now() WHERE sampled_at = now();
SELECT is(
    (SELECT count(*) FROM public.query_regress() WHERE kind = 'no regression'),
    0::bigint,
    'a statistics reset is not clean'
);

-- Restore the clean fixture, but add a hidden row by another role.
UPDATE public.query_regress_snapshot SET stats_reset = now() - interval '3 days';
UPDATE public.query_regress_history SET total_exec_time = 200 WHERE queryid = 12002 AND sampled_at = now();
DROP ROLE IF EXISTS qr_clean_owner;
DROP ROLE IF EXISTS qr_clean_reader;
CREATE ROLE qr_clean_owner;
CREATE ROLE qr_clean_reader;
GRANT EXECUTE ON FUNCTION public.query_regress(interval, double precision) TO qr_clean_reader;
GRANT SELECT ON public.query_regress_snapshot, public.query_regress_history TO qr_clean_reader;
SET LOCAL ROLE qr_clean_owner;
SELECT count(*) FROM pg_catalog.pg_class;
RESET ROLE;
SET LOCAL ROLE qr_clean_reader;
SELECT is(
    (SELECT count(*) FROM public.query_regress() WHERE kind = 'no regression'),
    0::bigint,
    'hidden rows from another role are not clean'
);
RESET ROLE;
REVOKE EXECUTE ON FUNCTION public.query_regress(interval, double precision) FROM qr_clean_reader;
REVOKE SELECT ON public.query_regress_snapshot, public.query_regress_history FROM qr_clean_reader;
DROP ROLE qr_clean_reader;
DROP ROLE qr_clean_owner;

SELECT * FROM finish();
ROLLBACK;

-- 06_alert.sql: onset, silence, escalation and clear on the stored alert state. The notifications
-- are committed with this transaction; the test asserts the state transitions and return counts.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

BEGIN;

SELECT plan(10);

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
SELECT now() - interval '2 days', ids.dbid, 5001, true,
       100, 100, 10000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, 5001, true,
       200, 100, 120000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT is(
    public.query_regress_notify(),
    1::bigint,
    'onset sends one alert'
);

SELECT is(
    (SELECT level FROM public.query_regress_alert WHERE queryid = 5001),
    1,
    'the onset is stored at level 1'
);

SELECT is(
    public.query_regress_notify(),
    0::bigint,
    'the same level stays silent'
);

SELECT is(
    (SELECT level FROM public.query_regress_alert WHERE queryid = 5001),
    1,
    'silence leaves the level unchanged'
);

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() + interval '1 second', now() - interval '1 day', 0);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() + interval '1 second', ids.dbid, 5001, true,
       300, 100, 340000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT is(
    public.query_regress_notify(),
    1::bigint,
    'a doubled added time escalates once'
);

SELECT is(
    (SELECT level FROM public.query_regress_alert WHERE queryid = 5001),
    2,
    'the escalation is stored at level 2'
);

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() + interval '2 seconds', now(), 0);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() + interval '2 seconds', ids.dbid, 5001, true,
       300, 100, 340000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT is(
    public.query_regress_notify_resolved(),
    0::bigint,
    'a not-established result holds the alert open'
);

SELECT is(
    (SELECT level FROM public.query_regress_alert WHERE queryid = 5001),
    2,
    'the held alert keeps its last level'
);

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() + interval '3 seconds', now() - interval '1 day', 0);

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() + interval '3 seconds', ids.dbid, 5001, true,
       300, 100, 11000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT is(
    public.query_regress_notify_resolved(),
    1::bigint,
    'a measured statement below the threshold clears once'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_alert WHERE queryid = 5001),
    0::bigint,
    'the cleared statement is forgotten'
);

SELECT * FROM finish();
ROLLBACK;

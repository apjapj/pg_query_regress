-- 01_query_regress.sql: the reader ranks added time and labels the shape, using two snapshots in the
-- extension history tables. The snapshot and history rows are inserted in a transaction and rolled
-- back. The live statement supplies current text.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

SELECT count(*) FROM pg_catalog.pg_class;

BEGIN;

SELECT plan(22);

-- Before any fixture: no comparable baseline, so one not-established row.
SELECT is((SELECT count(*) FROM public.query_regress() WHERE certainty = 'not established'), 1::bigint,
          'without a comparable baseline the reader says not established');
SELECT is((SELECT count(*) FROM public.query_regress_text()), 1::bigint,
          'without a comparable baseline the text reader says not established');


CREATE TEMP TABLE qr_qid AS
SELECT queryid
  FROM pg_stat_statements
 WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
   AND queryid IS NOT NULL
   AND queryid <> 0
   AND query LIKE 'SELECT count(*) FROM pg_catalog.pg_class%'
 LIMIT 1;

SELECT is(
    (SELECT count(*) FROM qr_qid),
    1::bigint,
    'the live statement has a usable queryid'
);

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '1 day', 0),
       (now(), now() - interval '1 day', 0);

WITH ids AS (
    SELECT queryid, dbid FROM qr_qid
    CROSS JOIN (SELECT oid AS dbid FROM pg_database
                 WHERE datname = current_database()) d
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() - interval '2 days', ids.dbid, ids.queryid, true,
       100, 100, 1000, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, ids.queryid, true,
       200, 100, 6000, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now() - interval '2 days', ids.dbid, ids.queryid + 1, true,
       100, 100, 1000, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, ids.queryid + 1, true,
       400, 300, 4000, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now() - interval '2 days', ids.dbid, ids.queryid + 2, true,
       100, 100, 1000, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, ids.queryid + 2, true,
       90, 90, 900, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, ids.queryid + 3, true,
       20, 20, 200, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now() - interval '2 days', ids.dbid, ids.queryid + 4, true,
       100, 100, 1000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, ids.queryid + 4, true,
       200, 400, 2500, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now() - interval '2 days', ids.dbid, ids.queryid + 5, true,
       100, 100, 1000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, ids.queryid + 5, true,
       200, 100, 1000, 100, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now() - interval '2 days', ids.dbid, ids.queryid + 6, true,
       100, 100, 1000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids
UNION ALL
SELECT now(), ids.dbid, ids.queryid + 6, true,
       200, 100, 2000, 0, 110, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids;

SELECT is(
    (SELECT kind FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid)),
    'slower per call',
    'the per-call slowdown is labelled'
);

SELECT is(
    (SELECT round(added_total_ms::numeric, 3) FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid)),
    5000.000::numeric,
    'the added total time is the difference of the two snapshots'
);

SELECT is(
    (SELECT round(per_call_ratio::numeric, 2) FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid)),
    5.00::numeric,
    'the per-call ratio is shown'
);

SELECT is(
    (SELECT rank FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid)),
    1,
    'the larger added time is ranked first'
);

SELECT is(
    (SELECT kind FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid) + 1),
    'more calls',
    'the traffic increase is not called a per-call regression'
);

SELECT is(
    (SELECT rank FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid) + 1),
    2,
    'the traffic increase ranks after the larger added time'
);

SELECT is(
    (SELECT certainty FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid) + 2),
    'not established',
    'a counter that went backwards is not established'
);

SELECT is(
    (SELECT certainty FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid) + 3),
    'not established',
    'a statement absent at baseline is not established as a regression'
);

SELECT is(
    (SELECT bool_and(shorter_than_window) FROM public.query_regress('3 days')),
    true,
    'a window older than the first snapshot is marked shorter'
);

SELECT is(
    (SELECT kind FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid) + 4),
    'more rows',
    'a rise in rows per call is labelled'
);

SELECT is(
    (SELECT kind FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid) + 5),
    'more planning',
    'planning time becoming dominant is labelled'
);

SELECT is(
    (SELECT kind FROM public.query_regress()
      WHERE queryid = (SELECT queryid FROM qr_qid) + 6),
    'more I/O',
    'an I/O rise is labelled'
);

SELECT ok(
    EXISTS (
        SELECT 1 FROM public.query_regress_text() AS t(line)
         WHERE t.line LIKE '%kind slower per call%'
    ),
    'the text reader renders the per-call slowdown'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_text() AS t(line) WHERE t.line LIKE 'not established:%'),
    (SELECT count(*) FROM public.query_regress() WHERE certainty = 'not established'),
    'the text reader keeps the not-established rows'
);


-- Moved from 00_install.sql at template adoption on 2026-10-26: the stage-specific object list.
SELECT is((SELECT extversion FROM pg_extension WHERE extname = 'pg_query_regress'), '0.1.0', 'the extension reports version 0.1.0');
SELECT ok(to_regprocedure('public.query_regress(interval, double precision)') IS NOT NULL
          AND to_regprocedure('public.query_regress_text(interval, double precision)') IS NOT NULL, 'the Diagnose readers exist');
SELECT ok(to_regprocedure('public.query_regress_command(bigint, boolean)') IS NOT NULL
          AND to_regprocedure('public.query_regress_command_row(bigint, boolean, text, double precision)') IS NOT NULL,
          'the Act command functions exist');
SELECT ok(to_regclass('public.query_regress_snapshot') IS NOT NULL
          AND to_regclass('public.query_regress_history') IS NOT NULL
          AND to_regclass('public.query_regress_alert') IS NOT NULL, 'the Review and alert tables exist');
SELECT ok(to_regprocedure('public.query_regress_notify(interval)') IS NOT NULL
          AND to_regprocedure('public.query_regress_notify_resolved()') IS NOT NULL, 'the alert functions exist');

SELECT * FROM finish();
ROLLBACK;

-- 18_no_calls_and_marks.sql: 0.3.0. A statement with no calls between the snapshots has no kind and
-- no hint (0.2.0 called a one-off GRANT "mixed" with "planning time now dominates"); a statement that
-- did run and spent its added time planning keeps that hint. Then the deploy marks: the mark's
-- snapshot is the baseline of query_regress_since(); a pruned mark says so; unmark drops it.
-- The fixture rows are rolled back with this transaction.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

BEGIN;

SELECT plan(17);

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '3 days', 0),
       (now() - interval '1 hour', now() - interval '3 days', 0),
       (now(), now() - interval '3 days', 0);

-- 18001: ran once before the window, never in it (the GRANT). 18002: ran, all added time is planning.
-- 18003: twice as slow per call after the mark at now() - 1 hour, unchanged before it.
WITH ids AS (SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid),
v(at, q, calls, exec, plan) AS (VALUES
    (now() - interval '2 days', 18001::bigint, 1, 0.5, 0.0),
    (now() - interval '1 hour', 18001, 1, 0.5, 0.0),
    (now(),                     18001, 1, 0.5, 0.0),
    (now() - interval '2 days', 18002, 100, 100.0, 10.0),
    (now() - interval '1 hour', 18002, 150, 150.0, 15.0),
    (now(),                     18002, 200, 200.0, 400.0),
    (now() - interval '2 days', 18003, 100, 100.0, 0.0),
    (now() - interval '1 hour', 18003, 200, 200.0, 0.0),
    (now(),                     18003, 300, 400.0, 0.0))
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT v.at, ids.dbid, v.q, true, v.calls, v.calls, v.exec, v.plan, v.calls, 0, 0, 0, 0, 0, 0, 0, 0, NULL
  FROM v, ids;

SELECT is((SELECT kind FROM public.query_regress() WHERE queryid = 18001), NULL,
          'a statement with no calls in the window has no kind');
SELECT is((SELECT hint FROM public.query_regress() WHERE queryid = 18001), NULL,
          'a statement with no calls in the window has no planning hint');
SELECT is((SELECT rank FROM public.query_regress() WHERE queryid = 18001), NULL,
          'a statement with no calls in the window is not ranked');
SELECT ok(NOT EXISTS (SELECT 1 FROM public.query_regress_text() t WHERE t LIKE '%planning time now dominates%' AND t LIKE '%kind mixed%'),
          'the text shows no "mixed, planning time now dominates" row');
SELECT is((SELECT hint FROM public.query_regress() WHERE queryid = 18002),
          'planning time now dominates; the plan or settings may have changed',
          'a statement that ran and spent its added time planning keeps the planning hint');
SELECT is((SELECT kind FROM public.query_regress() WHERE queryid = 18002), 'more planning',
          'that statement still has a kind');

-- Deploy marks. The fixture mark points at the snapshot one hour ago, as query_regress_mark() would
-- have recorded it (the live sampler is exercised in the scenario run).
INSERT INTO public.query_regress_mark (label, marked_at, sampled_at)
VALUES ('release 41', now() - interval '1 hour', now() - interval '1 hour');

SELECT is((SELECT baseline_at FROM public.query_regress_since('release 41') WHERE queryid = 18003),
          now() - interval '1 hour', 'the mark''s snapshot is the baseline');
SELECT is((SELECT round(per_call_ratio::numeric, 2) FROM public.query_regress_since('release 41') WHERE queryid = 18003),
          2.00::numeric, 'since the mark: twice as slow per call');
SELECT is((SELECT kind FROM public.query_regress_since('release 41') WHERE queryid = 18003),
          'slower per call', 'since the mark: the kind');
SELECT ok((SELECT rank IS NOT NULL AND baseline_at = now() - interval '1 hour'
             FROM public.query_regress_since() WHERE queryid = 18003),
          'no label means the latest mark, and the regression is ranked');
SELECT ok((SELECT bool_and(t NOT LIKE 'not established%') FROM public.query_regress_since_text('release 41') t
            WHERE t LIKE '1.%'), 'the text reader renders the ranked row');
SELECT is((SELECT unknowns[1] FROM public.query_regress_since('no such release')),
          'no deploy mark is named ''no such release''; query_regress_marks() lists them',
          'an unknown label is not established, with the reason');
SELECT is((SELECT samples_since FROM public.query_regress_marks() WHERE label = 'release 41'), 1::bigint,
          'marks() counts the samples since the mark');

SELECT is((SELECT snapshots FROM public.query_regress_prune('30 minutes')), 2::bigint,
          'prune works as before: a mark holds no snapshot back');
SELECT is((SELECT unknowns[1] FROM public.query_regress_since('release 41')),
          format('the snapshot of mark %L (%s) has been pruned; marks must stay inside the prune interval',
                 'release 41', now() - interval '1 hour'),
          'a pruned mark is not established, with the reason');
SELECT is((SELECT snapshot_kept FROM public.query_regress_marks() WHERE label = 'release 41'), false,
          'marks() shows the snapshot is gone');
SELECT ok(public.query_regress_unmark('release 41'), 'unmark drops the mark');

SELECT * FROM finish();
ROLLBACK;

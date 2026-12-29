-- 13_window_means.sql: window means and the clean verdict from real query_regress_sample() snapshots.
--
-- The workload is a real PL/pgSQL function. The generator statements are different between the
-- baseline and current phases so they are unpaired; the target statement is the same text and is
-- the only compared statement. The four statements below run outside a transaction so the
-- snapshots have real timestamps; the reader is given the baseline-to-current interval.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

SELECT plan(12);

SELECT pg_stat_statements_reset();
SET pg_stat_statements.track_utility = off;
DROP FUNCTION IF EXISTS public.qr_window_probe_176();

CREATE FUNCTION public.qr_window_probe_176()
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM pg_sleep(current_setting('qr.window_probe_sleep')::double precision);
END
$$;

-- A: 2000 calls at 1 ms, a snapshot, then 100 calls of the same statement at 10 ms, a snapshot.
SET qr.window_probe_sleep = '0.001';
SELECT query_regress_sample();
SELECT 'SELECT qr_window_probe_176();' FROM generate_series(1, 2000) \gexec
SELECT query_regress_sample();
SET qr.window_probe_sleep = '0.010';
SELECT 'SELECT qr_window_probe_176();' FROM generate_series(1, 100) g, LATERAL (SELECT pg_sleep(0.01 + 0 * g)) s \gexec
SELECT query_regress_sample();

CREATE TEMP TABLE qr_wm_target AS
SELECT s.queryid
  FROM pg_stat_statements s
 WHERE s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
   AND s.query LIKE 'SELECT qr_window_probe_176()%'
 ORDER BY s.calls DESC
 LIMIT 1;

CREATE TEMP TABLE qr_wm_window AS
SELECT (SELECT sampled_at FROM public.query_regress_snapshot ORDER BY sampled_at DESC LIMIT 1)
     - (SELECT sampled_at FROM public.query_regress_snapshot ORDER BY sampled_at DESC OFFSET 1 LIMIT 1) AS win;

SELECT is(
    (SELECT count(*) FROM qr_wm_target),
    1::bigint,
    'the real workload has one target queryid'
);

SELECT ok(
    (SELECT q.current_mean_ms > 5
       FROM public.query_regress((SELECT win FROM qr_wm_window)) q
      WHERE q.queryid = (SELECT t.queryid FROM qr_wm_target t)),
    'A: the current mean is the 10 ms window, not the cumulative lifetime mean'
);

SELECT ok(
    (SELECT q.per_call_ratio > 3
       FROM public.query_regress((SELECT win FROM qr_wm_window)) q
      WHERE q.queryid = (SELECT t.queryid FROM qr_wm_target t)),
    'A: the per-call ratio compares the window mean with the baseline mean'
);

SELECT is(
    (SELECT q.kind
       FROM public.query_regress((SELECT win FROM qr_wm_window)) q
      WHERE q.queryid = (SELECT t.queryid FROM qr_wm_target t)),
    'slower per call',
    'A: the regressed statement is labelled slower per call'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress((SELECT win FROM qr_wm_window)) WHERE kind = 'no regression'),
    0::bigint,
    'A: a real regression suppresses the clean row'
);

-- B: a steady identical workload, 100 calls at 5 ms in each window.
DELETE FROM public.query_regress_snapshot;
DELETE FROM public.query_regress_history;
SELECT pg_stat_statements_reset();
SET qr.window_probe_sleep = '0.005';
SELECT query_regress_sample();
SELECT 'SELECT qr_window_probe_176();' FROM generate_series(1, 100) g, LATERAL (SELECT pg_sleep(0.01 + 0 * g)) s \gexec
SELECT query_regress_sample();
SELECT 'SELECT qr_window_probe_176();' FROM generate_series(101, 200) g, LATERAL (SELECT pg_sleep(0.01 + 0 * g)) s \gexec
SELECT query_regress_sample();

DELETE FROM qr_wm_window;
INSERT INTO qr_wm_window
SELECT (SELECT sampled_at FROM public.query_regress_snapshot ORDER BY sampled_at DESC LIMIT 1)
     - (SELECT sampled_at FROM public.query_regress_snapshot ORDER BY sampled_at DESC OFFSET 1 LIMIT 1);

SELECT is(
    (SELECT count(*) FROM public.query_regress((SELECT win FROM qr_wm_window)) WHERE kind = 'no regression'),
    1::bigint,
    'B: a steady workload on a running server produces the clean row'
);

SELECT ok(
    (SELECT query LIKE 'no regression found:%compared 2 statement(s), % could not be judged, at factor 2 %'
       FROM public.query_regress((SELECT win FROM qr_wm_window))
      WHERE kind = 'no regression'),
    'B: the clean row names the factor, the compared count and the unjudged count'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_text((SELECT win FROM qr_wm_window)) AS t(line)
      WHERE t.line LIKE 'no regression found:%compared 2 statement(s), % could not be judged, at factor 2 %'),
    1::bigint,
    'B: the text reader prints the clean row'
);

SELECT ok(
    (SELECT q.per_call_ratio < 2
       FROM public.query_regress((SELECT win FROM qr_wm_window)) q
      WHERE q.queryid = (SELECT t.queryid FROM qr_wm_target t)),
    'B: the steady statement is not regressed'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress((SELECT win FROM qr_wm_window), 5) WHERE kind = 'no regression'),
    1::bigint,
    'the factor argument keeps a steady window clean'
);

SELECT ok(
    (SELECT query LIKE '%at factor 5 %'
       FROM public.query_regress((SELECT win FROM qr_wm_window), 5)
      WHERE kind = 'no regression'),
    'the clean row names the factor argument'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress((SELECT win FROM qr_wm_window)) WHERE query LIKE '%query_regress_sample%'),
    0::bigint,
    'the sampler statement is not a finding'
);

DROP TABLE qr_wm_window;
DROP TABLE qr_wm_target;
DROP FUNCTION public.qr_window_probe_176();
DELETE FROM public.query_regress_snapshot;
DELETE FROM public.query_regress_history;
SELECT pg_stat_statements_reset();
RESET pg_stat_statements.track_utility;

SELECT * FROM finish();

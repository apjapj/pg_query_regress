-- 16_spill_workload.sql: query_regress_spill() finds a real statement that began writing temporary
-- files after work_mem was lowered, from real query_regress_sample() snapshots.
--
-- The same sort runs 20 times with a large work_mem (in memory), a snapshot is taken, then 20 times
-- with work_mem = 64kB (spills to disk), and a snapshot is taken. work_mem is not part of the
-- queryid, so it is one statement. The statements run outside a transaction so the snapshots have
-- real timestamps; the reader is given the baseline-to-current interval.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

SELECT plan(4);

DELETE FROM public.query_regress_snapshot;
SELECT pg_stat_statements_reset();
SET pg_stat_statements.track_utility = off;

SET work_mem = '64MB';
SELECT query_regress_sample();
SELECT 'SELECT count(*) FROM (SELECT g FROM generate_series(1, 50000) g ORDER BY g DESC) qr_spill_probe_16'
  FROM generate_series(1, 20) \gexec
SELECT query_regress_sample();
SET work_mem = '64kB';
SELECT 'SELECT count(*) FROM (SELECT g FROM generate_series(1, 50000) g ORDER BY g DESC) qr_spill_probe_16'
  FROM generate_series(1, 20) \gexec
RESET work_mem;
SELECT query_regress_sample();

CREATE TEMP TABLE qr_sw_target AS
SELECT s.queryid
  FROM pg_stat_statements s
 WHERE s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
   AND s.query LIKE '%qr_spill_probe_16%'
   AND s.query NOT LIKE '%gexec%'
   AND s.calls = 40;

CREATE TEMP TABLE qr_sw_window AS
SELECT (SELECT sampled_at FROM public.query_regress_snapshot ORDER BY sampled_at DESC LIMIT 1)
     - (SELECT sampled_at FROM public.query_regress_snapshot ORDER BY sampled_at DESC OFFSET 1 LIMIT 1) AS win;

SELECT is(
    (SELECT count(*) FROM qr_sw_target),
    1::bigint,
    'the real workload has one target queryid with 40 calls'
);

SELECT is(
    (SELECT kind || ' ' || certainty
       FROM public.query_regress_spill((SELECT win FROM qr_sw_window)) q
      WHERE q.queryid = (SELECT t.queryid FROM qr_sw_target t)),
    'began spilling derived',
    'the sort that lost its work_mem began spilling'
);

SELECT ok(
    (SELECT q.rank IS NOT NULL AND q.added_temp_blks_written > 0 AND q.baseline_temp_per_call = 0
       FROM public.query_regress_spill((SELECT win FROM qr_sw_window)) q
      WHERE q.queryid = (SELECT t.queryid FROM qr_sw_target t)),
    'it is ranked, with temporary blocks written in the window and none at baseline'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_spill((SELECT win FROM qr_sw_window)) WHERE query LIKE '%query_regress_sample%'),
    0::bigint,
    'the sampler statement is not a finding'
);

DROP TABLE qr_sw_window;
DROP TABLE qr_sw_target;
DELETE FROM public.query_regress_snapshot;
DELETE FROM public.query_regress_history;
SELECT pg_stat_statements_reset();
RESET pg_stat_statements.track_utility;

SELECT * FROM finish();

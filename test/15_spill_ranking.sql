-- 15_spill_ranking.sql: query_regress_spill() ranks by temporary blocks written beyond the baseline
-- rate, names the kind, keeps a steady or busier spill unranked, gives one clean row when nothing
-- grew and stays not established on a reset or a missing history. The fixture rows are rolled back.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

BEGIN;

SELECT plan(20);

DELETE FROM public.query_regress_snapshot;

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '3 days', 0),
       (now(), now() - interval '3 days', 0);

-- (queryid, baseline calls, baseline temp written, current calls, current temp written)
--   15001 began spilling:        100/0    -> 150/5000   window 50 calls, 100 per call, extra 5000
--   15002 spills 3x per call:    100/1000 -> 200/4000   window 10 -> 30 per call, extra 2000
--   15003 more calls, same rate: 100/1000 -> 1100/11000 window 10 per call, extra 0, most volume
--   15004 no temporary files:    100/0    -> 200/0
--   15005 rose below factor 2:   100/1000 -> 200/2500   window 15 per call, extra 500
WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
), f(queryid, b_calls, b_temp, c_calls, c_temp) AS (
    VALUES (15001::bigint, 100::bigint, 0::bigint, 150::bigint, 5000::bigint),
           (15002, 100, 1000, 200, 4000),
           (15003, 100, 1000, 1100, 11000),
           (15004, 100, 0, 200, 0),
           (15005, 100, 1000, 200, 2500)
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT now() - interval '2 days', ids.dbid, f.queryid, true,
       f.b_calls, f.b_calls, 1000, 0, 0, 0, 0, 0, f.b_temp, f.b_temp, 0, 0, 0, NULL::timestamptz
  FROM ids, f
UNION ALL
SELECT now(), ids.dbid, f.queryid, true,
       f.c_calls, f.c_calls, 2000, 0, 0, 0, 0, 0, f.c_temp, f.c_temp, 0, 0, 0, NULL::timestamptz
  FROM ids, f;

SELECT is(
    (SELECT queryid FROM public.query_regress_spill() WHERE rank = 1),
    15001::bigint,
    'a statement that began spilling ranks first'
);

SELECT is(
    (SELECT kind || ' ' || round(extra_temp_blks_written::numeric)
       FROM public.query_regress_spill() WHERE queryid = 15001),
    'began spilling 5000',
    'began spilling: everything the window wrote is extra'
);

SELECT is(
    (SELECT added_temp_bytes FROM public.query_regress_spill() WHERE queryid = 15001),
    5000 * current_setting('block_size')::numeric,
    'added_temp_bytes is the added blocks times the block size'
);

SELECT is(
    (SELECT rank || ' ' || kind || ' ' || round(temp_per_call_ratio::numeric, 2)
       FROM public.query_regress_spill() WHERE queryid = 15002),
    '2 spills more per call 3.00',
    'three times the baseline blocks per call ranks second as spills more per call'
);

SELECT is(
    (SELECT round(extra_temp_blks_written::numeric) FROM public.query_regress_spill() WHERE queryid = 15002),
    2000::numeric,
    'extra blocks are the window blocks minus the baseline rate times the window calls'
);

SELECT ok(
    (SELECT rank IS NULL AND kind = 'no spill growth' AND added_temp_blks_written = 10000
       FROM public.query_regress_spill() WHERE queryid = 15003),
    'more calls at the same rate add the most volume but are not ranked'
);

SELECT ok(
    (SELECT rank IS NULL AND kind = 'no temporary files' AND certainty = 'derived'
       FROM public.query_regress_spill() WHERE queryid = 15004),
    'a statement with no temporary files is derived and unranked'
);

SELECT is(
    (SELECT rank || ' ' || kind || ' ' || (hint IS NULL)
       FROM public.query_regress_spill() WHERE queryid = 15005),
    '3 spill rose below the factor true',
    'a rise below the factor is ranked after the growth, without a hint'
);

SELECT ok(
    (SELECT hint LIKE '%work_mem%'
            AND 'work_mem, the plan and the row estimates are not in the snapshot; the hint is not proof' = ANY (unknowns)
       FROM public.query_regress_spill() WHERE queryid = 15001),
    'the growth hint names work_mem and says it is not proof'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_spill() WHERE kind = 'no spill growth found'),
    0::bigint,
    'no clean row while a statement grew'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_spill(interval '1 day', 4) WHERE rank IS NOT NULL),
    3::bigint,
    'the factor changes the kind, not which statements wrote extra blocks'
);

SELECT is(
    (SELECT kind FROM public.query_regress_spill(interval '1 day', 4) WHERE queryid = 15002),
    'spill rose below the factor',
    'at factor 4 a threefold rise is below the factor'
);

SELECT matches(
    (SELECT t FROM public.query_regress_spill_text() t LIMIT 1),
    '^1\. 5000 temporary blocks \(.*\) beyond the baseline rate: 0\.0 to 100\.0 blocks per call, 50 calls; kind began spilling;',
    'the text form leads with the first ranked statement'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_spill_text()),
    3::bigint,
    'the text form renders the ranked rows and not the unranked derived rows'
);

-- Nothing grew: drop the three growing statements.
DELETE FROM public.query_regress_history WHERE queryid IN (15001, 15002, 15005);

SELECT ok(
    (SELECT certainty = 'measured' AND query LIKE 'no temporary-file growth found: % compared 2 statement(s), 0 could not be judged, at factor 2 %'
       FROM public.query_regress_spill() WHERE kind = 'no spill growth found'),
    'one measured clean row when no compared statement grew'
);

SELECT matches(
    (SELECT t FROM public.query_regress_spill_text() t LIMIT 1),
    '^no temporary-file growth found',
    'the text form returns the clean row'
);

-- A reset between the snapshots: nothing is ranked and there is no clean row.
UPDATE public.query_regress_snapshot SET stats_reset = now() WHERE sampled_at = now();

SELECT is(
    (SELECT count(*) FROM public.query_regress_spill() WHERE rank IS NOT NULL OR certainty <> 'not established'),
    0::bigint,
    'a reset keeps every row not established'
);

SELECT ok(
    (SELECT bool_and(t LIKE 'not established (queryid 1500%')
       FROM public.query_regress_spill_text() t),
    'each not-established statement line names its queryid'
);

-- Fewer than two snapshots.
DELETE FROM public.query_regress_snapshot WHERE sampled_at < now();

SELECT is(
    (SELECT unknowns[1] FROM public.query_regress_spill()),
    'fewer than two snapshots are present; the sample history does not cover the question',
    'one snapshot is not established'
);

SELECT is(
    (SELECT unknowns[1] FROM public.query_regress_spill(interval '0')),
    'the window must be greater than zero',
    'a zero window is refused as not established'
);

SELECT * FROM finish();
ROLLBACK;

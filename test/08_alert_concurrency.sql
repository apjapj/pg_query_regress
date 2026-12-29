-- 08_alert_concurrency.sql: two sessions reach onset at the same time. The fix uses the existing
-- unique primary key (queryid, toplevel) plus INSERT ... ON CONFLICT DO NOTHING, so the loser does no
-- insert and sends no notification.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

SELECT plan(4);

CREATE TEMP TABLE qr_concurrency_times AS
SELECT now() - interval '2 days' AS baseline_at, now() AS current_at;

DELETE FROM public.query_regress_alert WHERE queryid = 5005;
DELETE FROM public.query_regress_history WHERE queryid = 5005;
DELETE FROM public.query_regress_snapshot
 WHERE sampled_at IN (SELECT baseline_at FROM qr_concurrency_times
                       UNION ALL
                      SELECT current_at FROM qr_concurrency_times);

DO $$
BEGIN
  BEGIN
    PERFORM dblink_disconnect('qr_a');
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;
  BEGIN
    PERFORM dblink_disconnect('qr_b');
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;
END $$;

BEGIN;

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
SELECT baseline_at, now() - interval '1 day', 0 FROM qr_concurrency_times
UNION ALL
SELECT current_at, now() - interval '1 day', 0 FROM qr_concurrency_times;

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT baseline_at, ids.dbid, 5005, true,
       100, 100, 10000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids, qr_concurrency_times
UNION ALL
SELECT current_at, ids.dbid, 5005, true,
       200, 100, 120000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids, qr_concurrency_times;

COMMIT;

SELECT dblink_connect('qr_a', 'dbname=' || current_database());
SELECT dblink_connect('qr_b', 'dbname=' || current_database() || ' application_name=qr_concurrency_b');

SELECT dblink_exec('qr_a', 'BEGIN');
SELECT dblink_exec('qr_b', 'BEGIN');

CREATE TEMP TABLE qr_concurrency_a AS
SELECT * FROM dblink('qr_a', 'SELECT public.query_regress_notify()') AS t(raised bigint);

SELECT dblink_send_query('qr_b', 'SELECT public.query_regress_notify()');

DO $$
DECLARE
  b_pid int;
  blocked boolean := false;
  state_seen text;
BEGIN
  SELECT pid INTO b_pid
    FROM pg_stat_activity
   WHERE application_name = 'qr_concurrency_b';

  IF b_pid IS NULL THEN
    RAISE EXCEPTION 'the second onset session did not appear in pg_stat_activity';
  END IF;

  -- Poll the actual lock wait, not only the activity snapshot. A second onset
  -- can be between statements for a short time under CI load; 60 seconds is
  -- deliberately generous for the unique-key wait to become observable.
  FOR attempt IN 1..600 LOOP
    IF EXISTS (
      SELECT 1
        FROM pg_locks l
        JOIN pg_stat_activity a ON a.pid = l.pid
       WHERE l.pid = b_pid
         AND NOT l.granted
         AND a.wait_event_type = 'Lock'
    ) AND cardinality(pg_blocking_pids(b_pid)) > 0 THEN
      blocked := true;
      EXIT;
    END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;

  IF NOT blocked THEN
    SELECT format(
             'pid=%s state=%s wait_event_type=%s wait_event=%s locks=[%s] blockers=%s',
             b_pid,
             (SELECT state FROM pg_stat_activity WHERE pid = b_pid),
             (SELECT wait_event_type FROM pg_stat_activity WHERE pid = b_pid),
             (SELECT wait_event FROM pg_stat_activity WHERE pid = b_pid),
             COALESCE((
               SELECT string_agg(format('%s/%s granted=%s', locktype, mode, granted), ', ' ORDER BY locktype, mode)
                 FROM pg_locks WHERE pid = b_pid
             ), 'none'),
             COALESCE((
               SELECT string_agg(pid::text, ',')
                 FROM unnest(pg_blocking_pids(b_pid)) AS pid
             ), 'none')
           )
      INTO state_seen;
    RAISE EXCEPTION 'the second onset did not block on the unique key after 60s: %', state_seen;
  END IF;
END $$;

SELECT dblink_exec('qr_a', 'COMMIT');

CREATE TEMP TABLE qr_concurrency_b AS
SELECT * FROM dblink_get_result('qr_b') AS t(raised bigint);

-- Drain the asynchronous result slot before issuing COMMIT on the same connection.
CREATE TEMP TABLE qr_concurrency_b_drain AS
SELECT * FROM dblink_get_result('qr_b') AS t(raised bigint);

SELECT dblink_exec('qr_b', 'COMMIT');

SELECT is(
    (SELECT raised FROM qr_concurrency_a),
    1::bigint,
    'the first concurrent onset sends one notification'
);

SELECT is(
    (SELECT raised FROM qr_concurrency_b),
    0::bigint,
    'the losing concurrent onset inserts nothing and sends nothing'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_alert WHERE queryid = 5005),
    1::bigint,
    'the concurrency race leaves exactly one state row'
);

SELECT is(
    (SELECT level FROM public.query_regress_alert WHERE queryid = 5005),
    1,
    'the surviving state row is the onset at level 1'
);

SELECT * FROM finish();

SELECT dblink_disconnect('qr_a');
SELECT dblink_disconnect('qr_b');
DELETE FROM public.query_regress_alert WHERE queryid = 5005;
DELETE FROM public.query_regress_history WHERE queryid = 5005;
DELETE FROM public.query_regress_snapshot
 WHERE sampled_at IN (SELECT baseline_at FROM qr_concurrency_times
                       UNION ALL
                      SELECT current_at FROM qr_concurrency_times);
DROP TABLE qr_concurrency_b_drain;
DROP TABLE qr_concurrency_b;
DROP TABLE qr_concurrency_a;
DROP TABLE qr_concurrency_times;

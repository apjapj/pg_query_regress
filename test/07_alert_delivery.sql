-- 07_alert_delivery.sql: the documented alerter path with a real role, and one actual NOTIFY captured
-- by a listening dblink session. The fixture is committed so the notification can be delivered; the
-- test removes the fixture, the role and the listener at the end.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;

SELECT plan(12);

CREATE TEMP TABLE qr_delivery_times AS
SELECT now() - interval '2 days' AS baseline_at, now() - interval '10 minutes' AS current_at;

DELETE FROM public.query_regress_alert WHERE queryid = 5004;
DELETE FROM public.query_regress_history WHERE queryid = 5004;
DELETE FROM public.query_regress_snapshot
 WHERE sampled_at IN (SELECT baseline_at FROM qr_delivery_times
                       UNION ALL
                      SELECT current_at FROM qr_delivery_times);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'qr_alert_test') THEN
    EXECUTE 'DROP OWNED BY qr_alert_test';
    EXECUTE 'DROP ROLE qr_alert_test';
  END IF;
  BEGIN
    PERFORM dblink_disconnect('qr_listen');
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;
END $$;

BEGIN;

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
SELECT baseline_at, now() - interval '1 day', 0 FROM qr_delivery_times
UNION ALL
SELECT current_at, now() - interval '1 day', 0 FROM qr_delivery_times;

WITH ids AS (
    SELECT (SELECT oid FROM pg_database WHERE datname = current_database()) AS dbid
)
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows,
 total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
 shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
 wal_records, wal_fpi, wal_bytes, stats_since)
SELECT baseline_at, ids.dbid, 5004, true,
       100, 100, 10000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids, qr_delivery_times
UNION ALL
SELECT current_at, ids.dbid, 5004, true,
       200, 100, 120000, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz
  FROM ids, qr_delivery_times;

COMMIT;

CREATE ROLE qr_alert_test;
GRANT USAGE ON SCHEMA public TO qr_alert_test;
GRANT SELECT ON public.query_regress_snapshot, public.query_regress_history TO qr_alert_test;
GRANT EXECUTE ON FUNCTION public.query_regress(interval, double precision) TO qr_alert_test;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.query_regress_alert TO qr_alert_test;
GRANT EXECUTE ON FUNCTION public.query_regress_notify(interval) TO qr_alert_test;
GRANT EXECUTE ON FUNCTION public.query_regress_notify_resolved() TO qr_alert_test;

SELECT dblink_connect('qr_listen', 'dbname=' || current_database() || ' application_name=qr_delivery_listener');
SELECT dblink_exec('qr_listen', 'LISTEN query_regress');

SET ROLE qr_alert_test;
BEGIN;
CREATE TEMP TABLE qr_delivery_result AS
SELECT public.query_regress_notify() AS raised;
COMMIT;
RESET ROLE;

-- dblink_get_notify() only returns what the listening backend has already processed. The
-- notification is delivered asynchronously, so a single read can race the signal under load.
-- Poll the observable notification queue for a bounded, generous time instead.
CREATE TEMP TABLE qr_delivery_notifications (notify_name text, be_pid integer, extra text);

DO $$
DECLARE
  attempt integer;
  state_seen text;
BEGIN
  FOR attempt IN 1..600 LOOP
    INSERT INTO qr_delivery_notifications
    SELECT * FROM dblink_get_notify('qr_listen');
    EXIT WHEN EXISTS (SELECT 1 FROM qr_delivery_notifications);
    PERFORM pg_sleep(0.1);
  END LOOP;

  IF NOT EXISTS (SELECT 1 FROM qr_delivery_notifications) THEN
    SELECT format(
             'raised=%s notifications=%s queue_usage=%s listener_state=%s wait_event_type=%s wait_event=%s',
             (SELECT raised FROM qr_delivery_result),
             (SELECT count(*) FROM qr_delivery_notifications),
             pg_notification_queue_usage(),
             (SELECT state FROM pg_stat_activity WHERE application_name = 'qr_delivery_listener'),
             (SELECT wait_event_type FROM pg_stat_activity WHERE application_name = 'qr_delivery_listener'),
             (SELECT wait_event FROM pg_stat_activity WHERE application_name = 'qr_delivery_listener')
           )
      INTO state_seen;
    RAISE EXCEPTION 'the listener did not receive a notification after 60s: %', state_seen;
  END IF;
END $$;

SELECT is(
    (SELECT raised FROM qr_delivery_result),
    1::bigint,
    'the documented alerter role sends one notification'
);

SELECT is(
    (SELECT count(*) FROM qr_delivery_notifications),
    1::bigint,
    'the listening session receives exactly one notification'
);

SELECT is(
    (SELECT (extra::jsonb ->> 'event') FROM qr_delivery_notifications),
    'alerting',
    'the received event is alerting'
);

SELECT is(
    (SELECT (extra::jsonb ->> 'level')::int FROM qr_delivery_notifications),
    1,
    'the received level is 1'
);

SELECT ok(
    (SELECT (extra::jsonb ? 'previous_level')
            AND (extra::jsonb ->> 'previous_level') IS NULL
       FROM qr_delivery_notifications),
    'previous_level is present and null at onset'
);

SELECT ok(
    (SELECT extra::jsonb ?& ARRAY[
                'tool', 'channel', 'event', 'subject', 'sampled_at', 'level',
                'previous_level', 'queryid', 'toplevel', 'added_total_ms',
                'baseline_mean_ms', 'current_mean_ms', 'calls', 'hint']
            AND NOT (extra::jsonb ? 'query')
       FROM qr_delivery_notifications),
    'the received payload has the family keys and no query text key'
);

SELECT is(
    (SELECT level FROM public.query_regress_alert WHERE queryid = 5004),
    1,
    'the alert state row is stored at level 1'
);

SELECT is(
    has_function_privilege(
        'qr_alert_test',
        'public.query_regress_notify(interval)',
        'EXECUTE'),
    true,
    'the documented role grant is present'
);

-- PQR-05: sampled_at is the NOTIFY time, not the stored current snapshot time. The current snapshot
-- is deliberately ten minutes old; the payload must be newer than it by more than five minutes.
SELECT ok(
    (SELECT (n.extra::jsonb ->> 'sampled_at')::timestamptz > t.current_at + interval '5 minutes'
       FROM qr_delivery_notifications n, qr_delivery_times t),
    'the alerting sampled_at is the notify time, not the snapshot time'
);

-- The same rule for cleared. Lower the current added time below min_added so the next resolved call
-- clears the stored alert, then capture that second payload with the still-connected listener.
UPDATE public.query_regress_history
   SET total_exec_time = 10500
 WHERE queryid = 5004
   AND sampled_at = (SELECT current_at FROM qr_delivery_times);

SET ROLE qr_alert_test;
BEGIN;
CREATE TEMP TABLE qr_clear_result AS
SELECT public.query_regress_notify_resolved() AS raised;
COMMIT;
RESET ROLE;

CREATE TEMP TABLE qr_clear_notifications (notify_name text, be_pid integer, extra text);

DO $$
DECLARE
  attempt integer;
BEGIN
  FOR attempt IN 1..600 LOOP
    INSERT INTO qr_clear_notifications
    SELECT * FROM dblink_get_notify('qr_listen');
    EXIT WHEN EXISTS (SELECT 1 FROM qr_clear_notifications);
    PERFORM pg_sleep(0.1);
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM qr_clear_notifications) THEN
    RAISE EXCEPTION 'the listener did not receive the cleared notification after 60s';
  END IF;
END $$;

SELECT is(
    (SELECT raised FROM qr_clear_result),
    1::bigint,
    'the resolved sender raises one cleared notification'
);

SELECT is(
    (SELECT (extra::jsonb ->> 'event') FROM qr_clear_notifications),
    'cleared',
    'the second notification is cleared'
);

SELECT ok(
    (SELECT (n.extra::jsonb ->> 'sampled_at')::timestamptz > t.current_at + interval '5 minutes'
       FROM qr_clear_notifications n, qr_delivery_times t),
    'the cleared sampled_at is the notify time, not the snapshot time'
);

SELECT * FROM finish();

DELETE FROM public.query_regress_alert WHERE queryid = 5004;
DELETE FROM public.query_regress_history WHERE queryid = 5004;
DELETE FROM public.query_regress_snapshot
 WHERE sampled_at IN (SELECT baseline_at FROM qr_delivery_times
                       UNION ALL
                      SELECT current_at FROM qr_delivery_times);
SELECT dblink_disconnect('qr_listen');
DROP TABLE qr_delivery_result;
DROP OWNED BY qr_alert_test;
DROP ROLE qr_alert_test;
DROP TABLE qr_clear_notifications;
DROP TABLE qr_delivery_notifications;
DROP TABLE qr_delivery_times;

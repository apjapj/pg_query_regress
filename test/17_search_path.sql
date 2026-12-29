-- 17_search_path.sql: an ordinary role that can create objects in the extension's schema cannot
-- get its own functions called by the extension.
--
-- The extension is installed in public, as the tests install it. On PostgreSQL 14 every role may
-- create in public by default; on 15 and later the test grants CREATE to stand in for that. The
-- ordinary role plants functions with the same names and arguments as catalog functions the
-- extension calls. Each planted function only records that it ran. A superuser then calls every
-- extension function; none of the planted functions may run. Everything is rolled back.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

BEGIN;

SELECT plan(4);

CREATE ROLE qr_planter;
GRANT CREATE, USAGE ON SCHEMA public TO qr_planter;

SET ROLE qr_planter;
CREATE FUNCTION public.pg_is_in_recovery() RETURNS boolean LANGUAGE sql
  AS $$ SELECT pg_catalog.set_config('qr.planted', 'pg_is_in_recovery', false) IS NULL $$;
CREATE FUNCTION public.current_database() RETURNS name LANGUAGE sql
  AS $$ SELECT (pg_catalog.set_config('qr.planted', 'current_database', false) || pg_catalog.current_database())::name $$;
CREATE FUNCTION public.current_setting(text) RETURNS text LANGUAGE sql
  AS $$ SELECT pg_catalog.set_config('qr.planted', 'current_setting', false) || pg_catalog.current_setting($1) $$;
CREATE FUNCTION public.current_setting(text, boolean) RETURNS text LANGUAGE sql
  AS $$ SELECT pg_catalog.set_config('qr.planted', 'current_setting2', false) || pg_catalog.current_setting($1, $2) $$;
CREATE FUNCTION public.now() RETURNS timestamptz LANGUAGE sql
  AS $$ SELECT CASE WHEN pg_catalog.set_config('qr.planted', 'now', false) IS NOT NULL THEN pg_catalog.now() END $$;
CREATE FUNCTION public.lower(text) RETURNS text LANGUAGE sql
  AS $$ SELECT pg_catalog.set_config('qr.planted', 'lower', false) || pg_catalog.lower($1) $$;
CREATE FUNCTION public.upper(text) RETURNS text LANGUAGE sql
  AS $$ SELECT pg_catalog.set_config('qr.planted', 'upper', false) || pg_catalog.upper($1) $$;
CREATE FUNCTION public."left"(text, integer) RETURNS text LANGUAGE sql
  AS $$ SELECT pg_catalog.set_config('qr.planted', 'left', false) || pg_catalog."left"($1, $2) $$;
CREATE FUNCTION public.format(text, text) RETURNS text LANGUAGE sql
  AS $$ SELECT pg_catalog.set_config('qr.planted', 'format', false) || pg_catalog.format($1, $2) $$;
CREATE FUNCTION public.regexp_replace(text, text, text, text) RETURNS text LANGUAGE sql
  AS $$ SELECT pg_catalog.set_config('qr.planted', 'regexp_replace', false) || pg_catalog.regexp_replace($1, $2, $3, $4) $$;
CREATE FUNCTION public.array_to_string(anyarray, text) RETURNS text LANGUAGE sql
  AS $$ SELECT pg_catalog.set_config('qr.planted', 'array_to_string', false) || pg_catalog.array_to_string($1, $2) $$;
RESET ROLE;

-- The planted function really is callable and records itself.
SELECT public.pg_is_in_recovery();
SELECT is(current_setting('qr.planted', true), 'pg_is_in_recovery', 'a planted function records that it ran');
SELECT set_config('qr.planted', '', false);

-- A history for the readers to read past their early returns.
DELETE FROM public.query_regress_snapshot;
INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '3 days', 0),
       (now() - interval '1 second', now() - interval '3 days', 0);
WITH ids AS (SELECT oid AS dbid FROM pg_database WHERE datname = current_database())
INSERT INTO public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows, total_exec_time, total_plan_time,
 shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
 temp_blks_read, temp_blks_written, wal_records, wal_fpi, wal_bytes, stats_since)
SELECT s.at, ids.dbid, 17001, true, s.calls, s.calls, s.calls * 10, 0, 0, 0, 0, 0, 0, s.calls, 0, 0, 0, NULL::timestamptz
  FROM ids, (VALUES (now() - interval '2 days', 10::bigint), (now() - interval '1 second', 100::bigint)) s(at, calls);

-- A superuser calls every extension function.
SELECT count(*) FROM public.query_regress();
SELECT count(*) FROM public.query_regress_text();
SELECT count(*) FROM public.query_regress_spill();
SELECT count(*) FROM public.query_regress_spill_text();
SELECT count(*) FROM public.query_regress_command(17001, true);
SELECT count(*) FROM public.query_regress_command_row(17001, true, 'SELECT 1', 0.5);
SELECT count(*) FROM public.query_regress_sample();
SELECT count(*) FROM public.query_regress_find(17001);
SELECT count(*) FROM public.query_regress_history_size();
SELECT count(*) FROM public.query_regress_notify();
SELECT count(*) FROM public.query_regress_notify_resolved();
SELECT count(*) FROM public.query_regress_prune('35 days');

SELECT is(coalesce(current_setting('qr.planted', true), ''), '',
          'no planted function ran when a superuser called the extension');

SELECT ok(
    NOT EXISTS (
        SELECT 1
          FROM pg_proc p
          JOIN pg_depend d ON d.objid = p.oid AND d.classid = 'pg_proc'::regclass
                          AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e'
          JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = 'pg_query_regress'
         WHERE coalesce(array_to_string(p.proconfig, ','), '') <> 'search_path=pg_catalog, pg_temp'
    ),
    'every extension function pins search_path = pg_catalog, pg_temp'
);

SELECT is(
    (SELECT count(*) FROM pg_proc p
       JOIN pg_depend d ON d.objid = p.oid AND d.classid = 'pg_proc'::regclass
                       AND d.refclassid = 'pg_extension'::regclass AND d.deptype = 'e'
       JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = 'pg_query_regress'
      WHERE p.prosecdef),
    0::bigint,
    'no extension function is SECURITY DEFINER'
);

SELECT * FROM finish();
ROLLBACK;

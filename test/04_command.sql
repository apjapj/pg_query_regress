-- 04_command.sql: the Act command prints one EXPLAIN and never runs it. The row helper pins the
-- classification for text that a live pg_stat_statements fixture cannot build safely.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

SELECT count(*) FROM pg_catalog.pg_class;

BEGIN;

SELECT plan(11);

CREATE TEMP TABLE cmd_qid AS
SELECT queryid
  FROM pg_stat_statements
 WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
   AND queryid IS NOT NULL
   AND queryid <> 0
   AND query LIKE 'SELECT count(*) FROM pg_catalog.pg_class%'
 LIMIT 1;

SELECT is(
    (SELECT command FROM public.query_regress_command_row(1, true, 'SELECT 1', 12.5)),
    'EXPLAIN (VERBOSE, SETTINGS, FORMAT JSON) SELECT 1',
    'a visible single SELECT gets the least destructive command'
);

SELECT ok(
    (SELECT runnable AND cost LIKE '%12.5%' AND risk LIKE '%not a fix%'
       FROM public.query_regress_command_row(1, true, 'SELECT 1', 12.5)),
    'the command carries its planning cost and its risk'
);

SELECT is(
    (SELECT command FROM public.query_regress_command_row(2, true, 'SELECT $1', NULL)),
    NULL::text,
    'a bind parameter has no command'
);

SELECT is(
    (SELECT reason FROM public.query_regress_command_row(2, true, 'SELECT $1', NULL)),
    'the query text contains bind parameters; the command would need values and is not runnable',
    'the bind parameter reason is stated'
);

SELECT is(
    (SELECT reason FROM public.query_regress_command_row(3, true, 'SELECT 1; SELECT 2', NULL)),
    'the query text contains more than one statement; not runnable',
    'more than one statement is not runnable'
);

SELECT is(
    (SELECT reason FROM public.query_regress_command_row(4, true, 'CREATE TABLE x (id int)', NULL)),
    'the statement is a utility or unsupported statement; EXPLAIN would not be runnable',
    'a utility statement is not runnable'
);

SELECT is(
    (SELECT reason FROM public.query_regress_command_row(5, true, NULL, NULL)),
    'the query text is not visible to the caller; grant pg_read_all_stats if another role owns it',
    'hidden text is not runnable'
);

SELECT is(
    (SELECT reason FROM public.query_regress_command_row(0, true, 'SELECT 1', NULL)),
    'the queryid is NULL or 0; the identifier is not usable',
    'queryid 0 is not runnable'
);

SELECT ok(
    (SELECT runnable
            AND command LIKE 'EXPLAIN (VERBOSE, SETTINGS, FORMAT JSON) %'
       FROM public.query_regress_command((SELECT queryid FROM cmd_qid), true)),
    'a live visible statement gets a runnable EXPLAIN'
);

SELECT is(
    (SELECT reason FROM public.query_regress_command(999999, true)),
    'the statement is not in pg_stat_statements now; it may have been evicted or the caller cannot see it',
    'an absent statement says why it has no command'
);

SELECT ok(
    NOT EXISTS (
        SELECT 1
          FROM public.query_regress_command((SELECT queryid FROM cmd_qid), true)
         WHERE command ILIKE '%ANALYZE%'
    ),
    'the command never adds ANALYZE'
);

SELECT * FROM finish();
ROLLBACK;

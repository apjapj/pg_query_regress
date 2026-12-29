-- 05_review.sql: the Stage 4a sampler, tables, find, prune and size. The sample calls write inside
-- this transaction and roll back with it.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

SELECT count(*) FROM pg_catalog.pg_class;

BEGIN;

SELECT plan(12);

CREATE TEMP TABLE review_qid AS
SELECT queryid
  FROM pg_stat_statements
 WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
   AND queryid IS NOT NULL
   AND queryid <> 0
   AND query LIKE 'SELECT count(*) FROM pg_catalog.pg_class%'
 LIMIT 1;

SELECT ok(
    (SELECT statements > 0
       FROM public.query_regress_sample(now() - interval '2 days')),
    'a snapshot records statements'
);

SELECT ok(
    (SELECT statements > 0
       FROM public.query_regress_sample(now())),
    'a second snapshot records statements'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_snapshot),
    2::bigint,
    'both snapshots have one header row'
);

SELECT ok(
    (SELECT count(*) > 0 FROM public.query_regress_history),
    'the history has statement rows'
);

SELECT ok(
    (SELECT count(*) >= 2
       FROM public.query_regress_find((SELECT queryid FROM review_qid))),
    'find returns the retained timeline'
);

SELECT ok(
    (SELECT history_rows > 0 AND snapshots = 2 AND total_bytes > 0
       FROM public.query_regress_history_size()),
    'history size reports rows, snapshots and bytes'
);

SELECT is(
    (SELECT snapshots FROM public.query_regress_prune('1 day')),
    1::bigint,
    'prune removes the old snapshot'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_snapshot),
    1::bigint,
    'only the current snapshot remains'
);

SELECT is(
    (SELECT count(*) FROM public.query_regress_find((SELECT queryid FROM review_qid))),
    1::bigint,
    'find keeps the current timeline row'
);

SELECT is(
    (SELECT observed_interval FROM public.query_regress_history_size()),
    NULL::interval,
    'one remaining snapshot has no observed interval'
);

SELECT is(
    (SELECT count(*)
       FROM information_schema.columns
      WHERE table_schema = 'public'
        AND table_name = 'query_regress_history'
        AND column_name IN ('userid', 'query')),
    0::bigint,
    'the history stores no userid and no query text'
);

CREATE ROLE qr_no_grant;
SELECT ok(
    NOT has_table_privilege('qr_no_grant', 'public.query_regress_history', 'SELECT')
    AND NOT has_table_privilege('qr_no_grant', 'public.query_regress_snapshot', 'SELECT')
    AND NOT has_function_privilege('qr_no_grant', 'public.query_regress_sample(timestamptz)', 'EXECUTE'),
    'a role with no grant is refused by the tables and the sampler'
);

SELECT * FROM finish();
ROLLBACK;

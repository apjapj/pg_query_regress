-- 10_track.sql: pg_stat_statements.track must be visible in the answer.
CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

SELECT count(*) FROM pg_catalog.pg_class;

BEGIN;

SELECT plan(6);
TRUNCATE query_regress_snapshot, query_regress_history;

SET LOCAL pg_stat_statements.track = 'none';
SELECT is(
    (SELECT certainty FROM query_regress()),
    'not established',
    'track=none reports not established'
);
SELECT ok(
    (SELECT unknowns::text FROM query_regress() WHERE rank IS NULL ORDER BY unknowns LIMIT 1)
      LIKE '%track = none%',
    'track=none names the missing sampling'
);
SELECT throws_ok(
    'SELECT * FROM query_regress_sample(now())',
    '55000',
    NULL,
    'track=none refuses to record a misleading sample'
);
SELECT ok(
    (SELECT string_agg(query_regress_text, ' ') FROM query_regress_text()) LIKE '%track = none%',
    'track=none is rendered by the text reader'
);

TRUNCATE query_regress_snapshot, query_regress_history;
SET LOCAL pg_stat_statements.track = 'top';
SELECT public.query_regress_sample(now() - interval '1 minute');
SELECT count(*) FROM pg_catalog.pg_class;
SELECT public.query_regress_sample(now());
SELECT ok(
    EXISTS (SELECT 1 FROM query_regress() WHERE unknowns::text LIKE '%track = top%'),
    'track=top notes that nested statements are not counted'
);

SET LOCAL pg_stat_statements.track = 'all';
SELECT is(
    (SELECT count(*) FROM query_regress() WHERE unknowns::text LIKE '%track = top%'),
    0::bigint,
    'track=all does not carry the top-only caveat'
);

SELECT * FROM finish();
ROLLBACK;

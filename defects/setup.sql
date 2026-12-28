-- Run in each fresh database before CREATE EXTENSION pg_query_regress by scripts/check-defects.sh:
-- the tests read pg_stat_statements, which the test server preloads.
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

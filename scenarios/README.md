# Scenarios

These are the recorded surprises for the Diagnose stage. They use the stage 4 history shape as a
fixture, because the stage 4 tables and sampler are not part of stage 2.

`s1_ranking.sql` shows a busy unchanged statement outranking a genuinely slower one. `s2_short_window.sql`
shows a window older than the first snapshot. `s3_reset.sql` shows a global statistics reset returning
not established instead of a number.

Run them with `./scenarios/run.sh` against a database with `pg_query_regress` and
`pg_stat_statements` installed. Each scenario rolls back its fixture.

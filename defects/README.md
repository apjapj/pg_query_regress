# defects: re-injecting the bugs the tests already caught

Each pair here is one defect: `<id>.patch` reverses one fixed promise against
the default version's script (`pg_query_regress--0.3.0.sql`), and `<id>.meta` names the test that must fail while the patch is
applied. `scripts/check-defects.sh --local` runs the named test on the pristine tree (the control,
which must pass) and on the patched tree (which must fail), then reports how many recorded defects
are still caught.

```
make defects
./scripts/check-defects.sh --local
```

A defect the suite no longer catches is a regression: the command exits non-zero. A defect that
cannot run is reported and never counted as caught. The shared CI template runs the script once on
the newest major in the container matrix; a host-side run can point libpq at any major.

| id | found | test |
|---|---|---|
| `recovery-read-only-guard` | 2026-12-27 release-gap check | `test/11_closeout.sql` |
| `baseline-includes-current` | 2026-12-27 release-gap check | `test/01_query_regress.sql` |
| `missed-stats-reset` | 2026-12-27 release-gap check | `test/02_defects.sql` |
| `planning-dropped-from-ranking` | 2026-12-27 release-gap check | `test/14_planning_ranking.sql` |
| `no-calls-labelled` | family test run, 2026-12-31 | `test/18_no_calls_and_marks.sql` |
| `spill-ranked-by-volume` | 2026-12-28 temporary-file ranking | `test/15_spill_ranking.sql` |
| `extension-schema-before-catalog` | 2026-12-28 release audit | `test/17_search_path.sql` |

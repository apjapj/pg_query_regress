# pg_query_regress

**What got slower since yesterday?**

![Terminal output of pg_query_regress on PostgreSQL 18: after an index was dropped, one query became 758 times slower per call and is ranked first by the time it added, with a hint that the plan or data changed.](https://github.com/apjapj/pg_incident_watch/raw/main/images/pg_query_regress.png)

Part of the pg_incident_watch family. Pure SQL, PostgreSQL 14 and later, no restart, no
`shared_preload_libraries` for this extension. Status: **0.3.0** is the current release.

## What it does

`pg_query_regress` compares two `pg_stat_statements` snapshots. It has no background worker and no
preload of its own. Nothing is sampled unless someone calls `query_regress_sample()` (from `cron`,
`pg_cron` or by hand).

The extension compares two snapshots of `pg_stat_statements`, ranks statements by the total execution
and planning time they added between them, and explains the shape of each increase. It answers what
got slower, not why the server as a whole is slow.

`query_regress(window, factor)` returns the ranked rows and `query_regress_text(window, factor)`
renders them as short sentences. The baseline mean is the history up to the baseline snapshot; the
current mean, rows per call and I/O per call are the baseline-to-current window only. A statement
has regressed when its current window mean per call is at least `factor` times its baseline mean
(`factor` defaults to 2). Added total time ranks the rows; it is not the clean test. When the
comparison is complete, at least one statement was judged and none regressed, the readers return one
explicit `no regression found` row naming the factor, the window, how many statements were compared
and how many could not be judged. A missing history, reset, hidden rows, zero calls or any other
incomplete reading keeps the answer `not established` with the reason. The rows carry the two
snapshot times, the real interval, added execution and planning time, added calls, rows, blocks and
WAL, the baseline and window means, a kind, a certainty, a plan-change hint and the unknowns. `query_regress_command(queryid, toplevel)` prints the least
destructive next statement, one `EXPLAIN (VERBOSE, SETTINGS, FORMAT JSON)` command, with its planning
cost and the risk that a plan is not a fix. It never runs the command.

**Temporary files (0.2.0).** A sort or hash that no longer fits `work_mem` spills to disk, a common
reason a query got slower. `query_regress_spill(window, factor)` ranks statements by the temporary
blocks they wrote beyond their own baseline rate, so a statement that began spilling ranks above one
that only ran more often. Each row says `began spilling`, `spills more per call` (at least `factor`
times its baseline rate) or a smaller change, with the baseline and window blocks per call and the
bytes written. `query_regress_spill_text(window, factor)` renders the ranked rows. It reads the same
snapshots and gives the same `not established` reasons and one clean row, `no temporary-file growth
found`, when nothing grew.

**Since a deploy (0.3.0).** `query_regress_mark('<release>')` takes a snapshot at once and records
it under that label. `query_regress_since('<release>', factor)` and `query_regress_since_text()`
then compare the latest snapshot with it, so "what got slower since this release" needs no window
worked out by hand; with no label they use the latest mark. `query_regress_marks()` lists the marks
and the samples taken since each; `query_regress_unmark('<release>')` drops one. A mark holds no
snapshot back from `query_regress_prune()`, so keep the marks you still need inside the prune
interval; once its snapshot is pruned, `query_regress_since()` says so. A monitoring role needs
`EXECUTE` on `query_regress_since()` (or `_text`) and on `query_regress()`, which it calls, and
`SELECT` on `query_regress_mark`; the full list is in [INSTALL.md](INSTALL.md).

`pg_stat_statements` is the data source. It needs its own preload; this extension does not install,
preload or configure it, and says when it is absent. The basic report is complete without any
sibling, and no sibling is required in v0.1.

**History and alerts.** The readers compare retained snapshots. `query_regress_sample()` writes the history; the alert senders write the alert state;
`query_regress_find()` shows one statement timeline, `query_regress_prune()` removes old snapshots and
`query_regress_history_size()` reports the cost. `query_regress_notify()` sends `alerting` on onset
and escalation, `query_regress_notify_resolved()` sends `cleared`, and `query_regress_alert` stores
the current incident state. No query text is sent.

The design is in [docs/design.md](docs/design.md).

## Quick start

```sql
SELECT * FROM query_regress_sample();          -- take a snapshot; schedule it (cron or pg_cron)
-- a day later, or after the next deploy:
SELECT * FROM query_regress_text('1 day', 2);  -- statements at least twice as slow per call as before
SELECT * FROM query_regress_spill_text('1 day', 2);  -- statements that began spilling to disk, or spill twice as much
SELECT * FROM query_regress_command(<queryid>, true);  -- the EXPLAIN to run next; returned, never run

SELECT * FROM query_regress_mark('release 2026-12-31');  -- just before a deploy
-- after the deploy, once the scheduled sampler has run again:
SELECT * FROM query_regress_since_text('release 2026-12-31');  -- what got slower since that release
```

**Next: what changed in the plan.** The printed `EXPLAIN` has no `ANALYZE`, because running the
statement is your decision. Where running it is safe, add `ANALYZE, BUFFERS` and pass the JSON to
[pg_slow_cause](https://github.com/apjapj/pg_slow_cause) 0.2.0 or later:
`slow_cause_save(plan, source => 'explain')` keeps it under its query id (a `VERBOSE` plan carries
it), and `slow_cause_compare(<older plan_id>, <newer plan_id>)` shows which plan nodes appeared,
disappeared or slowed down between an older saved plan of the same statement and this one, with the
causes found on each side. pg_slow_cause is optional; this report is complete without it.

## PostgreSQL 13 and older

PostgreSQL 13 and older are not supported. On PostgreSQL 13.23 (2026-10-29), `CREATE EXTENSION
pg_query_regress` fails with:

```text
PostgreSQL 13 and older: needs PostgreSQL 14 or later; this is 13.x
```

## Install

`pg_stat_statements` must be preloaded first (`shared_preload_libraries = 'pg_stat_statements'`, a
restart, then `CREATE EXTENSION pg_stat_statements`); this extension needs no preload of its own.

From PGXN:

```bash
pgxn install pg_query_regress
```

Or from a clone of this repository:

```bash
git clone https://github.com/apjapj/pg_query_regress
cd pg_query_regress
sudo make install
```

```sql
CREATE EXTENSION pg_query_regress;
```

**Upgrading from 0.1.0:** install the new files, run `ALTER EXTENSION pg_query_regress UPDATE;`
and grant `EXECUTE` on `query_regress_spill(interval, double precision)` and
`query_regress_spill_text(interval, double precision)` to your monitoring role. Existing grants and
history are kept. Details are in [INSTALL.md](INSTALL.md#upgrading-from-010).

The function and table grants are documented in [INSTALL.md](INSTALL.md). A small install and uninstall script pair is in `scripts/sql/`.

<!-- BEGIN family section: generated from scripts/family.toml by scripts/family-section.py; edit the list, not this text -->
## The family

pg_query_regress is one of a family of small, pure-SQL PostgreSQL extensions. Each one answers one question and installs on its own. Any combination can share a database. The family at the time of this release:

| Extension | Question it answers |
|---|---|
| [pg_lock_tree](https://github.com/apjapj/pg_lock_tree) | What is stuck right now? |
| [pg_bloat_cause](https://github.com/apjapj/pg_bloat_cause) | What is keeping dead rows from being cleaned up? |
| [pg_limit_runway](https://github.com/apjapj/pg_limit_runway) | Which hard limit will we hit next, and when? |
| [pg_migration_guard](https://github.com/apjapj/pg_migration_guard) | Will this change lock production? |
| [pg_config_risk](https://github.com/apjapj/pg_config_risk) | Which setting is putting my data at risk? |
| **pg_query_regress** (this extension) | What got slower since yesterday? |
| [pg_index_waste](https://github.com/apjapj/pg_index_waste) | Which indexes cost more than they give? |
| [pg_slow_cause](https://github.com/apjapj/pg_slow_cause) | What in this plan is making the query slow? |
| [pg_wal_pressure](https://github.com/apjapj/pg_wal_pressure) | Why is WAL piling up? |
| [pg_lag_cause](https://github.com/apjapj/pg_lag_cause) | Why is the standby behind? |
| [pg_upgrade_ready](https://github.com/apjapj/pg_upgrade_ready) | What will break when I upgrade? |
| [pg_privilege_drift](https://github.com/apjapj/pg_privilege_drift) | Who can do more than they should? |
| [pg_connection_cause](https://github.com/apjapj/pg_connection_cause) | Who is using all the connections? |
| [pg_corruption_scope](https://github.com/apjapj/pg_corruption_scope) | What is damaged, and how far does it go? |

The current list, the shared alert format and the reference listener are in [pg_incident_watch](https://github.com/apjapj/pg_incident_watch). That repository also has the script that installs the extensions together in one database and runs their tests.
<!-- END family section -->

## Development

```bash
make lint              # database-free checks and the positive contract check
make prove             # pgTAP, against a database with the extension installed
make scenarios         # the recorded surprises, as text
make bench-overhead    # the stated read-overhead fixture; --force is passed by the target
make check-upgrade     # 0.1.0 + ALTER EXTENSION UPDATE converges on a fresh install
make check-uninstall   # DROP EXTENSION and the script pair leave no objects
make check-floor       # the PostgreSQL 14 floor guard is present and correct
./ci/job.sh 14         # a scratch server in Docker, on PostgreSQL 14
./ci/job.sh 19         # a scratch server in Docker, on PostgreSQL 19.0
```

The Docker fixture preloads `pg_stat_statements`, which the Diagnose tests need. Every release is
tested on PostgreSQL 14, 15, 16, 17, 18 and 19.0 and on a physical streaming standby. The local
Docker matrix in `ci/job.sh` covers the same majors when a Docker daemon is available.

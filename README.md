# pg_query_regress

**What got slower since yesterday?**

Part of the pg_incident_watch family. Pure SQL, PostgreSQL 14 and later, no restart, no
`shared_preload_libraries` for this extension. Status: **0.1.0, the first public release.**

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

`pg_stat_statements` is the data source. It needs its own preload; this extension does not install,
preload or configure it, and says when it is absent. The basic report is complete without any
sibling, and no sibling is required in v0.1.

**Stage 4 ships the snapshot and history tables, the sampler and the family alert contract.** The
readers compare retained snapshots. `query_regress_sample()` writes the history; the alert senders write the alert state;
`query_regress_find()` shows one statement timeline, `query_regress_prune()` removes old snapshots and
`query_regress_history_size()` reports the cost. `query_regress_notify()` sends `alerting` on onset
and escalation, `query_regress_notify_resolved()` sends `cleared`, and `query_regress_alert` stores
the current incident state. No query text is sent.

The design is in [docs/design.md](docs/design.md).

## PostgreSQL 13 and older

PostgreSQL 13 and older are not supported. On PostgreSQL 13.23 (2026-10-29), `CREATE EXTENSION
pg_query_regress` fails with:

```text
PostgreSQL 13 and older: needs PostgreSQL 14 or later; this is 13.x
```

## Install

```bash
git clone <this repository>
cd pg_query_regress
sudo make install
```

```sql
CREATE EXTENSION pg_query_regress;
```

The Diagnose readers, Act command, Review sampler and alert senders exist. The function and table grants are documented
in [INSTALL.md](INSTALL.md). A small install and uninstall script pair is in `scripts/sql/`.

## The family

This tool answers one question and installs independently. The family's alert contract and the other
tools are in the pg_incident_watch umbrella. The product name of any commercial tool reviewed in the
landscape pages is internal and does not appear here.

## Development

```bash
make lint              # database-free checks and the positive contract check
make prove             # pgTAP, against a database with the extension installed
make scenarios         # the recorded surprises, as text
make bench-overhead    # the stated read-overhead fixture; --force is passed by the target
make check-upgrade     # no older installable version; explicit update converges on a fresh install
make check-uninstall   # DROP EXTENSION and the script pair leave no objects
make check-floor       # the PostgreSQL 14 floor guard is present and correct
./ci/job.sh 14         # a scratch server in Docker, on PostgreSQL 14
./ci/job.sh 19         # a scratch server in Docker, on PostgreSQL 19.0
```

The Docker fixture preloads `pg_stat_statements`, which the Diagnose tests need. Every release is
tested on PostgreSQL 14, 15, 16, 17, 18 and 19.0 and on a physical streaming standby. The local
Docker matrix in `ci/job.sh` covers the same majors when a Docker daemon is available.

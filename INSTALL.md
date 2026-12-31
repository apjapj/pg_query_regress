# Installing pg_query_regress

**For: whoever installs it and whoever grants a monitoring role access to it.**

## Requirements

| | |
|---|---|
| PostgreSQL | **14 or later.** |
| Preloaded libraries | None for this extension. The data source, `pg_stat_statements`, needs its own preload. |
| Privileges to install | A superuser, for `CREATE EXTENSION`. |
| Reads | `pg_stat_statements`, and the extension's `query_regress_snapshot` and `query_regress_history` tables. Both tables are installed by 0.1.0, so the readers compare them. They return not established when the history has fewer than two comparable snapshots, and one explicit `no regression found` row only when every relevant reading succeeded, at least one statement was judged and none regressed at the factor (default 2). |

This extension does not install, preload or configure `pg_stat_statements`. Without that data source
the report cannot compare statements, and says so.

## Install

```bash
git clone <this repository>
cd pg_query_regress
sudo make install
```

```sql
CREATE EXTENSION pg_query_regress;
```

The extension files must be on the server. Managed services that do not allow this are not promised.

## Upgrading from 0.1.0

Install the new files (`pgxn install pg_query_regress` or `sudo make install` from the new
release), then in each database that has the extension:

```sql
ALTER EXTENSION pg_query_regress UPDATE;   -- 0.1.0 to 0.2.0; no restart
```

The update is a security fix as well as a feature: it replaces every function with one that pins
`search_path = pg_catalog, pg_temp` (see the 0.2.0 changelog), and adds `query_regress_spill()` and
`query_regress_spill_text()`. It changes no table or column, keeps every existing grant and keeps
the history, so the new ranking works over snapshots taken by 0.1.0.

Until you can update, on PostgreSQL 14 keep untrusted roles from creating objects in the schema the
extension is installed in (for `public`: `REVOKE CREATE ON SCHEMA public FROM PUBLIC;`). The two new functions are revoked from `PUBLIC`, so a
monitoring role set up for 0.1.0 needs them granted (replace `qr_monitor` with your role):

```sql
GRANT EXECUTE ON FUNCTION query_regress_spill(interval, double precision) TO qr_monitor;
GRANT EXECUTE ON FUNCTION query_regress_spill_text(interval, double precision) TO qr_monitor;
```

Until then that role gets `permission denied` from the new functions and keeps everything else.

## Alternative script pair

After `make install`, the same extension can be created or removed with:

```bash
psql -f scripts/sql/install.sql
psql -f scripts/sql/uninstall.sql
```

This is a convenience pair, not a managed-service script route. The generated route with no
`CREATE EXTENSION` is a later stage.

## Grants matrix

The Diagnose readers, the Act command, the sampler and the alert functions exist and are revoked from `PUBLIC`. The two history tables and the alert state table exist. The matrix is the installed shape.

| Object | Grant | Why | Without it |
|---|---|---|---|
| `CREATE EXTENSION` | superuser | installs the extension files | refused |
| `pg_read_all_stats` | monitoring role, optional | see other roles' queryid and query text | other roles' queryid and text are hidden; their statements are not established |
| `query_regress(window, factor)`, `query_regress_text(window, factor)` | `EXECUTE` to the monitoring role | the ranked report and its text | refused |
| `query_regress_spill(window, factor)`, `query_regress_spill_text(window, factor)` | `EXECUTE` to the monitoring role | the temporary-file ranking and its text (0.2.0) | refused |
| `query_regress_since(label, factor)`, `query_regress_since_text(label, factor)` | `EXECUTE` on both and on `query_regress(interval, double precision)`, plus `SELECT` on `query_regress_mark` and the monitoring role's history `SELECT` | what got slower since a deploy mark (0.3.0) | refused |
| `query_regress_marks()` | `EXECUTE` and `SELECT` on `query_regress_mark` and `query_regress_snapshot` | the marks and the samples since each (0.3.0) | refused |
| `query_regress_mark(label)` | `EXECUTE`, the sampler's grants, and `SELECT, INSERT` on `query_regress_mark`, to the role that runs deploys | sets a mark with a sample (0.3.0) | refused |
| `query_regress_unmark(label)` | `EXECUTE` and `SELECT, DELETE` on `query_regress_mark` | drops a mark (0.3.0) | refused |
| `query_regress_mark` | no grant to `PUBLIC`; explicit `REVOKE ALL ... FROM PUBLIC` | labels and times only; no host, path or user | refused |
| `query_regress_snapshot`, `query_regress_history` | no grant to `PUBLIC`; explicit `REVOKE ALL ... FROM PUBLIC` | only the named sampler, prune, monitoring and alerter roles read or write the history | any role could read the workload history or insert false samples |
| `query_regress_sample(timestamptz)` | `EXECUTE` to the sampler | writes the one snapshot | refused |
| `query_regress_snapshot`, `query_regress_history` | `SELECT, INSERT` to the sampler | the sampler reads and writes its history | refused, with a hint naming the tables |
| `query_regress_snapshot`, `query_regress_history` | `SELECT (sampled_at)` and `DELETE` to the prune role | retention; `DELETE ... WHERE sampled_at` needs the column grant | prune refused; only `sampled_at` is readable, not the other columns |
| the same tables | `SELECT` to the monitoring role | review and comparison | report cannot read history |
| `query_regress_command(queryid, toplevel)` | `EXECUTE` to the monitoring role | the printed next statement, its cost and risk | refused |
| `query_regress_command_row(...)` | `EXECUTE` to the monitoring role; internal | the classification seam called by `query_regress_command()` | command refused |
| `query_regress_find(queryid)`, `query_regress_history_size()` | `EXECUTE` to the monitoring role | timeline and history cost | refused |
| `query_regress()` | `EXECUTE` to the alerter | the senders call the reader with the caller's rights | refused |
| `query_regress_snapshot`, `query_regress_history` | `SELECT` to the alerter | the senders call `query_regress()` with the caller's rights | refused with a hint naming the tables |
| `query_regress_alert` | no grant to `PUBLIC`; `SELECT, INSERT, UPDATE, DELETE` to the alerter | the senders read, write and forget the incident state | refused |
| `query_regress_notify`, `query_regress_notify_resolved` | `EXECUTE` to the alerter | sends the family payloads | refused |

**Cost.** The readers run only when called. Each call reads two snapshots from the history and
reads `pg_stat_statements` once, which loads its query-text file. That is fine for
an operator query or a scheduled check every few minutes; it is not meant for sub-minute polling on
a server with a large `pg_stat_statements.max`.

No extension-owned table or function may be readable or writable by `PUBLIC`. The grant test
asserts that default in the installed catalogs, including the two history tables and the alert state
table, and adds a role with no grant, which must be refused.

Everything runs with the caller's rights and nothing is `SECURITY DEFINER`. Every function pins
`search_path = pg_catalog, pg_temp`, names the extension's own objects with their schema and reaches
`pg_stat_statements` through the schema it is installed in, so objects that other roles create in
the extension's schema are never called. The report and command
functions write nothing. The sampler writes history and the alert senders write the alert state; the
sampler is primary-only and refuses a standby or a read-only transaction with
`object_not_in_prerequisite_state`.

## Uninstall

```sql
DROP EXTENSION pg_query_regress;
```

The Stage 4 install has the two history tables and the alert state table. The Stage 5 uninstall
check proves a clean drop after they exist.

## What it never does

It never installs, preloads or resets `pg_stat_statements`; never runs an `EXPLAIN` or `EXPLAIN
ANALYZE`; never reads a log, a plan, parameter values or a client address; and never claims that a
counter change is the cause of a slow server.

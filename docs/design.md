# pg_query_regress: design note

**Status: approved; 0.1.0 released, 0.2.0 adds the temporary-file ranking and the search_path fix; 0.3.0 (2026-12-31) drops the label on statements with no new calls and adds deploy marks. The close-out suite verifies the findings on PostgreSQL 14 to 19.0.**
**The core `pg_stat_statements` columns, the reset signals and the plan-change hints were verified by the stage 2 tests on every major; the close-out audit's findings were reproduced and fixed on 2026-12-14.**

## The question

**What got slower since yesterday?**

The tool compares two snapshots of `pg_stat_statements`, ranks statements by the total execution and
planning time they added between them, and explains the shape of each increase. The default window is
24 hours, but "yesterday" is a window rather than a calendar day: the baseline is the newest snapshot
at or before `now() - window`, and the current point is the newest snapshot.

It does not run a query, connect to another server, read a log or install `pg_stat_statements`. It is
pure SQL, PostgreSQL 14 and later, no restart and no `shared_preload_libraries` for this extension.
`pg_stat_statements` does need its own preload; this tool cannot provide it and says so when it is
missing.

## Why this one is built: the sampler is shared

The blueprint says to build this lowest-priority tool only if the sampling design is shared with the
other tools' history and is nearly free. It is. `query_regress_sample()` follows the family shape:
one `*_history` table, one sampler, one prune, the same scheduled beat as the other tools. It adds no
daemon, no collector, no new scheduler and no separate retention policy. On a deployment that
already schedules the family samplers, it is one more statement on that beat.

What is not free is the history. One row per statement per sample is the price of comparing
statement counters over days; no amount of sharing removes it. The default retention is 35 days, the
same as the other history tools, and `query_regress_history_size()` states the row count and bytes so
the cost is visible before it is a surprise. If that cost is unacceptable, the correct answer is a
longer sample interval or a shorter retention, not a second sampling mechanism.

## Diagnose

`query_regress(window interval DEFAULT '1 day', factor double precision DEFAULT 2)` returns one row per
statement that added total time, worst first. `query_regress_text(window, factor)` renders the same
rows as short sentences. The basic report is complete without any sibling.

Each row carries:

- the statement identity and its current text, when the caller can see it;
- the baseline and current snapshot times, and the real interval between them;
- **added total time**, the ranking column, split into execution and planning time;
- added calls, rows, shared blocks, temporary blocks and WAL;
- the baseline mean execution time (the history up to the baseline snapshot), the current window
  mean execution time, and their per-call ratio;
- a **kind**: `slower per call`, `more calls`, `more rows`, `more planning`, `more I/O`, `mixed`, or `no regression`; empty when the statement had no calls in the window (0.3.0);
- a **certainty**: `measured`, `derived` or `not established`;
- a plan-change **hint** and the unknowns that stop it being a finding.

A statement's identity is `(dbid, queryid, toplevel)`. Rows for different users are summed, because
the question is about the statement rather than one role. `userid` is not stored and is not part of
the history key: the sampler sums the counters across users before writing the one row per statement
per sample, so the per-user split cannot be recovered from the history. `dbid` is the current
database: the history belongs to this database, and there is no cross-database fan-out.
`toplevel = false` is kept separate because nested statements are not the caller's statement.

Without `pg_read_all_stats`, `pg_stat_statements` hides `queryid` and the text of another role's
statements. Those rows cannot be identified or summed, so they are not established rather than
silently missing from the ranking.

The ranking is by added total time, as the question asks. That is not the same as "the most
regressed query": a high-traffic statement with unchanged per-call time can outrank a low-traffic
statement that became much slower. The `kind` and per-call columns make that visible rather than
hiding it.

**Window means.** The baseline mean, and the baseline rows per call and I/O per call, are the history
up to the baseline snapshot: the baseline counters divided by its calls. The current mean, rows per
call and I/O per call are the window only: the difference of the current and baseline counters divided
by the difference of their calls. A statement with no calls in the window has no current mean and is
not judged. A statement has **regressed** when its current window mean per call is at least `factor`
times its baseline mean (default 2). Added total time is the ranking column; it is not the clean test.

The reader excludes rows whose live `pg_stat_statements` text is a call to `query_regress_sample(...)`.
Those statements are the tool's own sampling, not user workload; they are neither findings nor
`could not be judged` rows, and they do not affect the clean verdict.

**The clean verdict.** When every reading the verdict depends on succeeded, at least one statement
was compared, and none regressed, both readers return one explicit row: kind `no regression`,
certainty `measured`, and a text that names the factor, how many statements were compared and how
many could not be judged, the requested and observed window, and the two readers. The row is not
emitted, and the reader stays `not established` with the reason, when: the history tables or
`pg_stat_statements` are absent or unreadable, there are fewer than two comparable snapshots, the
comparison is shorter than the requested window, the stats were reset or counters went backwards,
`stats_since` started after the baseline, deallocation rose, there are no judged calls to compare,
the server is in recovery, or attributed rows are hidden or unusable. Statements present at only one
end, and paired statements with no calls in the window, are counted as could not be judged; they
cannot have regressed, so they do not by themselves suppress the clean row. Plan-change hints and
missing query text do not affect the counter verdict; they are reported but do not make it clean or
unclean.

**Plan-change hints.** `pg_stat_statements` stores counters, not plans. The tool can say that mean
execution time rose while rows per call stayed flat, or that shared reads, temporary blocks or WAL per
call rose, or that planning time now dominates. That is a hint that the plan or the data changed. It
is never proof, because the plan text, parameter values and statistics are not in the snapshot.

### Temporary-file ranking (0.2.0)

A sort, hash or materialize step that no longer fits `work_mem` writes temporary files, and that is
one of the most common reasons a statement got slower. The time ranking shows the cost but not the
cause, so 0.2.0 adds a second ranking over the same snapshots:
`query_regress_spill(window interval DEFAULT '1 day', factor double precision DEFAULT 2)` and
`query_regress_spill_text(window, factor)`. No table, column or sampler changes: the history already
stores `temp_blks_written`, so an existing 0.1.0 history is read as it is.

The ranking column is **extra temporary blocks written**: the window's `temp_blks_written` minus the
baseline blocks per call times the window's calls. More calls at an unchanged rate add nothing; a
statement that starts spilling adds everything it wrote. Ranking by the raw blocks the window wrote
would put the busiest steady statement first, which answers a volume question, not "what started
spilling". The raw figure is still in each row as `added_temp_blks_written` and `added_temp_bytes`.

The baseline and window rates follow the window-means rule above: blocks per call up to the baseline
snapshot, and the window's difference of blocks over its difference of calls. Each row has a kind:
`began spilling` (none per call at baseline, some in the window), `spills more per call` (at least
`factor` times the baseline rate), `spill rose below the factor`, `no spill growth` or
`no temporary files`. A statement **grew** in the first two kinds; only those get the hint
(`work_mem`, the plan or the data changed), and the hint carries the same not-proof unknown as the
time ranking. Ranked rows are those with extra blocks above zero, so a rise below the factor is
ranked after the growth but does not stop the clean row.

The prerequisites, snapshot choice, certainty rules, sampler exclusion and the reasons that stop a
clean row are the same as `query_regress()`. The clean row has kind `no spill growth found`,
certainty `measured`, and names the factor, window and counts. `temp_blks_written` counts temporary
files only; temporary tables are local blocks and are not in this ranking.

## Detect

Detect is on the family contract: `query_regress_notify()` sends `alerting` on the `query_regress`
channel, `query_regress_notify_resolved()` sends `cleared`, and the state table is
`query_regress_alert`.

A statement alerts only when both conditions hold in the current comparison window:

1. its added total time is at least `min_added` (default 10 seconds); and
2. its current window mean execution time per call is at least twice its baseline mean.

The second condition is what keeps this from paging on traffic alone. Onset is the first sample that
meets both. Escalation is the same `alerting` event with a higher `level`, when added total time has
at least doubled since the last notification. It clears once, when the statement no longer meets both
conditions. The payload carries `tool`, `channel`, `event`, `subject`, `sampled_at`, `level` and
`previous_level`, plus `queryid`, `toplevel`, `added_total_ms`, the two means, calls and the hint. The
`subject` is `queryid <id>` (with `toplevel false` when it applies), stable for the life of one
statement's incident. No query text is sent.

The function returns the number of notifications it raised, so zero is a visible healthy result.
Thresholds are arguments with defaults; there are no hidden settings.

## Act

`query_regress_command(queryid, toplevel)` returns the least destructive next statement, its cost and
its risk. It prints; it never executes. The command is:

```sql
EXPLAIN (VERBOSE, SETTINGS, FORMAT JSON) <the statement text>
```

It never adds `ANALYZE`, because that would execute the statement, and it never guesses at `ANALYZE`,
`VACUUM`, an index or a configuration change from counters alone. The cost is planning time plus the
locks planning takes; the risk is that a plan is not a fix. The command is `not runnable` when the
text contains bind parameters, is not a single statement, is a utility statement, or is not visible
to the caller. The tool says which reason applies rather than printing a statement that would fail or
do something different.

## Review

`query_regress_sample(sampled_at timestamptz DEFAULT NULL)` is the only writer. It stores one header
row in `query_regress_snapshot` (snapshot time, `pg_stat_statements` reset time and deallocation
count) and one row per statement in `query_regress_history` (the cumulative counters, `stats_since`
where the server exposes it, and the queryid identity). The statement row has no `userid`; it is
summed across users as described under Diagnose. A supplied `sampled_at` exists so fixtures can lay
down a timeline.

`query_regress_find(queryid)` shows one statement's retained timeline.
`query_regress_prune(older_than interval DEFAULT '35 days')` deletes old snapshots and history and
returns the rows removed. A NULL or negative interval is rejected with `invalid_parameter_value`;
zero is allowed and means "older than now". `query_regress_history_size()` reports rows, snapshots,
bytes and the observed sample interval. Query text is not stored in history; the report reads the
current text from `pg_stat_statements` and says `not established` when it has been evicted or is
masked.

`query_regress_sample()` is primary-only because it writes the two history tables. On a standby, or
in a read-only transaction, it raises `object_not_in_prerequisite_state` with a message that says
the sampler writes history and is primary-only. The readers remain read-only and still return the
not-established row when the history is empty.

**Retention.** The documented maximum is 35 days, and the scheduled prune passes exactly that value.
The maximum is not self-enforcing: the extension never prunes by itself. The installer or the DBA
must schedule `SELECT query_regress_prune('35 days');` daily with `pg_cron` or a host cron job, using
a role with `DELETE` on the two history tables. Without that schedule the history grows without bound
and the 35-day maximum is not met. Deleted rows can remain in base backups, WAL and on replicas after
the prune, so the maximum applies to the live table, not to every copy of it.

## What it reads, and what it cannot see

It reads `pg_stat_statements` for the current cumulative counters and text, `pg_stat_statements_info`
for `stats_reset` and `dealloc`, and its own two history tables. It checks that `pg_stat_statements`
is installed through `pg_extension`; it does not declare it as a hard dependency, because the tool
still installs and can explain the absence.

The per-statement `stats_since` column exists from PostgreSQL 17; 14 to 16 do not expose it. On those
majors, reset detection uses the global `stats_reset` and a decrease in any stored counter. The tool
records `stats_since` as null where it does not exist, and the output says which signal it used. It
does not pretend a missing column is evidence that nothing was reset.

**Not established, and said so in the output:**

| Case | The tool says |
|---|---|
| `pg_stat_statements` is absent, or installed but not preloaded | no comparison; install or preload it, which this tool cannot do |
| fewer than two comparable snapshots, or no baseline snapshot | not established; the sample history does not cover the question |
| the statement's counters went backwards, or `stats_since` is newer than the baseline where that column exists | not established; the stats were reset or restarted |
| `pg_stat_statements_info.dealloc` rose between snapshots and the statement was absent at either end | not established; it may be new, evicted, or both |
| the statement is absent at baseline or current | new or removed, not established as a regression |
| `queryid` is null or 0, or several identities collapse to one | not established; the identifier is not usable |
| every relevant reading succeeded, at least one statement was judged and none regressed at the factor | one `no regression` row naming the readers, window, factor, compared count and unjudged count |
| the first snapshot is less than a full window old | the comparison is shorter than requested; the real interval is shown |
| the caller lacks `pg_read_all_stats` for another role's statements | queryid and text not established; those rows cannot be ranked |
| any claim about the plan, parameter values, statistics or data | a hint, not established |
| another database, another node, a standby or the time between samples | not seen |
| locks, waits, cache state, operating system I/O and why the time was spent | not seen |

`pg_stat_statements` aggregates executions. It cannot show the distribution of individual calls, the
parameter values, the plan text, or whether a plan changed. Its `plans` counter counts planning
events, not distinct plans. Its queryid does not encode `search_path`, role settings or parameter
values, so two contexts can share one id. The tool never turns any of that into a fact.

## Grants

| Object | Grant | Why | Without it |
|---|---|---|---|
| `CREATE EXTENSION` | superuser | installs the extension files | refused |
| `pg_read_all_stats` | monitoring role, optional | see other roles' queryid and query text | other roles' queryid and text are hidden; their statements are not established |
| `query_regress_snapshot`, `query_regress_history` | no grant to `PUBLIC`; explicit `REVOKE ALL ... FROM PUBLIC` | only the named sampler, prune, monitoring and alerter roles read or write the history | any role could read the workload history or insert false samples |
| `query_regress_sample(timestamptz)` | `EXECUTE` to the sampler | writes the one snapshot | refused |
| `query_regress_snapshot`, `query_regress_history` | `SELECT, INSERT` to the sampler | the sampler reads and writes its history | refused, with a hint naming the tables |
| `query_regress_snapshot`, `query_regress_history` | `SELECT (sampled_at)` and `DELETE` to the prune role | retention; `DELETE ... WHERE sampled_at` needs the column grant | prune refused; only `sampled_at` is readable, not the other columns |
| the same tables | `SELECT` to the monitoring role | review and comparison | report cannot read history |
| `query_regress`, `query_regress_text`, `query_regress_command`, `query_regress_find`, `query_regress_history_size` | `EXECUTE` to the monitoring role | the reader interface | refused |
| `query_regress_command_row(...)` | `EXECUTE` to the monitoring role; internal | the classification seam called by `query_regress_command()` | command refused |
| `query_regress()` | `EXECUTE` to the alerter | the senders call the reader with the caller's rights | refused |
| `query_regress_snapshot`, `query_regress_history` | `SELECT` to the alerter | the senders call `query_regress()` with the caller's rights | refused, with a hint naming the tables |
| `query_regress_alert` | no grant to `PUBLIC`; `SELECT, INSERT, UPDATE, DELETE` to the alerter | the senders read, write and forget the incident state | refused |
| `query_regress_notify`, `query_regress_notify_resolved` | `EXECUTE` to the alerter | sends the family payloads | refused |

The stage 1 grant test asserts that no extension-owned table or function is readable or writable by
`PUBLIC`. Stage 4 extends the same test to `query_regress_snapshot`, `query_regress_history` and
`query_regress_alert`, and adds a role with no grant, which must be refused. The alerter role test
runs the documented path and checks that it sends one notification without a permission error.

Everything runs with the caller's rights and nothing is `SECURITY DEFINER`. The report and command
functions write nothing.

## The fixture

One scratch PostgreSQL instance per major, 14 to 19, created for the run with a
unique name and a label and removed by exact name; no shared cluster, no prune. The fixture preloads
`pg_stat_statements` itself, because that is the data source, and creates both extensions. It runs
with and without `pg_read_all_stats`.

Cases: a statement that is genuinely slower per call; a statement that only ran more often; a
statement with more rows per call; planning time becoming dominant; a stats reset between snapshots;
an eviction and a reappearance; a statement absent at baseline; `queryid` 0; a statement with no calls in the window; a baseline less than a
full window old; a first sample only; no `pg_stat_statements`; a parameterized statement whose
command is not runnable; a masked query text; a clean server with no regression; alert onset,
escalation, silence, and clear; prune; and a schedule that leaves exactly the expected rows. The
fixture lays down `sampled_at` values directly where it needs a timeline, and separately proves that
`query_regress_sample()` reads the live view.

## The one risk

**The ranking can become a traffic report.** Added total time points at the statement that consumed
the most time, not necessarily the one that regressed, so a busy unchanged query can top the list and
a low-traffic query that became ten times slower can sit below it. The mitigation is to keep the
question's ranking but label the kind and show per-call before and after; Detect requires both added
time and a doubling per call, so it does not page on traffic alone; and the tool never says a
statement is the cause of a slow server. It says what the counters establish.

## Family contract

All objects are prefixed `query_regress_*`. If a custom setting is added it is
`query_regress.<setting>`; none is planned. The tool needs no sibling and its basic report is complete
alone. `pg_stat_statements` is a data source, not a family sibling and not an optional expansion.

From stage 4 the tool sends on the `query_regress` channel under the `ALERTS.md` contract, with
`tool = pg_query_regress`. Until then the contract check is negative: no `NOTIFY`, no channel, no
history table, no alert table. From stage 4 it is positive: one channel, both required events, the
required keys, `level` and `previous_level`, no query text and no credentials in a payload. The
contract is only ever added to.

### Optional siblings

None in v0.1. No sibling is needed, read or named. The basic report is complete alone, and the
Diagnose rows, ranking, certainty and Act commands are identical with or without any other extension.

If a released sibling is added later, it follows the umbrella contract. Detection is through
`pg_extension` by `extname`; the namespace is `extnamespace` joined to `pg_namespace`; the version is
`extversion` compared with a documented minimum. Only its documented read function or view is called,
with the caller's rights, and never its tables, settings or `SECURITY DEFINER` functions. The
expanded fields have four states: `not installed`, `not supported`, `not established`, and a value
including zero. A basic row may say `not established`, but never `not installed` for a sibling it did
not use. Fixtures run with the sibling installed, absent and older; a released pair is added to the
family stack manifest.

## Stages

1. Skeleton: control file, 0.1.0, install and uninstall scripts, grants matrix with the no-`PUBLIC`
   grant test, lint, `pgxn.toml`, CI on 14 to 18 and 19.0 when listed, and the negative contract
   check.
2. Diagnose: `query_regress()`, `query_regress_text()`, the kinds, certainty, hints and the
   not-established cases; scenarios that show the surprises and a defects suite.
3. Act: `query_regress_command()`, the statement, its cost and its risk. Printed, never run.
4. Detect and Review: `query_regress_sample()`, the history and snapshot tables, prune, find, history
   size, `query_regress_notify()`, `query_regress_notify_resolved()` and the family contract check.
5. Benchmark script with the stated fixture and a self-check; upgrade check; uninstall check; tag
   v0.1.0.

CI runs PostgreSQL 14, 15, 16, 17, 18 and 19.0. The local Docker matrix covers the same majors when a
Docker daemon is available; the 2026-12-14 close-out ran 14, 15, 16, 17, 18 and 19.0.

## Out of scope

Installing, preloading, configuring or resetting `pg_stat_statements`; running a query, `EXPLAIN`,
`EXPLAIN ANALYZE` or `auto_explain`; collecting or storing plans; parsing SQL; query rewriting; index
or configuration advice; parameter values; per-execution distributions; cross-database or cross-node
fan-out; standby or replica data; another tool's history; dashboards, a UI or a hosted service;
credentials; and any claim that a counter change is the cause of a slow server. `pg_stat_monitor`,
`pg_profile` and `powa` remain different tools; this one owns only the family's ranked answer to what
got slower since yesterday.

## Name check and what was checked

`pg_query_regress` is not on PGXN as of 2026-10-24 and is not on the family's reserved list.

The design was checked against `ALERTS.md`, the family membership test and the `pg_slow_cause` design
note. No full fixture has been run for this note. An ad hoc scratch check on PostgreSQL 14 to 18
confirmed the core columns and `pg_stat_statements_info`, showed that `stats_since` exists only from
17, and showed that without `pg_read_all_stats` another role's `queryid` and text are hidden. Reset
behaviour, eviction, the alert edges and the plan-change hints remain unverified until stage 2 proves
them on every major.

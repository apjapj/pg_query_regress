# pg_query_regress changes

Security reports go to security@slonik.vip.

## 0.3.0 - 2026-12-31

A fix for a misleading label, deploy marks, and a release-tag CI fix.

- **Fix: no label on statements that did not run.** A statement with no calls between the two
  snapshots, such as a one-off `GRANT`, came back as kind `mixed` with the hint "planning time now
  dominates", because the planning test compared 0 with half of 0. Such a row now has no kind and no
  hint, and the planning hint needs added time above zero. These rows were never ranked, so no ranking
  changes. New test `test/18_no_calls_and_marks.sql`.
- **Compare before and after a deploy.** `query_regress_mark(label)` takes a snapshot now and records
  it under the label; `query_regress_since(label, factor)` and `query_regress_since_text()` compare the
  latest snapshot with it (the latest mark when no label is given). `query_regress_marks()` lists the
  marks; `query_regress_unmark(label)` drops one. A mark holds no snapshot back from pruning, and
  `query_regress_since()` says when its snapshot is gone. New table `query_regress_mark` (label, time,
  snapshot time; no host, path or user). `query_regress_since()` runs `query_regress()` with the
  mark's snapshot as the baseline, so it needs `EXECUTE` on both and `SELECT` on
  `query_regress_mark` (INSTALL.md lists the grants for every new function); existing grants are
  unchanged.
- **CI:** the release-tag check in `ci/repo-hooks.sh` failed on every `v*` tag run, because the tag
  run checks out one commit without `main` or the earlier tags (and on the 14 and 18 runners runs as
  another user than the checkout's owner). It now verifies the tag in a private scratch clone that
  fetches `main` and the release tags; the checkout is not written.

## 0.2.0 - 2026-12-29

A security fix for every installation of 0.1.0, and a second ranking by temporary-file growth.

- **Security fix.** In 0.1.0 every function ran with the extension's schema ahead of `pg_catalog` in
  its `search_path`. A role able to create objects in that schema (on PostgreSQL 14, any role, when
  the extension is in `public`) could have its own functions run with the rights of whoever called
  the extension, including a superuser. Every function now pins `search_path = pg_catalog, pg_temp`,
  names the extension's own tables and functions with their schema, and reaches
  `pg_stat_statements` through the schema `pg_extension` records for it. `ALTER EXTENSION
  pg_query_regress UPDATE` replaces all functions and keeps existing grants. Until updated, keep
  untrusted roles from creating objects in the extension's schema. New test
  `test/17_search_path.sql` and recorded defect `extension-schema-before-catalog`.
- The readers now read `pg_stat_statements` once per call instead of three times.
- Temporary-file ranking: `query_regress_spill(window, factor)` ranks statements by the temporary
  blocks they wrote beyond their baseline rate (`temp_blks_written` in the window minus the baseline
  blocks per call times the window's calls), so a statement that began spilling to disk ranks above
  one that only ran more often. Each row gives the kind (`began spilling`, `spills more per call` at
  `factor` times the baseline rate, `spill rose below the factor`, `no spill growth`,
  `no temporary files`), the baseline and window blocks per call, added blocks and bytes, and a
  `work_mem` hint marked as not proof. `query_regress_spill_text(window, factor)` renders it. Same
  snapshots, prerequisites, certainty rules and clean-row conditions as `query_regress()`; the clean
  row reads `no temporary-file growth found`. Both functions are revoked from `PUBLIC`.
- No table, column or sampler change: an existing 0.1.0 history is read as it is.
  `ALTER EXTENSION pg_query_regress UPDATE` adds the two functions.
- Upgrade check: `scripts/check-upgrade.sh` proves 0.1.0 + `ALTER EXTENSION UPDATE` and a fresh 0.2.0
  have identical members, definitions, ACLs and comments.
- `query_regress_spill_text()` names the queryid and the start of the query on each not-established
  statement line, so different statements no longer print identical lines.
- INSTALL and README: how to upgrade from 0.1.0 (`ALTER EXTENSION ... UPDATE` and the two `GRANT
  EXECUTE` lines for an existing monitoring role), and a note on the readers' cost.
- New recorded defect `spill-ranked-by-volume`; the existing defects now patch the 0.2.0 script.

## 0.1.0 - 2026-12-27

The first public release.


- Close-out follow-up, 2026-12-15: `query_regress(window, factor)` and `query_regress_text(window, factor)` now take the current mean, rows per call and I/O per call from the baseline-to-current window only; the baseline mean is the history up to the baseline snapshot. A statement regressed when its window mean per call is at least `factor` times its baseline mean (default 2). The clean row no longer depends on added total time: it reports the factor, how many statements were compared and how many could not be judged. The alert senders apply the same window means; their added-time threshold and twice-mean condition are unchanged. The sampler's own `query_regress_sample()` statements are excluded from findings and from the clean verdict.

- Close-out, 2026-12-14: a clean comparison now returns one explicit `no regression found` row naming
  the readers, window and number of statements compared. The row is suppressed by missing history,
  a reset, hidden rows, zero calls, a standby, a short window or any real regression; those stay
  `not established` or `derived` with their reason. PostgreSQL 19.0 was run locally and the CI matrix now uses 19.0.
- Close-out, 2026-12-14: `query_regress_prune()` rejects a NULL or negative interval with
  `invalid_parameter_value`, so the destructive edge cannot delete current history. A regression
  proves the 36-day row is removed by the 35-day default while the 34-day and current rows survive.
- Close-out, 2026-12-14: both alert senders set `sampled_at` to `statement_timestamp()`, the NOTIFY
  time required by the family contract, not the stored snapshot time.
- Close-out, 2026-12-14: `query_regress_sample()` is documented and enforced as primary-only. A
  standby or a read-only transaction is refused with `object_not_in_prerequisite_state` instead of
  a raw read-only INSERT error. The readers still return not established.
- Close-out, 2026-12-14: the PostgreSQL 14 floor check is automated.
- Close-out, 2026-12-14: `SECURITY.md` and `CODE_OF_CONDUCT.md` ship, the PGXN maintainer line is
  the approved public identity, and the README, changelog and design now state the decided status
  instead of leaving the build decision open.

- Diagnose: `query_regress(window)` ranks statements by added execution and planning time, with the
  kind, certainty, plan-change hint and unknowns. `query_regress_text(window)` renders the same rows.
- The readers compare the snapshot and history tables. They return not established when there are
  fewer than two snapshots.
- WAL is counted with shared and temporary blocks in the I/O ratio and the I/O hint.
- A short history reports its rows with the shorter-than-requested caveat and a certainty below
  derived. History rows with queryid NULL or 0 are counted in one not-established row and never ranked.
- Installed but not preloaded pg_stat_statements returns one not-established row instead of the view's
  error. The unattributed message names utility statements as well as role-hidden statements.
- The stage 1 install and uninstall script pair, planned grants matrix, no-`PUBLIC` grant test, lint,
  PGXN metadata and the positive contract check remain.
- Act: `query_regress_command(queryid, toplevel)` prints one `EXPLAIN (VERBOSE, SETTINGS, FORMAT JSON)` command with its planning cost and risk. It never runs the command and never reads a plan.
- Review stage 4a: query_regress_sample(), the snapshot and history tables, query_regress_find(), query_regress_prune() and query_regress_history_size(). The sample sums counters across users and stores no userid or query text. The tables are revoked from PUBLIC.
- Detect: `query_regress_notify(interval)` sends the family `alerting` event on onset and escalation and `query_regress_notify_resolved()` sends `cleared`; `query_regress_alert` stores the current incident state. No query text is sent.

Security contact: security@slonik.vip.

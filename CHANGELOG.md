# pg_query_regress changes

Security reports go to security@slonik.vip.

## 0.1.0 - unreleased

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

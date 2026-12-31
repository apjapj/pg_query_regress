# pg_query_regress alert contract registration

`pg_query_regress` is a member of the pg_incident_watch family and sends on the `query_regress`
channel under the family `ALERTS.md` contract. This page records this tool's registration in the
same terms as the umbrella file, so a listener and a release check can read it here.

## Required identity

| field | value |
|---|---|
| `tool` | `pg_query_regress` |
| `channel` | `query_regress` |
| `event` | `alerting` at onset and escalation, `cleared` once when the condition is gone |

## Subject

`subject` is `queryid <id>`, with ` (toplevel false)` appended when `toplevel` is false. It is stable
for the life of one statement's incident and different for two statements, because the identity is
`(queryid, toplevel)`.

## Payload

The `alerting` payload carries the required keys `tool`, `channel`, `event`, `subject`,
`sampled_at`, plus `level`, `previous_level`, `queryid`, `toplevel`, `added_total_ms`,
`baseline_mean_ms`, `current_mean_ms`, `calls` and `hint`.

`sampled_at` is the `NOTIFY` time (`statement_timestamp()`), not the stored current snapshot time.
`level` is 1 at onset and increments by one on an escalation; `previous_level` is null at onset and
the previous level on an escalation. The `cleared` payload carries the last level reached and the
last stored values. Neither event carries query text, a userid, a connection string or any other
credential.

## Alert rule

A statement alerts when its added total time is at least `min_added` (default 10 seconds) and its
current window mean execution time per call is at least twice its baseline mean, in a comparison
whose certainty is derived. The baseline mean is the history up to the baseline snapshot; the
current mean is the baseline-to-current window only. Escalation is the same `alerting` event when added total time has at least
doubled since the last notification. An unknown current result keeps an existing alert open; it
never clears it.

## Relationship to the umbrella file

The umbrella `pg_incident_watch/ALERTS.md` is the authority for the family. At the 2026-12-14
close-out it did not yet list this tool. Adding that line is a change in the family repository, not
in this one, and it remains a separate release decision. This page
must not disagree with the umbrella file once the umbrella file is updated.

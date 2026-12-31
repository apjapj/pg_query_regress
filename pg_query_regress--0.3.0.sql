-- pg_query_regress 0.3.0: Diagnose (time and temporary-file rankings, since a deploy mark), Act, Review and alert.
--
-- Every function runs with search_path = pg_catalog, pg_temp. The extension's own tables and
-- functions are named with @extschema@, and pg_stat_statements is reached through the schema that
-- pg_extension records for it, so nothing is looked up in a schema other roles may write to.
--
-- The Diagnose readers compare the two snapshots selected by the window. Stage 4 adds the
-- query_regress_snapshot and query_regress_history tables and query_regress_sample(); the sampler
-- writes the history and the alert senders write the alert state. The positive contract check and
-- test/06_alert.sql enforce the tables, channel and events.
--
-- The stage 4 history shape this stage reads is:
--   query_regress_snapshot(sampled_at timestamptz, stats_reset timestamptz, dealloc bigint)
--   query_regress_history(sampled_at timestamptz, dbid oid, queryid bigint, toplevel boolean,
--                         calls bigint, rows bigint, total_exec_time double precision,
--                         total_plan_time double precision, shared_blks_hit bigint,
--                         shared_blks_read bigint, shared_blks_dirtied bigint,
--                         shared_blks_written bigint, temp_blks_read bigint,
--                         temp_blks_written bigint, wal_records bigint, wal_fpi bigint,
--                         wal_bytes numeric, stats_since timestamptz)
-- The test fixture creates the same shape in a transaction. The readers return not established when
-- the tables are absent, rather than pretending there is a comparison.

DO $floor$
BEGIN
  IF current_setting('server_version_num')::int < 140000 THEN
    RAISE EXCEPTION 'pg_query_regress needs PostgreSQL 14 or later; this is %', current_setting('server_version');
  END IF;
END
$floor$;

CREATE FUNCTION @extschema@.query_regress(
  p_window interval DEFAULT '1 day',
  p_factor double precision DEFAULT 2
)
RETURNS TABLE (
  rank                  int,
  dbid                  oid,
  queryid               bigint,
  toplevel              boolean,
  query                 text,
  baseline_at           timestamptz,
  current_at            timestamptz,
  requested_window      interval,
  observed_interval     interval,
  shorter_than_window   boolean,
  added_total_ms        double precision,
  added_exec_ms         double precision,
  added_plan_ms         double precision,
  added_calls           bigint,
  added_rows            bigint,
  added_shared_blks     bigint,
  added_temp_blks       bigint,
  added_wal_bytes       numeric,
  baseline_mean_ms      double precision,
  current_mean_ms       double precision,
  per_call_ratio        double precision,
  kind                  text,
  certainty             text,
  hint                  text,
  unknowns              text[],
  unattributed_rows     bigint
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_pgss_schema     name := (SELECT n.nspname FROM pg_catalog.pg_extension e
                              JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
                             WHERE e.extname = 'pg_stat_statements');
  v_pgss            jsonb;
  v_dbid            oid;
  v_count           bigint;
  v_baseline_at     timestamptz;
  v_current_at      timestamptz;
  v_baseline_reset  timestamptz;
  v_current_reset   timestamptz;
  v_baseline_dealloc bigint;
  v_current_dealloc bigint;
  v_short           boolean := false;
  v_reset           boolean := false;
  v_dealloc_rose    boolean := false;
  v_unattributed    bigint := 0;
  v_unattributed_null bigint := 0;
  v_history_unattributed bigint := 0;
  v_pgss_ready      boolean := false;
  v_track           text;
BEGIN
  v_dbid := (SELECT oid FROM pg_catalog.pg_database
              WHERE datname = pg_catalog.current_database());

  IF p_window IS NULL OR p_window <= interval '0' THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      NULL::timestamptz, NULL::timestamptz, p_window, NULL::interval, false,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY['the window must be greater than zero']::text[], NULL::bigint;
    RETURN;
  END IF;

  IF p_factor IS NULL OR p_factor <= 0 THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      NULL::timestamptz, NULL::timestamptz, p_window, NULL::interval, false,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY['the factor must be greater than zero']::text[], NULL::bigint;
    RETURN;
  END IF;

  IF to_regclass('@extschema@.query_regress_snapshot') IS NULL
     OR to_regclass('@extschema@.query_regress_history') IS NULL THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      NULL::timestamptz, NULL::timestamptz, p_window, NULL::interval, false,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY['the snapshot and history tables are not present; the Review stage creates them, so no comparison is possible']::text[],
      NULL::bigint;
    RETURN;
  END IF;

  IF v_pgss_schema IS NULL THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      NULL::timestamptz, NULL::timestamptz, p_window, NULL::interval, false,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY['pg_stat_statements is not installed; install and preload it, which this extension cannot do']::text[],
      NULL::bigint;
    RETURN;
  END IF;

  BEGIN
    EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_stat_statements LIMIT 1', v_pgss_schema);
    v_pgss_ready := true;
  EXCEPTION WHEN OTHERS THEN
    v_pgss_ready := false;
  END;

  IF NOT v_pgss_ready THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      NULL::timestamptz, NULL::timestamptz, p_window, NULL::interval, false,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY['pg_stat_statements is installed but not preloaded or not readable; preload it, which this extension cannot do']::text[],
      NULL::bigint;
    RETURN;
  END IF;

  v_track := current_setting('pg_stat_statements.track', true);
  IF v_track = 'none' THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      NULL::timestamptz, NULL::timestamptz, p_window, NULL::interval, false,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY['pg_stat_statements.track = none; no statement counters are being sampled']::text[],
      NULL::bigint;
    RETURN;
  END IF;

  IF pg_is_in_recovery() THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      NULL::timestamptz, NULL::timestamptz, p_window, NULL::interval, false,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY['this server is in recovery; a standby cannot establish a primary comparison']::text[],
      NULL::bigint;
    RETURN;
  END IF;

  SELECT count(*) INTO v_count FROM @extschema@.query_regress_snapshot;
  IF v_count < 2 THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      NULL::timestamptz, NULL::timestamptz, p_window, NULL::interval, false,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY['fewer than two snapshots are present; the sample history does not cover the question']::text[],
      NULL::bigint;
    RETURN;
  END IF;

  SELECT s.sampled_at, s.stats_reset, s.dealloc
    INTO v_current_at, v_current_reset, v_current_dealloc
    FROM @extschema@.query_regress_snapshot s
   ORDER BY s.sampled_at DESC
   LIMIT 1;

  SELECT s.sampled_at, s.stats_reset, s.dealloc
    INTO v_baseline_at, v_baseline_reset, v_baseline_dealloc
    FROM @extschema@.query_regress_snapshot s
   WHERE s.sampled_at <= now() - p_window
   ORDER BY s.sampled_at DESC
   LIMIT 1;

  IF v_baseline_at IS NULL THEN
    v_short := true;
    SELECT s.sampled_at, s.stats_reset, s.dealloc
      INTO v_baseline_at, v_baseline_reset, v_baseline_dealloc
      FROM @extschema@.query_regress_snapshot s
     ORDER BY s.sampled_at ASC
     LIMIT 1;
  END IF;

  IF v_baseline_at IS NULL OR v_current_at IS NULL OR v_current_at <= v_baseline_at THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      v_baseline_at, v_current_at, p_window, v_current_at - v_baseline_at, v_short,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY['the snapshots do not span a positive interval; no comparison is possible']::text[],
      NULL::bigint;
    RETURN;
  END IF;

  -- One read of pg_stat_statements, through the schema pg_extension names for it.
  EXECUTE pg_catalog.format(
    $q$SELECT coalesce(jsonb_agg(jsonb_build_object('dbid', s.dbid, 'queryid', s.queryid,
                                                   'toplevel', s.toplevel, 'query', s.query)),
                       '[]'::jsonb)
         FROM %I.pg_stat_statements s
        WHERE s.dbid = $1$q$, v_pgss_schema)
    INTO v_pgss USING v_dbid;

  v_reset := v_current_reset IS DISTINCT FROM v_baseline_reset;
  v_dealloc_rose := coalesce(v_current_dealloc, 0) > coalesce(v_baseline_dealloc, 0);
  v_unattributed := (
    SELECT count(*)::bigint
      FROM jsonb_to_recordset(v_pgss) AS s(dbid oid, queryid bigint, toplevel boolean, query text)
     WHERE s.dbid = v_dbid
       AND (s.queryid IS NULL OR s.queryid = 0)
  );
  v_unattributed_null := (
    SELECT count(*)::bigint
      FROM jsonb_to_recordset(v_pgss) AS s(dbid oid, queryid bigint, toplevel boolean, query text)
     WHERE s.dbid = v_dbid
       AND s.queryid IS NULL
  );
  v_history_unattributed := (
    SELECT count(*)::bigint
      FROM @extschema@.query_regress_history h
     WHERE h.dbid = v_dbid
       AND h.sampled_at IN (v_baseline_at, v_current_at)
       AND (h.queryid IS NULL OR h.queryid = 0)
  );

  RETURN QUERY
  WITH sampler AS (
    SELECT DISTINCT s.queryid
      FROM jsonb_to_recordset(v_pgss) AS s(dbid oid, queryid bigint, toplevel boolean, query text)
     WHERE s.dbid = v_dbid
       AND s.queryid IS NOT NULL
       AND s.queryid <> 0
       AND s.query ILIKE '%query_regress_sample%'
  ),
  baseline AS (
    SELECT h.dbid, h.queryid, h.toplevel,
           sum(h.calls)::bigint AS calls,
           sum(h.rows)::bigint AS rows,
           sum(h.total_exec_time) AS exec_ms,
           sum(h.total_plan_time) AS plan_ms,
           sum(h.shared_blks_hit + h.shared_blks_read + h.shared_blks_dirtied
               + h.shared_blks_written)::bigint AS shared_blks,
           sum(h.temp_blks_read + h.temp_blks_written)::bigint AS temp_blks,
           sum(h.wal_bytes) AS wal_bytes,
           max(h.stats_since) AS stats_since
      FROM @extschema@.query_regress_history h
     WHERE h.sampled_at = v_baseline_at
       AND h.dbid = v_dbid
       AND h.queryid IS NOT NULL
       AND h.queryid <> 0
       AND h.queryid NOT IN (SELECT x.queryid FROM sampler x)
     GROUP BY h.dbid, h.queryid, h.toplevel
  ),
  current AS (
    SELECT h.dbid, h.queryid, h.toplevel,
           sum(h.calls)::bigint AS calls,
           sum(h.rows)::bigint AS rows,
           sum(h.total_exec_time) AS exec_ms,
           sum(h.total_plan_time) AS plan_ms,
           sum(h.shared_blks_hit + h.shared_blks_read + h.shared_blks_dirtied
               + h.shared_blks_written)::bigint AS shared_blks,
           sum(h.temp_blks_read + h.temp_blks_written)::bigint AS temp_blks,
           sum(h.wal_bytes) AS wal_bytes,
           max(h.stats_since) AS stats_since
      FROM @extschema@.query_regress_history h
     WHERE h.sampled_at = v_current_at
       AND h.dbid = v_dbid
       AND h.queryid IS NOT NULL
       AND h.queryid <> 0
       AND h.queryid NOT IN (SELECT x.queryid FROM sampler x)
     GROUP BY h.dbid, h.queryid, h.toplevel
  ),
  live AS (
    SELECT s.queryid, s.toplevel, max(s.query) AS query
      FROM jsonb_to_recordset(v_pgss) AS s(dbid oid, queryid bigint, toplevel boolean, query text)
     WHERE s.dbid = v_dbid
       AND s.queryid IS NOT NULL
       AND s.queryid <> 0
       AND NOT EXISTS (SELECT 1 FROM sampler x WHERE x.queryid = s.queryid)
     GROUP BY s.queryid, s.toplevel
  ),
  paired AS (
    SELECT coalesce(b.dbid, c.dbid) AS dbid,
           coalesce(b.queryid, c.queryid) AS queryid,
           coalesce(b.toplevel, c.toplevel) AS toplevel,
           b.calls AS b_calls, b.rows AS b_rows, b.exec_ms AS b_exec_ms,
           b.plan_ms AS b_plan_ms, b.shared_blks AS b_shared_blks,
           b.temp_blks AS b_temp_blks, b.wal_bytes AS b_wal_bytes,
           b.stats_since AS b_stats_since,
           c.calls AS c_calls, c.rows AS c_rows, c.exec_ms AS c_exec_ms,
           c.plan_ms AS c_plan_ms, c.shared_blks AS c_shared_blks,
           c.temp_blks AS c_temp_blks, c.wal_bytes AS c_wal_bytes,
           c.stats_since AS c_stats_since
      FROM baseline b
      FULL JOIN current c USING (dbid, queryid, toplevel)
  ),
  calc AS (
    SELECT p.*, l.query,
           CASE WHEN p.b_calls IS NULL OR p.c_calls IS NULL THEN NULL::double precision
                ELSE (p.c_exec_ms + p.c_plan_ms) - (p.b_exec_ms + p.b_plan_ms)
           END AS added_total_ms,
           CASE WHEN p.b_calls IS NULL OR p.c_calls IS NULL THEN NULL::double precision
                ELSE p.c_exec_ms - p.b_exec_ms
           END AS added_exec_ms,
           CASE WHEN p.b_calls IS NULL OR p.c_calls IS NULL THEN NULL::double precision
                ELSE p.c_plan_ms - p.b_plan_ms
           END AS added_plan_ms,
           p.c_calls - p.b_calls AS added_calls,
           p.c_rows - p.b_rows AS added_rows,
           p.c_shared_blks - p.b_shared_blks AS added_shared_blks,
           p.c_temp_blks - p.b_temp_blks AS added_temp_blks,
           p.c_wal_bytes - p.b_wal_bytes AS added_wal_bytes,
           -- The baseline mean is the history up to the baseline snapshot. The current mean,
           -- rows per call and I/O per call are the baseline-to-current window only: a difference
           -- of counters divided by the difference of calls.
           CASE WHEN p.b_calls > 0 THEN p.b_exec_ms / p.b_calls END AS baseline_mean_ms,
           CASE WHEN p.b_calls IS NOT NULL AND p.c_calls > p.b_calls
                     AND p.c_exec_ms >= p.b_exec_ms
                THEN (p.c_exec_ms - p.b_exec_ms) / (p.c_calls - p.b_calls)
           END AS current_mean_ms,
           CASE WHEN p.b_calls > 0
                THEN p.b_rows::double precision / p.b_calls
           END AS baseline_rows_per_call,
           CASE WHEN p.b_calls IS NOT NULL AND p.c_calls > p.b_calls
                     AND p.c_rows >= p.b_rows
                THEN (p.c_rows - p.b_rows)::double precision / (p.c_calls - p.b_calls)
           END AS current_rows_per_call,
           CASE WHEN p.b_calls > 0
                THEN (p.b_shared_blks + p.b_temp_blks + p.b_wal_bytes / 8192.0) / p.b_calls
           END AS baseline_io_per_call,
           CASE WHEN p.b_calls IS NOT NULL AND p.c_calls > p.b_calls
                     AND (p.c_shared_blks + p.c_temp_blks + p.c_wal_bytes / 8192.0)
                         >= (p.b_shared_blks + p.b_temp_blks + p.b_wal_bytes / 8192.0)
                THEN ((p.c_shared_blks + p.c_temp_blks + p.c_wal_bytes / 8192.0)
                      - (p.b_shared_blks + p.b_temp_blks + p.b_wal_bytes / 8192.0))
                     / (p.c_calls - p.b_calls)
           END AS current_io_per_call,
           (p.b_calls IS NOT NULL AND p.c_calls IS NOT NULL AND (
              p.c_calls < p.b_calls OR p.c_rows < p.b_rows
              OR p.c_exec_ms < p.b_exec_ms OR p.c_plan_ms < p.b_plan_ms
              OR p.c_shared_blks < p.b_shared_blks
              OR p.c_temp_blks < p.b_temp_blks
              OR p.c_wal_bytes < p.b_wal_bytes
           )) AS counter_down
      FROM paired p
      LEFT JOIN live l ON l.queryid = p.queryid AND l.toplevel = p.toplevel
  ),
  judged AS (
    SELECT c.*,
           CASE WHEN c.baseline_mean_ms IS NOT NULL AND c.baseline_mean_ms > 0
                     AND c.current_mean_ms IS NOT NULL
                THEN c.current_mean_ms / c.baseline_mean_ms
           END AS per_call_ratio,
           CASE WHEN c.baseline_rows_per_call IS NOT NULL AND c.baseline_rows_per_call > 0
                     AND c.current_rows_per_call IS NOT NULL
                THEN c.current_rows_per_call / c.baseline_rows_per_call
           END AS rows_ratio,
           CASE WHEN c.baseline_io_per_call IS NOT NULL AND c.baseline_io_per_call > 0
                     AND c.current_io_per_call IS NOT NULL
                THEN c.current_io_per_call / c.baseline_io_per_call
           END AS io_ratio,
           CASE WHEN c.baseline_mean_ms IS NOT NULL AND c.baseline_mean_ms > 0
                     AND c.current_mean_ms IS NOT NULL
                THEN c.current_mean_ms >= p_factor * c.baseline_mean_ms
           END AS regressed
      FROM calc c
  ),
  classified AS (
    SELECT c.*,
           CASE
             WHEN c.b_calls IS NULL OR c.c_calls IS NULL THEN NULL
             -- 0.3.0: no calls in the window means nothing ran; there is nothing to label.
             WHEN c.c_calls = c.b_calls THEN NULL
             WHEN c.regressed THEN 'slower per call'
             WHEN c.b_calls > 0
                  AND (c.c_calls - c.b_calls)::double precision >= 1.2 * c.b_calls
                  AND c.per_call_ratio IS NOT NULL AND c.per_call_ratio <= 1.2
               THEN 'more calls'
             WHEN c.rows_ratio >= 1.2
               THEN 'more rows'
             WHEN (c.c_plan_ms - c.b_plan_ms) > (c.c_exec_ms - c.b_exec_ms)
                  AND (c.c_plan_ms - c.b_plan_ms) > 0
               THEN 'more planning'
             WHEN c.io_ratio >= 1.2
               THEN 'more I/O'
             ELSE 'mixed'
           END AS kind,
           CASE
             WHEN c.b_calls IS NULL OR c.c_calls IS NULL THEN NULL
             WHEN c.c_calls = c.b_calls THEN NULL
             WHEN c.regressed AND (c.rows_ratio IS NULL OR c.rows_ratio <= 1.2)
               THEN 'mean execution time rose while rows per call stayed flat; the plan or data may have changed'
             WHEN c.added_total_ms > 0
                  AND (c.c_plan_ms - c.b_plan_ms) >= 0.5 * c.added_total_ms
               THEN 'planning time now dominates; the plan or settings may have changed'
             WHEN c.io_ratio >= 1.2
               THEN 'shared reads, temporary blocks or WAL per call rose; the plan or data may have changed'
           END AS hint
      FROM judged c
  ),
  final AS (
    SELECT c.*,
           CASE
             WHEN c.b_calls IS NULL OR c.c_calls IS NULL THEN 'not established'
             WHEN v_short THEN 'not established'
             WHEN v_reset THEN 'not established'
             WHEN c.c_stats_since IS NOT NULL AND c.c_stats_since > v_baseline_at
               THEN 'not established'
             WHEN c.counter_down THEN 'not established'
             WHEN c.baseline_mean_ms IS NULL OR c.current_mean_ms IS NULL THEN 'not established'
             ELSE 'derived'
           END AS certainty,
           array_remove(ARRAY[
             CASE WHEN v_short THEN
               'the comparison is shorter than requested; the real interval is shown'
             END,
             CASE WHEN c.b_calls IS NULL THEN
               'the statement is absent at baseline; it may be new, not a regression'
             END,
             CASE WHEN c.c_calls IS NULL THEN
               'the statement is absent at current; it may be removed'
             END,
             CASE WHEN v_reset THEN
               'pg_stat_statements was reset between the snapshots; the counters are not comparable'
             END,
             CASE WHEN c.c_stats_since IS NOT NULL AND c.c_stats_since > v_baseline_at THEN
               'the current counters started after the baseline; they are not comparable'
             END,
             CASE WHEN v_dealloc_rose AND (c.b_calls IS NULL OR c.c_calls IS NULL) THEN
               'pg_stat_statements deallocated entries; the statement may be new, evicted or both'
             END,
             CASE WHEN c.query IS NULL THEN
               'the current query text is not visible; grant pg_read_all_stats if another role owns it'
             END,
             CASE WHEN c.counter_down THEN
               'a stored counter went backwards; the comparison is not established'
             END,
             CASE WHEN c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                       AND (c.baseline_mean_ms IS NULL OR c.current_mean_ms IS NULL) THEN
               'the baseline has no calls or the current window has no calls; the window means are not established'
             END,
             CASE WHEN c.hint IS NOT NULL THEN
               'the plan, parameter values and statistics are not in the snapshot; the hint is not proof'
             END,
             CASE WHEN v_track = 'top' THEN
               'pg_stat_statements.track = top; nested statements are not counted'
             END
           ], NULL)::text[] AS unknowns
      FROM classified c
  ),
  verdict AS (
    SELECT
      count(*) FILTER (WHERE c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL) AS compared,
      count(*) FILTER (WHERE c.b_calls IS NULL OR c.c_calls IS NULL) AS unpaired,
      count(*) FILTER (WHERE c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                         AND (c.b_calls = 0 OR c.c_calls = 0)) AS zero_calls,
      count(*) FILTER (WHERE c.certainty = 'not established'
                         AND c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                         AND c.regressed IS NOT NULL) AS blocked,
      coalesce(bool_or(c.counter_down), false) AS any_down,
      coalesce(bool_or(c.c_stats_since IS NOT NULL AND c.c_stats_since > v_baseline_at), false) AS any_stats_since,
      count(*) FILTER (WHERE c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                         AND c.regressed IS NOT NULL) AS judged,
      count(*) FILTER (WHERE c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                         AND c.regressed IS NULL) AS paired_unjudged,
      coalesce(bool_or(c.regressed), false) AS any_regressed
      FROM final c
  ),
  ranked AS (
    SELECT
      (CASE WHEN (c.certainty = 'derived'
                  OR (v_short AND c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL))
                  AND c.added_total_ms > 0
            THEN row_number() OVER (
                   ORDER BY (c.certainty = 'derived') DESC,
                            c.added_total_ms DESC NULLS LAST,
                            c.queryid, c.toplevel)
       END)::int AS rank,
      c.dbid, c.queryid, c.toplevel, c.query,
      v_baseline_at AS baseline_at, v_current_at AS current_at,
      p_window AS requested_window,
      v_current_at - v_baseline_at AS observed_interval,
      v_short AS shorter_than_window,
      c.added_total_ms, c.added_exec_ms, c.added_plan_ms,
      c.added_calls, c.added_rows, c.added_shared_blks,
      c.added_temp_blks, c.added_wal_bytes,
      c.baseline_mean_ms, c.current_mean_ms, c.per_call_ratio,
      c.kind, c.certainty, c.hint, c.unknowns,
      NULL::bigint AS unattributed_rows
    FROM final c
  )
  SELECT * FROM ranked
  UNION ALL
  SELECT
    NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
    v_baseline_at, v_current_at, p_window,
    v_current_at - v_baseline_at, v_short,
    NULL::double precision, NULL::double precision, NULL::double precision,
    NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
    NULL::double precision, NULL::double precision, NULL::double precision,
    NULL::text, 'not established'::text, NULL::text,
    ARRAY[format('%s history rows have queryid NULL or 0; utility statements and rows hidden from the caller cannot be identified or ranked. They are not ranked here.', v_history_unattributed)]::text[],
    v_history_unattributed
  WHERE v_history_unattributed > 0
  UNION ALL
  SELECT
    NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
    v_baseline_at, v_current_at, p_window,
    v_current_at - v_baseline_at, v_short,
    NULL::double precision, NULL::double precision, NULL::double precision,
    NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
    NULL::double precision, NULL::double precision, NULL::double precision,
    NULL::text, 'not established'::text, NULL::text,
    ARRAY[format('%s current pg_stat_statements rows have no usable queryid; utility statements and rows hidden by role privileges cannot be identified or ranked. Grant pg_read_all_stats only if another role owns statements in the missing set.', v_unattributed)]::text[],
    v_unattributed
  WHERE v_unattributed > 0
  UNION ALL
  SELECT
    NULL::int, v_dbid, NULL::bigint, NULL::boolean,
    format('no regression found: query_regress and query_regress_text compared %s statement(s), %s could not be judged, at factor %s over a %s window (%s observed); no compared statement had a window mean per call at or above %s times its baseline mean',
           vd.judged, vd.unpaired + vd.paired_unjudged, p_factor, p_window, v_current_at - v_baseline_at, p_factor),
    v_baseline_at, v_current_at, p_window,
    v_current_at - v_baseline_at, v_short,
    NULL::double precision, NULL::double precision, NULL::double precision,
    NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
    NULL::double precision, NULL::double precision, NULL::double precision,
    'no regression'::text, 'measured'::text, NULL::text,
    ARRAY[]::text[], NULL::bigint
  FROM verdict vd
  WHERE NOT v_short
    AND NOT v_reset
    AND NOT v_dealloc_rose
    AND v_unattributed_null = 0
    AND v_history_unattributed = 0
    AND NOT pg_is_in_recovery()
    AND vd.judged > 0
    AND vd.zero_calls = 0
    AND vd.blocked = 0
    AND NOT vd.any_down
    AND NOT vd.any_stats_since
    AND NOT vd.any_regressed
  ORDER BY rank NULLS LAST, added_total_ms DESC NULLS LAST, queryid, toplevel;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress(interval, double precision) IS
  'Statements that added total execution and planning time between the selected snapshots, '
  'ranked by added total time. The baseline mean, rows per call and I/O per call are the history '
  'up to the baseline snapshot. The current mean, rows per call and I/O per call are the '
  'baseline-to-current window only: difference of counters divided by difference of calls. A '
  'statement regressed when the current per-call mean is at least the factor times the baseline '
  'mean. Read-only.';

CREATE FUNCTION @extschema@.query_regress_text(
  p_window interval DEFAULT '1 day',
  p_factor double precision DEFAULT 2
)
RETURNS SETOF text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
SELECT CASE
         WHEN q.kind = 'no regression' THEN q.query
         WHEN q.rank IS NULL THEN
           format('not established: %s', array_to_string(q.unknowns, ' '))
         ELSE
           format('%s. %s ms added (%s exec, %s plan): %s to %s ms per call (%sx), added calls %s and added rows %s; kind %s; %s; certainty %s; query %s%s',
                  q.rank,
                  round(q.added_total_ms::numeric, 3),
                  round(q.added_exec_ms::numeric, 3),
                  round(q.added_plan_ms::numeric, 3),
                  round(q.baseline_mean_ms::numeric, 3),
                  round(q.current_mean_ms::numeric, 3),
                  round(q.per_call_ratio::numeric, 2),
                  q.added_calls,
                  q.added_rows,
                  q.kind,
                  coalesce(q.hint, 'no plan-change hint'),
                  q.certainty,
                  left(regexp_replace(coalesce(q.query, '[query text not visible]'), '[[:space:]]+', ' ', 'g'), 120),
                  CASE WHEN q.shorter_than_window THEN ' (shorter than requested)' ELSE '' END)
       END
  FROM @extschema@.query_regress(p_window, p_factor) q
 ORDER BY q.rank NULLS LAST, q.added_total_ms DESC NULLS LAST, q.queryid, q.toplevel;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_text(interval, double precision) IS
  'The Diagnose rows as one short sentence per row. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.query_regress(interval, double precision) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_text(interval, double precision) FROM PUBLIC;

-- Act is stage 3. The command function prints one EXPLAIN statement; it never executes it and never
-- reads a plan. The row helper is the tested classification seam and is revoked from PUBLIC.

CREATE FUNCTION @extschema@.query_regress_command_row(
  p_queryid    bigint,
  p_toplevel   boolean,
  p_query      text,
  p_planning_ms double precision
)
RETURNS TABLE (
  queryid    bigint,
  toplevel   boolean,
  query      text,
  command    text,
  runnable   boolean,
  cost       text,
  risk       text,
  reason     text,
  certainty  text,
  unknowns   text[]
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_query   text;
  v_keyword text;
BEGIN
  IF p_queryid IS NULL OR p_queryid = 0 THEN
    RETURN QUERY SELECT p_queryid, p_toplevel, p_query, NULL::text, false,
      NULL::text, 'nothing is run'::text,
      'the queryid is NULL or 0; the identifier is not usable'::text,
      'not established'::text,
      ARRAY['the queryid is NULL or 0; the identifier is not usable']::text[];
    RETURN;
  END IF;

  IF p_toplevel IS NULL THEN
    RETURN QUERY SELECT p_queryid, p_toplevel, p_query, NULL::text, false,
      NULL::text, 'nothing is run'::text,
      'the toplevel flag is NULL; the identifier is not usable'::text,
      'not established'::text,
      ARRAY['the toplevel flag is NULL; the identifier is not usable']::text[];
    RETURN;
  END IF;

  IF p_query IS NULL OR btrim(p_query) = ''
     OR p_query LIKE '<insufficient privilege>%' THEN
    RETURN QUERY SELECT p_queryid, p_toplevel, NULL::text, NULL::text, false,
      NULL::text, 'nothing is run'::text,
      'the query text is not visible to the caller; grant pg_read_all_stats if another role owns it'::text,
      'not established'::text,
      ARRAY['the query text is not visible to the caller; grant pg_read_all_stats if another role owns it']::text[];
    RETURN;
  END IF;

  v_query := btrim(p_query);
  v_query := regexp_replace(v_query, ';[[:space:]]*$', '');

  IF v_query ~ ';' THEN
    RETURN QUERY SELECT p_queryid, p_toplevel, p_query, NULL::text, false,
      NULL::text, 'nothing is run'::text,
      'the query text contains more than one statement; not runnable'::text,
      'not established'::text,
      ARRAY['the query text contains more than one statement; not runnable']::text[];
    RETURN;
  END IF;

  IF v_query ~ '\$[0-9]+' THEN
    RETURN QUERY SELECT p_queryid, p_toplevel, p_query, NULL::text, false,
      NULL::text, 'nothing is run'::text,
      'the query text contains bind parameters; the command would need values and is not runnable'::text,
      'not established'::text,
      ARRAY['the query text contains bind parameters; the command would need values and is not runnable']::text[];
    RETURN;
  END IF;

  v_keyword := upper(substring(v_query from '^[[:space:]]*([[:alpha:]]+)'));
  IF v_keyword IS NULL
     OR v_keyword NOT IN ('SELECT', 'WITH', 'INSERT', 'UPDATE', 'DELETE', 'MERGE', 'VALUES', 'TABLE') THEN
    RETURN QUERY SELECT p_queryid, p_toplevel, p_query, NULL::text, false,
      NULL::text, 'nothing is run'::text,
      'the statement is a utility or unsupported statement; EXPLAIN would not be runnable'::text,
      'not established'::text,
      ARRAY['the statement is a utility or unsupported statement; EXPLAIN would not be runnable']::text[];
    RETURN;
  END IF;

  RETURN QUERY SELECT p_queryid, p_toplevel, p_query,
    format('EXPLAIN (VERBOSE, SETTINGS, FORMAT JSON) %s', v_query),
    true,
    CASE WHEN p_planning_ms IS NULL THEN
      'one planning pass plus the locks planning takes; no execution; planning time is not measured'
    ELSE
      format('one planning pass; about %s ms of measured planning time per plan plus the locks planning takes; no execution',
             round(p_planning_ms::numeric, 3))
    END,
    'a plan is not a fix: it shows what the planner would do, not why the counters changed; the statement is not executed',
    NULL::text,
    'derived'::text,
    ARRAY['the plan is not captured and the statement is not run']::text[];
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_command_row(bigint, boolean, text, double precision) IS
  'Internal: classify one statement text for query_regress_command(). Not for callers; revoked from PUBLIC.';

CREATE FUNCTION @extschema@.query_regress_command(
  p_queryid  bigint,
  p_toplevel boolean
)
RETURNS TABLE (
  queryid    bigint,
  toplevel   boolean,
  query      text,
  command    text,
  runnable   boolean,
  cost       text,
  risk       text,
  reason     text,
  certainty  text,
  unknowns   text[]
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_pgss_schema     name := (SELECT n.nspname FROM pg_catalog.pg_extension e
                              JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
                             WHERE e.extname = 'pg_stat_statements');
  v_query    text;
  v_plan_ms  double precision;
  v_count    bigint;
  v_ready    boolean := false;
BEGIN
  IF p_queryid IS NULL OR p_queryid = 0 THEN
    RETURN QUERY SELECT * FROM @extschema@.query_regress_command_row(p_queryid, p_toplevel, NULL, NULL);
    RETURN;
  END IF;

  IF v_pgss_schema IS NULL THEN
    RETURN QUERY SELECT p_queryid, p_toplevel, NULL::text, NULL::text, false,
      NULL::text, 'nothing is run'::text,
      'pg_stat_statements is not installed; install and preload it, which this extension cannot do'::text,
      'not established'::text,
      ARRAY['pg_stat_statements is not installed; install and preload it, which this extension cannot do']::text[];
    RETURN;
  END IF;

  BEGIN
    EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_stat_statements LIMIT 1', v_pgss_schema);
    v_ready := true;
  EXCEPTION WHEN OTHERS THEN
    v_ready := false;
  END;
  IF NOT v_ready THEN
    RETURN QUERY SELECT p_queryid, p_toplevel, NULL::text, NULL::text, false,
      NULL::text, 'nothing is run'::text,
      'pg_stat_statements is installed but not preloaded or not readable; preload it, which this extension cannot do'::text,
      'not established'::text,
      ARRAY['pg_stat_statements is installed but not preloaded or not readable; preload it, which this extension cannot do']::text[];
    RETURN;
  END IF;

  EXECUTE pg_catalog.format(
    $q$SELECT count(*)::bigint,
              max(s.query),
              sum(s.total_plan_time) / nullif(sum(s.plans), 0)
         FROM %I.pg_stat_statements s
        WHERE s.dbid = (SELECT oid FROM pg_catalog.pg_database
                         WHERE datname = pg_catalog.current_database())
          AND s.queryid = $1
          AND s.toplevel = $2$q$, v_pgss_schema)
    INTO v_count, v_query, v_plan_ms
    USING p_queryid, p_toplevel;

  IF v_count = 0 THEN
    RETURN QUERY SELECT p_queryid, p_toplevel, NULL::text, NULL::text, false,
      NULL::text, 'nothing is run'::text,
      'the statement is not in pg_stat_statements now; it may have been evicted or the caller cannot see it'::text,
      'not established'::text,
      ARRAY['the statement is not in pg_stat_statements now; it may have been evicted or the caller cannot see it']::text[];
    RETURN;
  END IF;

  RETURN QUERY SELECT * FROM @extschema@.query_regress_command_row(
    p_queryid, p_toplevel, v_query, v_plan_ms);
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_command(bigint, boolean) IS
  'The least destructive next statement for one statement identity: one EXPLAIN (VERBOSE, SETTINGS, '
  'FORMAT JSON) command, its planning cost and the risk that a plan is not a fix. It prints; it never '
  'runs the command or reads a plan. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_command_row(bigint, boolean, text, double precision) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_command(bigint, boolean) FROM PUBLIC;

-- Review is stage 4a: query_regress_sample() writes the snapshot and history tables. Stage 4b adds
-- the alert table, the channel and both events.

CREATE TABLE @extschema@.query_regress_snapshot (
  sampled_at  timestamptz PRIMARY KEY,
  stats_reset timestamptz,
  dealloc     bigint NOT NULL DEFAULT 0
);

COMMENT ON TABLE @extschema@.query_regress_snapshot IS
  'One row per query_regress_sample() call: the sample time and the pg_stat_statements reset/deallocation counters.';

CREATE TABLE @extschema@.query_regress_history (
  sampled_at         timestamptz NOT NULL REFERENCES @extschema@.query_regress_snapshot(sampled_at) ON DELETE CASCADE,
  dbid               oid NOT NULL,
  queryid            bigint,
  toplevel           boolean NOT NULL,
  calls              bigint NOT NULL,
  rows               bigint NOT NULL,
  total_exec_time    double precision NOT NULL,
  total_plan_time    double precision NOT NULL,
  shared_blks_hit    bigint NOT NULL,
  shared_blks_read   bigint NOT NULL,
  shared_blks_dirtied bigint NOT NULL,
  shared_blks_written bigint NOT NULL,
  temp_blks_read     bigint NOT NULL,
  temp_blks_written  bigint NOT NULL,
  wal_records        bigint NOT NULL,
  wal_fpi            bigint NOT NULL,
  wal_bytes          numeric NOT NULL DEFAULT 0,
  stats_since        timestamptz
);

COMMENT ON TABLE @extschema@.query_regress_history IS
  'One row per statement identity per sample, summed across users. It stores cumulative counters, '
  'never query text and never a userid. queryid may be NULL or 0; those rows are not ranked.';

CREATE UNIQUE INDEX query_regress_history_identity_idx
  ON @extschema@.query_regress_history (sampled_at, dbid, queryid, toplevel);
CREATE INDEX query_regress_history_sampled_at_idx
  ON @extschema@.query_regress_history (sampled_at);
CREATE INDEX query_regress_history_queryid_idx
  ON @extschema@.query_regress_history (queryid, toplevel, sampled_at DESC);

REVOKE ALL ON TABLE @extschema@.query_regress_snapshot FROM PUBLIC;
REVOKE ALL ON TABLE @extschema@.query_regress_history FROM PUBLIC;

SELECT pg_catalog.pg_extension_config_dump('@extschema@.query_regress_snapshot', '');
SELECT pg_catalog.pg_extension_config_dump('@extschema@.query_regress_history', '');

CREATE FUNCTION @extschema@.query_regress_sample(
  p_sampled_at timestamptz DEFAULT NULL
)
RETURNS TABLE (
  sampled_at  timestamptz,
  statements  bigint,
  stats_reset timestamptz,
  dealloc     bigint,
  certainty   text,
  unknowns    text[]
)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_pgss_schema     name := (SELECT n.nspname FROM pg_catalog.pg_extension e
                              JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
                             WHERE e.extname = 'pg_stat_statements');
  v_at       timestamptz;
  v_reset    timestamptz;
  v_dealloc  bigint;
  v_count    bigint;
  v_ready    boolean := false;
  v_dbid     oid;
  v_track    text;
BEGIN
  v_at := coalesce(p_sampled_at, now());

  -- The sampler writes the two history tables, so it is primary-only. A standby is always in
  -- recovery and forces a read-only transaction; a caller can also deliberately start a read-only
  -- transaction on a primary. Refuse both with the documented prerequisite error rather than the
  -- raw read-only INSERT error from deep inside the second insert.
  IF pg_catalog.pg_is_in_recovery()
     OR coalesce(current_setting('transaction_read_only', true), 'off') = 'on' THEN
    RAISE EXCEPTION 'query_regress_sample: the sampler writes history and is primary-only; this server is in recovery or the transaction is read-only'
      USING ERRCODE = 'object_not_in_prerequisite_state';
  END IF;

  IF v_pgss_schema IS NULL THEN
    RAISE EXCEPTION 'query_regress_sample: pg_stat_statements is not installed; install and preload it, which this extension cannot do'
      USING ERRCODE = 'object_not_in_prerequisite_state';
  END IF;

  BEGIN
    EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_stat_statements LIMIT 1', v_pgss_schema);
    v_ready := true;
  EXCEPTION WHEN OTHERS THEN
    v_ready := false;
  END;
  IF NOT v_ready THEN
    RAISE EXCEPTION 'query_regress_sample: pg_stat_statements is installed but not preloaded or not readable; preload it, which this extension cannot do'
      USING ERRCODE = 'object_not_in_prerequisite_state';
  END IF;

  v_track := current_setting('pg_stat_statements.track', true);
  IF v_track = 'none' THEN
    RAISE EXCEPTION 'query_regress_sample: pg_stat_statements.track = none; nothing is being sampled'
      USING ERRCODE = 'object_not_in_prerequisite_state';
  END IF;

  IF EXISTS (SELECT 1 FROM @extschema@.query_regress_snapshot s WHERE s.sampled_at = v_at) THEN
    RAISE EXCEPTION 'query_regress_sample: a snapshot already exists at %', v_at
      USING ERRCODE = 'unique_violation';
  END IF;

  EXECUTE pg_catalog.format('SELECT i.stats_reset, i.dealloc FROM %I.pg_stat_statements_info i',
                            v_pgss_schema)
    INTO v_reset, v_dealloc;

  SELECT oid INTO v_dbid
    FROM pg_catalog.pg_database
   WHERE datname = pg_catalog.current_database();

  INSERT INTO @extschema@.query_regress_snapshot (sampled_at, stats_reset, dealloc)
  VALUES (v_at, v_reset, coalesce(v_dealloc, 0));

  EXECUTE pg_catalog.format($q$
  INSERT INTO @extschema@.query_regress_history
  (sampled_at, dbid, queryid, toplevel, calls, rows,
   total_exec_time, total_plan_time, shared_blks_hit, shared_blks_read,
   shared_blks_dirtied, shared_blks_written, temp_blks_read, temp_blks_written,
   wal_records, wal_fpi, wal_bytes, stats_since)
  SELECT $1, $2, coalesce(s.queryid, 0), s.toplevel,
         sum(s.calls)::bigint,
         sum(s.rows)::bigint,
         sum(s.total_exec_time),
         sum(s.total_plan_time),
         sum(s.shared_blks_hit)::bigint,
         sum(s.shared_blks_read)::bigint,
         sum(s.shared_blks_dirtied)::bigint,
         sum(s.shared_blks_written)::bigint,
         sum(s.temp_blks_read)::bigint,
         sum(s.temp_blks_written)::bigint,
         sum(s.wal_records)::bigint,
         sum(s.wal_fpi)::bigint,
         sum(s.wal_bytes),
         max((to_jsonb(s) ->> 'stats_since')::timestamptz)
    FROM %I.pg_stat_statements s
   WHERE s.dbid = $2
   GROUP BY coalesce(s.queryid, 0), s.toplevel
  $q$, v_pgss_schema)
    USING v_at, v_dbid;
  GET DIAGNOSTICS v_count = ROW_COUNT;

  RETURN QUERY SELECT v_at, v_count, v_reset, coalesce(v_dealloc, 0),
    'measured'::text, '{}'::text[];
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_sample(timestamptz) IS
  'Take one snapshot: one header row and one cumulative-counter row per statement identity, summed '
  'across users, with no userid and no query text. The sampler writes history and is primary-only; '
  'a standby or a read-only transaction is refused with object_not_in_prerequisite_state. Read-only '
  'callers use find, size and prune.';

CREATE FUNCTION @extschema@.query_regress_find(
  p_queryid bigint
)
RETURNS TABLE (
  sampled_at       timestamptz,
  dbid             oid,
  queryid          bigint,
  toplevel         boolean,
  calls            bigint,
  rows             bigint,
  total_exec_time  double precision,
  total_plan_time  double precision,
  shared_blks_hit  bigint,
  shared_blks_read bigint,
  shared_blks_dirtied bigint,
  shared_blks_written bigint,
  temp_blks_read   bigint,
  temp_blks_written bigint,
  wal_records      bigint,
  wal_fpi          bigint,
  wal_bytes        numeric,
  stats_since      timestamptz
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
SELECT h.sampled_at, h.dbid, h.queryid, h.toplevel,
       h.calls, h.rows, h.total_exec_time, h.total_plan_time,
       h.shared_blks_hit, h.shared_blks_read, h.shared_blks_dirtied,
       h.shared_blks_written, h.temp_blks_read, h.temp_blks_written,
       h.wal_records, h.wal_fpi, h.wal_bytes, h.stats_since
  FROM @extschema@.query_regress_history h
 WHERE h.queryid = p_queryid
 ORDER BY h.sampled_at, h.toplevel;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_find(bigint) IS
  'One statement identity timeline from the retained history. Read-only.';

CREATE FUNCTION @extschema@.query_regress_prune(
  p_older_than interval DEFAULT '35 days'
)
RETURNS TABLE (
  snapshots  bigint,
  history_rows bigint
)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_cutoff timestamptz;
  v_snapshots bigint;
  v_history_rows bigint;
BEGIN
  IF p_older_than IS NULL OR p_older_than < interval '0' THEN
    RAISE EXCEPTION 'query_regress_prune: older_than must be zero or greater'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_cutoff := now() - p_older_than;
  DELETE FROM @extschema@.query_regress_history
   WHERE sampled_at < v_cutoff;
  GET DIAGNOSTICS v_history_rows = ROW_COUNT;
  DELETE FROM @extschema@.query_regress_snapshot
   WHERE sampled_at < v_cutoff;
  GET DIAGNOSTICS v_snapshots = ROW_COUNT;
  RETURN QUERY SELECT v_snapshots, v_history_rows;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_prune(interval) IS
  'Delete snapshots and their history older than the given interval and return the rows removed. '
  'A NULL or negative interval is rejected; the 35-day default is the documented maximum.';

CREATE FUNCTION @extschema@.query_regress_history_size()
RETURNS TABLE (
  history_rows     bigint,
  snapshots        bigint,
  history_bytes    bigint,
  snapshot_bytes   bigint,
  total_bytes      bigint,
  oldest_sampled_at timestamptz,
  newest_sampled_at timestamptz,
  observed_interval interval
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH counts AS (
  SELECT count(*)::bigint AS history_rows,
         (SELECT count(*)::bigint FROM @extschema@.query_regress_snapshot) AS snapshots,
         pg_total_relation_size('@extschema@.query_regress_history'::regclass)::bigint AS history_bytes,
         pg_total_relation_size('@extschema@.query_regress_snapshot'::regclass)::bigint AS snapshot_bytes,
         (SELECT min(sampled_at) FROM @extschema@.query_regress_snapshot) AS oldest_sampled_at,
         (SELECT max(sampled_at) FROM @extschema@.query_regress_snapshot) AS newest_sampled_at
    FROM @extschema@.query_regress_history
)
SELECT c.history_rows, c.snapshots, c.history_bytes, c.snapshot_bytes,
       c.history_bytes + c.snapshot_bytes AS total_bytes,
       c.oldest_sampled_at, c.newest_sampled_at,
       CASE WHEN c.snapshots > 1 THEN c.newest_sampled_at - c.oldest_sampled_at END
  FROM counts c;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_history_size() IS
  'Rows, snapshots, bytes and the observed sample interval. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_sample(timestamptz) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_find(bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_prune(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_history_size() FROM PUBLIC;

-- Stage 4b: the alert state and the two family events. The channel is the tool name; no query text is
-- sent. The state table is not a history: it holds only statements currently alerting.

CREATE TABLE @extschema@.query_regress_alert (
  queryid             bigint NOT NULL,
  toplevel            boolean NOT NULL,
  level               int NOT NULL,
  first_seen          timestamptz NOT NULL,
  last_notified       timestamptz NOT NULL,
  last_added_total_ms double precision NOT NULL,
  min_added_ms        double precision NOT NULL,
  baseline_mean_ms    double precision,
  current_mean_ms     double precision,
  added_calls         bigint,
  hint                text,
  PRIMARY KEY (queryid, toplevel)
);

COMMENT ON TABLE @extschema@.query_regress_alert IS
  'Statements currently alerting, one row per queryid/toplevel. It stores the last notified level and '
  'the added time that caused it; it is not a history and it carries no query text.';

REVOKE ALL ON TABLE @extschema@.query_regress_alert FROM PUBLIC;

CREATE FUNCTION @extschema@.query_regress_notify(
  p_min_added interval DEFAULT '10 seconds'
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_min_ms double precision;
  v_previous int;
  v_level int;
  v_last_added double precision;
  v_inserted int;
  v_count bigint := 0;
  r record;
  v_subject text;
BEGIN
  IF p_min_added IS NULL OR p_min_added < interval '0' THEN
    RAISE EXCEPTION 'query_regress_notify: min_added must be zero or greater'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_min_ms := extract(epoch FROM p_min_added) * 1000;

  FOR r IN
    SELECT *
      FROM @extschema@.query_regress() q
     WHERE q.certainty = 'derived'
       AND q.queryid IS NOT NULL
       AND q.queryid <> 0
       AND q.added_total_ms >= v_min_ms
       AND q.baseline_mean_ms IS NOT NULL
       AND q.baseline_mean_ms > 0
       AND q.current_mean_ms >= 2 * q.baseline_mean_ms
     ORDER BY q.queryid, q.toplevel
  LOOP
    v_previous := NULL;
    v_last_added := NULL;
    SELECT a.level, a.last_added_total_ms
      INTO v_previous, v_last_added
      FROM @extschema@.query_regress_alert a
     WHERE a.queryid = r.queryid
       AND a.toplevel = r.toplevel
       FOR UPDATE;

    IF NOT FOUND THEN
      v_level := 1;
      -- The primary key on (queryid, toplevel) is the unique constraint. A concurrent onset may
      -- have inserted the row after our SELECT; that loser must do nothing and send nothing.
      INSERT INTO @extschema@.query_regress_alert
      (queryid, toplevel, level, first_seen, last_notified, last_added_total_ms,
       min_added_ms, baseline_mean_ms, current_mean_ms, added_calls, hint)
      VALUES (r.queryid, r.toplevel, v_level, r.current_at, r.current_at,
              r.added_total_ms, v_min_ms, r.baseline_mean_ms, r.current_mean_ms,
              r.added_calls, r.hint)
      ON CONFLICT (queryid, toplevel) DO NOTHING;
      GET DIAGNOSTICS v_inserted = ROW_COUNT;
      IF v_inserted = 0 THEN
        CONTINUE;
      END IF;
    ELSE
      IF r.added_total_ms < 2 * v_last_added THEN
        CONTINUE;
      END IF;
      v_level := v_previous + 1;
      UPDATE @extschema@.query_regress_alert a
         SET level = v_level,
             last_notified = r.current_at,
             last_added_total_ms = r.added_total_ms,
             min_added_ms = v_min_ms,
             baseline_mean_ms = r.baseline_mean_ms,
             current_mean_ms = r.current_mean_ms,
             added_calls = r.added_calls,
             hint = r.hint
       WHERE a.queryid = r.queryid
         AND a.toplevel = r.toplevel;
    END IF;

    v_subject := format('queryid %s%s', r.queryid,
                        CASE WHEN r.toplevel THEN '' ELSE ' (toplevel false)' END);
    PERFORM pg_catalog.pg_notify('query_regress', json_build_object(
      'tool',             'pg_query_regress',
      'channel',          'query_regress',
      'event',            'alerting',
      'subject',          v_subject,
      'sampled_at',       statement_timestamp(),
      'level',            v_level,
      'previous_level',   v_previous,
      'queryid',          r.queryid,
      'toplevel',         r.toplevel,
      'added_total_ms',   r.added_total_ms,
      'baseline_mean_ms', r.baseline_mean_ms,
      'current_mean_ms',  r.current_mean_ms,
      'calls',            r.added_calls,
      'hint',             r.hint
    )::text);
    v_count := v_count + 1;
  END LOOP;

  RETURN v_count;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_notify(interval) IS
  'Send alerting on the query_regress channel on onset and on escalation. It stores the state that '
  'makes escalation and silence possible; it never sends query text.';

CREATE FUNCTION @extschema@.query_regress_notify_resolved()
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  a record;
  r record;
  v_count bigint := 0;
  v_subject text;
BEGIN
  FOR a IN
    SELECT * FROM @extschema@.query_regress_alert ORDER BY queryid, toplevel
  LOOP
    r := NULL;
    SELECT q.* INTO r
      FROM @extschema@.query_regress() q
     WHERE q.queryid = a.queryid
       AND q.toplevel = a.toplevel
     LIMIT 1;

    -- Absence, a short window, a stats reset, a counter going backwards and an evicted
    -- statement are unknown, not recovery. Keep the alert open until a measured result is
    -- below both conditions.
    IF NOT FOUND OR r.certainty <> 'derived' THEN
      CONTINUE;
    END IF;
    IF r.added_total_ms >= a.min_added_ms
       AND r.baseline_mean_ms IS NOT NULL
       AND r.baseline_mean_ms > 0
       AND r.current_mean_ms >= 2 * r.baseline_mean_ms THEN
      CONTINUE;
    END IF;

    DELETE FROM @extschema@.query_regress_alert x
     WHERE x.queryid = a.queryid
       AND x.toplevel = a.toplevel;
    v_subject := format('queryid %s%s', a.queryid,
                        CASE WHEN a.toplevel THEN '' ELSE ' (toplevel false)' END);
    PERFORM pg_catalog.pg_notify('query_regress', json_build_object(
      'tool',             'pg_query_regress',
      'channel',          'query_regress',
      'event',            'cleared',
      'subject',          v_subject,
      'sampled_at',       statement_timestamp(),
      'level',            a.level,
      'queryid',          a.queryid,
      'toplevel',         a.toplevel,
      'added_total_ms',   coalesce(r.added_total_ms, a.last_added_total_ms),
      'baseline_mean_ms', coalesce(r.baseline_mean_ms, a.baseline_mean_ms),
      'current_mean_ms',  coalesce(r.current_mean_ms, a.current_mean_ms),
      'calls',            coalesce(r.added_calls, a.added_calls),
      'hint',             coalesce(r.hint, a.hint)
    )::text);
    v_count := v_count + 1;
  END LOOP;

  RETURN v_count;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_notify_resolved() IS
  'Send cleared on the query_regress channel only for a stored alert whose current result is measured '
  'and below the added-time or doubled-mean conditions. An unknown result keeps the alert open.';

REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_notify(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_notify_resolved() FROM PUBLIC;

-- 0.2.0: the temporary-file ranking.

CREATE FUNCTION @extschema@.query_regress_spill(
  p_window interval DEFAULT '1 day',
  p_factor double precision DEFAULT 2
)
RETURNS TABLE (
  rank                    int,
  dbid                    oid,
  queryid                 bigint,
  toplevel                boolean,
  query                   text,
  baseline_at             timestamptz,
  current_at              timestamptz,
  requested_window        interval,
  observed_interval       interval,
  shorter_than_window     boolean,
  added_temp_blks_written bigint,
  added_temp_bytes        numeric,
  extra_temp_blks_written double precision,
  added_calls             bigint,
  added_exec_ms           double precision,
  baseline_temp_per_call  double precision,
  current_temp_per_call   double precision,
  temp_per_call_ratio     double precision,
  kind                    text,
  certainty               text,
  hint                    text,
  unknowns                text[],
  unattributed_rows       bigint
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_pgss_schema     name := (SELECT n.nspname FROM pg_catalog.pg_extension e
                              JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
                             WHERE e.extname = 'pg_stat_statements');
  v_pgss            jsonb;
  v_dbid            oid;
  v_count           bigint;
  v_why             text;
  v_baseline_at     timestamptz;
  v_current_at      timestamptz;
  v_baseline_reset  timestamptz;
  v_current_reset   timestamptz;
  v_baseline_dealloc bigint;
  v_current_dealloc bigint;
  v_short           boolean := false;
  v_reset           boolean := false;
  v_dealloc_rose    boolean := false;
  v_unattributed_null bigint := 0;
  v_history_unattributed bigint := 0;
  v_pgss_ready      boolean := false;
  v_track           text;
  v_block_size      numeric;
BEGIN
  v_dbid := (SELECT oid FROM pg_catalog.pg_database
              WHERE datname = pg_catalog.current_database());
  v_block_size := current_setting('block_size')::numeric;

  -- The same prerequisites as query_regress(), in the same order. Each failure is one
  -- not-established row with its reason; nothing is ranked.
  IF p_window IS NULL OR p_window <= interval '0' THEN
    v_why := 'the window must be greater than zero';
  ELSIF p_factor IS NULL OR p_factor <= 0 THEN
    v_why := 'the factor must be greater than zero';
  ELSIF to_regclass('@extschema@.query_regress_snapshot') IS NULL
        OR to_regclass('@extschema@.query_regress_history') IS NULL THEN
    v_why := 'the snapshot and history tables are not present; the Review stage creates them, so no comparison is possible';
  ELSIF v_pgss_schema IS NULL THEN
    v_why := 'pg_stat_statements is not installed; install and preload it, which this extension cannot do';
  END IF;

  IF v_why IS NULL THEN
    BEGIN
      EXECUTE pg_catalog.format('SELECT 1 FROM %I.pg_stat_statements LIMIT 1', v_pgss_schema);
      v_pgss_ready := true;
    EXCEPTION WHEN OTHERS THEN
      v_pgss_ready := false;
    END;
    v_track := current_setting('pg_stat_statements.track', true);
    IF NOT v_pgss_ready THEN
      v_why := 'pg_stat_statements is installed but not preloaded or not readable; preload it, which this extension cannot do';
    ELSIF v_track = 'none' THEN
      v_why := 'pg_stat_statements.track = none; no statement counters are being sampled';
    ELSIF pg_is_in_recovery() THEN
      v_why := 'this server is in recovery; a standby cannot establish a primary comparison';
    END IF;
  END IF;

  IF v_why IS NULL THEN
    SELECT count(*) INTO v_count FROM @extschema@.query_regress_snapshot;
    IF v_count < 2 THEN
      v_why := 'fewer than two snapshots are present; the sample history does not cover the question';
    END IF;
  END IF;

  IF v_why IS NULL THEN
    SELECT s.sampled_at, s.stats_reset, s.dealloc
      INTO v_current_at, v_current_reset, v_current_dealloc
      FROM @extschema@.query_regress_snapshot s
     ORDER BY s.sampled_at DESC
     LIMIT 1;

    SELECT s.sampled_at, s.stats_reset, s.dealloc
      INTO v_baseline_at, v_baseline_reset, v_baseline_dealloc
      FROM @extschema@.query_regress_snapshot s
     WHERE s.sampled_at <= now() - p_window
     ORDER BY s.sampled_at DESC
     LIMIT 1;

    IF v_baseline_at IS NULL THEN
      v_short := true;
      SELECT s.sampled_at, s.stats_reset, s.dealloc
        INTO v_baseline_at, v_baseline_reset, v_baseline_dealloc
        FROM @extschema@.query_regress_snapshot s
       ORDER BY s.sampled_at ASC
       LIMIT 1;
    END IF;

    IF v_baseline_at IS NULL OR v_current_at IS NULL OR v_current_at <= v_baseline_at THEN
      v_why := 'the snapshots do not span a positive interval; no comparison is possible';
    END IF;
  END IF;

  IF v_why IS NOT NULL THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      v_baseline_at, v_current_at, p_window, v_current_at - v_baseline_at, v_short,
      NULL::bigint, NULL::numeric, NULL::double precision, NULL::bigint,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY[v_why]::text[], NULL::bigint;
    RETURN;
  END IF;

  -- One read of pg_stat_statements, through the schema pg_extension names for it.
  EXECUTE pg_catalog.format(
    $q$SELECT coalesce(jsonb_agg(jsonb_build_object('dbid', s.dbid, 'queryid', s.queryid,
                                                   'toplevel', s.toplevel, 'query', s.query)),
                       '[]'::jsonb)
         FROM %I.pg_stat_statements s
        WHERE s.dbid = $1$q$, v_pgss_schema)
    INTO v_pgss USING v_dbid;

  v_reset := v_current_reset IS DISTINCT FROM v_baseline_reset;
  v_dealloc_rose := coalesce(v_current_dealloc, 0) > coalesce(v_baseline_dealloc, 0);
  v_unattributed_null := (
    SELECT count(*)::bigint
      FROM jsonb_to_recordset(v_pgss) AS s(dbid oid, queryid bigint, toplevel boolean, query text)
     WHERE s.dbid = v_dbid
       AND s.queryid IS NULL
  );
  v_history_unattributed := (
    SELECT count(*)::bigint
      FROM @extschema@.query_regress_history h
     WHERE h.dbid = v_dbid
       AND h.sampled_at IN (v_baseline_at, v_current_at)
       AND (h.queryid IS NULL OR h.queryid = 0)
  );

  RETURN QUERY
  WITH sampler AS (
    SELECT DISTINCT s.queryid
      FROM jsonb_to_recordset(v_pgss) AS s(dbid oid, queryid bigint, toplevel boolean, query text)
     WHERE s.dbid = v_dbid
       AND s.queryid IS NOT NULL
       AND s.queryid <> 0
       AND s.query ILIKE '%query_regress_sample%'
  ),
  snap AS (
    SELECT h.sampled_at, h.dbid, h.queryid, h.toplevel,
           sum(h.calls)::bigint AS calls,
           sum(h.total_exec_time) AS exec_ms,
           sum(h.temp_blks_written)::bigint AS temp_w,
           max(h.stats_since) AS stats_since
      FROM @extschema@.query_regress_history h
     WHERE h.sampled_at IN (v_baseline_at, v_current_at)
       AND h.dbid = v_dbid
       AND h.queryid IS NOT NULL
       AND h.queryid <> 0
       AND h.queryid NOT IN (SELECT x.queryid FROM sampler x)
     GROUP BY h.sampled_at, h.dbid, h.queryid, h.toplevel
  ),
  live AS (
    SELECT s.queryid, s.toplevel, max(s.query) AS query
      FROM jsonb_to_recordset(v_pgss) AS s(dbid oid, queryid bigint, toplevel boolean, query text)
     WHERE s.dbid = v_dbid
       AND s.queryid IS NOT NULL
       AND s.queryid <> 0
       AND NOT EXISTS (SELECT 1 FROM sampler x WHERE x.queryid = s.queryid)
     GROUP BY s.queryid, s.toplevel
  ),
  paired AS (
    SELECT coalesce(b.dbid, c.dbid) AS dbid,
           coalesce(b.queryid, c.queryid) AS queryid,
           coalesce(b.toplevel, c.toplevel) AS toplevel,
           b.calls AS b_calls, b.exec_ms AS b_exec_ms, b.temp_w AS b_temp_w,
           c.calls AS c_calls, c.exec_ms AS c_exec_ms, c.temp_w AS c_temp_w,
           c.stats_since AS c_stats_since
      FROM (SELECT * FROM snap WHERE sampled_at = v_baseline_at) b
      FULL JOIN (SELECT * FROM snap WHERE sampled_at = v_current_at) c
        USING (dbid, queryid, toplevel)
  ),
  calc AS (
    SELECT p.*, l.query,
           p.c_calls - p.b_calls AS added_calls,
           p.c_temp_w - p.b_temp_w AS added_temp_w,
           CASE WHEN p.b_calls IS NULL OR p.c_calls IS NULL THEN NULL::double precision
                ELSE p.c_exec_ms - p.b_exec_ms
           END AS added_exec_ms,
           -- As in query_regress(): the baseline rate is the history up to the baseline snapshot,
           -- the current rate is the baseline-to-current window only.
           CASE WHEN p.b_calls > 0 THEN p.b_temp_w::double precision / p.b_calls END
             AS baseline_tpc,
           CASE WHEN p.b_calls IS NOT NULL AND p.c_calls > p.b_calls
                     AND p.c_temp_w >= p.b_temp_w
                THEN (p.c_temp_w - p.b_temp_w)::double precision / (p.c_calls - p.b_calls)
           END AS current_tpc,
           (p.b_calls IS NOT NULL AND p.c_calls IS NOT NULL AND (
              p.c_calls < p.b_calls OR p.c_temp_w < p.b_temp_w OR p.c_exec_ms < p.b_exec_ms
           )) AS counter_down
      FROM paired p
      LEFT JOIN live l ON l.queryid = p.queryid AND l.toplevel = p.toplevel
  ),
  judged AS (
    SELECT c.*,
           -- What the window wrote beyond the baseline rate: the window's temporary blocks minus
           -- the baseline blocks per call times the window's calls. More calls at the same rate
           -- add nothing here; a statement that starts spilling adds everything it wrote.
           CASE WHEN c.baseline_tpc IS NOT NULL AND c.current_tpc IS NOT NULL
                THEN c.added_temp_w - c.baseline_tpc * c.added_calls
           END AS extra_temp_w,
           CASE WHEN c.baseline_tpc > 0 AND c.current_tpc IS NOT NULL
                THEN c.current_tpc / c.baseline_tpc
           END AS tpc_ratio,
           CASE WHEN c.baseline_tpc IS NOT NULL AND c.current_tpc IS NOT NULL
                THEN (c.baseline_tpc = 0 AND c.current_tpc > 0)
                     OR (c.baseline_tpc > 0 AND c.current_tpc >= p_factor * c.baseline_tpc)
           END AS grew
      FROM calc c
  ),
  classified AS (
    SELECT c.*,
           CASE
             WHEN c.b_calls IS NULL OR c.c_calls IS NULL THEN NULL
             WHEN c.baseline_tpc IS NULL OR c.current_tpc IS NULL THEN NULL
             WHEN c.baseline_tpc = 0 AND c.current_tpc > 0 THEN 'began spilling'
             WHEN c.grew THEN 'spills more per call'
             WHEN c.current_tpc > c.baseline_tpc THEN 'spill rose below the factor'
             WHEN c.current_tpc = 0 AND c.baseline_tpc = 0 THEN 'no temporary files'
             ELSE 'no spill growth'
           END AS kind,
           CASE
             WHEN c.grew THEN
               'temporary file writes per call rose; a sort, hash or materialize step may no longer fit work_mem, or the plan or data changed'
           END AS hint
      FROM judged c
  ),
  final AS (
    SELECT c.*,
           CASE
             WHEN c.b_calls IS NULL OR c.c_calls IS NULL THEN 'not established'
             WHEN v_short THEN 'not established'
             WHEN v_reset THEN 'not established'
             WHEN c.c_stats_since IS NOT NULL AND c.c_stats_since > v_baseline_at
               THEN 'not established'
             WHEN c.counter_down THEN 'not established'
             WHEN c.baseline_tpc IS NULL OR c.current_tpc IS NULL THEN 'not established'
             ELSE 'derived'
           END AS certainty,
           array_remove(ARRAY[
             CASE WHEN v_short THEN
               'the comparison is shorter than requested; the real interval is shown'
             END,
             CASE WHEN c.b_calls IS NULL THEN
               'the statement is absent at baseline; it may be new, not a regression'
             END,
             CASE WHEN c.c_calls IS NULL THEN
               'the statement is absent at current; it may be removed'
             END,
             CASE WHEN v_reset THEN
               'pg_stat_statements was reset between the snapshots; the counters are not comparable'
             END,
             CASE WHEN c.c_stats_since IS NOT NULL AND c.c_stats_since > v_baseline_at THEN
               'the current counters started after the baseline; they are not comparable'
             END,
             CASE WHEN v_dealloc_rose AND (c.b_calls IS NULL OR c.c_calls IS NULL) THEN
               'pg_stat_statements deallocated entries; the statement may be new, evicted or both'
             END,
             CASE WHEN c.query IS NULL THEN
               'the current query text is not visible; grant pg_read_all_stats if another role owns it'
             END,
             CASE WHEN c.counter_down THEN
               'a stored counter went backwards; the comparison is not established'
             END,
             CASE WHEN c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                       AND (c.baseline_tpc IS NULL OR c.current_tpc IS NULL) THEN
               'the baseline has no calls or the current window has no calls; the window rates are not established'
             END,
             CASE WHEN c.hint IS NOT NULL THEN
               'work_mem, the plan and the row estimates are not in the snapshot; the hint is not proof'
             END,
             CASE WHEN v_track = 'top' THEN
               'pg_stat_statements.track = top; nested statements are not counted'
             END
           ], NULL)::text[] AS unknowns
      FROM classified c
  ),
  verdict AS (
    SELECT
      count(*) FILTER (WHERE c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                         AND c.grew IS NOT NULL) AS judged,
      count(*) FILTER (WHERE c.b_calls IS NULL OR c.c_calls IS NULL) AS unpaired,
      count(*) FILTER (WHERE c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                         AND c.grew IS NULL) AS paired_unjudged,
      count(*) FILTER (WHERE c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                         AND (c.b_calls = 0 OR c.c_calls = 0)) AS zero_calls,
      count(*) FILTER (WHERE c.certainty = 'not established'
                         AND c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL
                         AND c.grew IS NOT NULL) AS blocked,
      coalesce(bool_or(c.counter_down), false) AS any_down,
      coalesce(bool_or(c.c_stats_since IS NOT NULL AND c.c_stats_since > v_baseline_at), false) AS any_stats_since,
      coalesce(bool_or(c.grew), false) AS any_grew
      FROM final c
  ),
  ranked AS (
    SELECT
      (CASE WHEN (c.certainty = 'derived'
                  OR (v_short AND c.b_calls IS NOT NULL AND c.c_calls IS NOT NULL))
                  AND c.extra_temp_w > 0
            THEN row_number() OVER (
                   ORDER BY ((c.certainty = 'derived') AND c.extra_temp_w > 0) DESC,
                            c.extra_temp_w DESC NULLS LAST,
                            c.queryid, c.toplevel)
       END)::int AS rank,
      c.dbid, c.queryid, c.toplevel, c.query,
      v_baseline_at AS baseline_at, v_current_at AS current_at,
      p_window AS requested_window,
      v_current_at - v_baseline_at AS observed_interval,
      v_short AS shorter_than_window,
      c.added_temp_w AS added_temp_blks_written,
      c.added_temp_w * v_block_size AS added_temp_bytes,
      c.extra_temp_w AS extra_temp_blks_written,
      c.added_calls, c.added_exec_ms,
      c.baseline_tpc AS baseline_temp_per_call,
      c.current_tpc AS current_temp_per_call,
      c.tpc_ratio AS temp_per_call_ratio,
      c.kind, c.certainty, c.hint, c.unknowns,
      NULL::bigint AS unattributed_rows
    FROM final c
  )
  SELECT * FROM ranked
  UNION ALL
  SELECT
    NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
    v_baseline_at, v_current_at, p_window,
    v_current_at - v_baseline_at, v_short,
    NULL::bigint, NULL::numeric, NULL::double precision, NULL::bigint,
    NULL::double precision, NULL::double precision, NULL::double precision,
    NULL::double precision,
    NULL::text, 'not established'::text, NULL::text,
    ARRAY[format('%s history rows have queryid NULL or 0; utility statements and rows hidden from the caller cannot be identified or ranked. They are not ranked here.', v_history_unattributed)]::text[],
    v_history_unattributed
  WHERE v_history_unattributed > 0
  UNION ALL
  SELECT
    NULL::int, v_dbid, NULL::bigint, NULL::boolean,
    format('no temporary-file growth found: query_regress_spill and query_regress_spill_text compared %s statement(s), %s could not be judged, at factor %s over a %s window (%s observed); no compared statement began writing temporary files or wrote at least %s times its baseline temporary blocks per call',
           vd.judged, vd.unpaired + vd.paired_unjudged, p_factor, p_window, v_current_at - v_baseline_at, p_factor),
    v_baseline_at, v_current_at, p_window,
    v_current_at - v_baseline_at, v_short,
    NULL::bigint, NULL::numeric, NULL::double precision, NULL::bigint,
    NULL::double precision, NULL::double precision, NULL::double precision,
    NULL::double precision,
    'no spill growth found'::text, 'measured'::text, NULL::text,
    ARRAY[]::text[], NULL::bigint
  FROM verdict vd
  WHERE NOT v_short
    AND NOT v_reset
    AND NOT v_dealloc_rose
    AND v_unattributed_null = 0
    AND v_history_unattributed = 0
    AND NOT pg_is_in_recovery()
    AND vd.judged > 0
    AND vd.zero_calls = 0
    AND vd.blocked = 0
    AND NOT vd.any_down
    AND NOT vd.any_stats_since
    AND NOT vd.any_grew
  ORDER BY rank NULLS LAST, extra_temp_blks_written DESC NULLS LAST, queryid, toplevel;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_spill(interval, double precision) IS
  'Statements ranked by temporary blocks written beyond their baseline rate between the selected '
  'snapshots: the window''s temp_blks_written minus the baseline blocks per call times the window''s '
  'calls. A statement grew when it began writing temporary files or its window blocks per call are '
  'at least the factor times its baseline. Same snapshots, prerequisites and certainty rules as '
  'query_regress(). Read-only.';

CREATE FUNCTION @extschema@.query_regress_spill_text(
  p_window interval DEFAULT '1 day',
  p_factor double precision DEFAULT 2
)
RETURNS SETOF text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
SELECT CASE
         WHEN q.kind = 'no spill growth found' THEN q.query
         WHEN q.rank IS NULL THEN
           format('not established%s: %s',
                  CASE WHEN q.queryid IS NULL THEN ''
                       ELSE format(' (queryid %s, %s)', q.queryid,
                                   left(regexp_replace(coalesce(q.query, '[query text not visible]'), '[[:space:]]+', ' ', 'g'), 60))
                  END,
                  array_to_string(q.unknowns, ' '))
         ELSE
           format('%s. %s temporary blocks (%s) beyond the baseline rate: %s to %s blocks per call%s, %s calls; kind %s; %s; certainty %s; query %s%s',
                  q.rank,
                  round(q.extra_temp_blks_written::numeric),
                  pg_catalog.pg_size_pretty(round(q.extra_temp_blks_written::numeric * current_setting('block_size')::numeric)),
                  round(q.baseline_temp_per_call::numeric, 1),
                  round(q.current_temp_per_call::numeric, 1),
                  CASE WHEN q.temp_per_call_ratio IS NULL THEN ''
                       ELSE format(' (%sx)', round(q.temp_per_call_ratio::numeric, 2)) END,
                  q.added_calls,
                  q.kind,
                  coalesce(q.hint, 'no spill hint'),
                  q.certainty,
                  left(regexp_replace(coalesce(q.query, '[query text not visible]'), '[[:space:]]+', ' ', 'g'), 120),
                  CASE WHEN q.shorter_than_window THEN ' (shorter than requested)' ELSE '' END)
       END
  FROM @extschema@.query_regress_spill(p_window, p_factor) q
 -- A derived row without a rank (a steady spill or no temporary files) carries no finding and is
 -- not rendered; ranked rows, the not-established rows and the clean row are.
 WHERE q.rank IS NOT NULL OR q.queryid IS NULL OR q.certainty = 'not established'
 ORDER BY q.rank NULLS LAST, q.extra_temp_blks_written DESC NULLS LAST, q.queryid, q.toplevel;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_spill_text(interval, double precision) IS
  'The ranked query_regress_spill() rows, the not-established reasons and the clean row as one short '
  'sentence each. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_spill(interval, double precision) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_spill_text(interval, double precision) FROM PUBLIC;

-- 0.3.0, compare before and after a deploy. query_regress_mark('<label>') takes a sample at once and
-- records it under the label; query_regress_since('<label>') compares the latest sample with that
-- one, so the question is "what got slower since this release", not a time window to work out.
-- The mark names a snapshot by its time and holds no foreign key, so pruning and truncating the
-- history work as before; once query_regress_prune() removes a marked snapshot, query_regress_since()
-- says so. Keep marks you still need inside the prune interval.
-- Labels are free text chosen by the caller, such as a release name; no host, path or user is stored.

CREATE TABLE @extschema@.query_regress_mark (
  label       text PRIMARY KEY CHECK (pg_catalog.length(label) OPERATOR(pg_catalog.>=) 1 AND pg_catalog.length(label) OPERATOR(pg_catalog.<=) 200),
  marked_at   timestamptz NOT NULL,
  sampled_at  timestamptz NOT NULL
);

COMMENT ON TABLE @extschema@.query_regress_mark IS
  'Deploy marks: a label and the time of the snapshot taken when it was set. query_regress_since() '
  'compares the latest snapshot with it.';

REVOKE ALL ON TABLE @extschema@.query_regress_mark FROM PUBLIC;
SELECT pg_catalog.pg_extension_config_dump('@extschema@.query_regress_mark', '');

CREATE FUNCTION @extschema@.query_regress_mark(
  p_label text
)
RETURNS TABLE (
  label      text,
  marked_at  timestamptz,
  sampled_at timestamptz,
  statements bigint
)
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_s record;
BEGIN
  IF p_label IS NULL OR length(p_label) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'query_regress_mark: the label must be 1 to 200 characters'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF EXISTS (SELECT 1 FROM @extschema@.query_regress_mark m WHERE m.label = p_label) THEN
    RAISE EXCEPTION 'query_regress_mark: the mark % already exists', p_label
      USING ERRCODE = 'unique_violation',
            HINT = 'Choose another label, or drop the old one with query_regress_unmark().';
  END IF;
  -- The sampler refuses on a standby, in a read-only transaction and without pg_stat_statements,
  -- with its own documented errors.
  SELECT * INTO v_s FROM @extschema@.query_regress_sample();
  INSERT INTO @extschema@.query_regress_mark (label, marked_at, sampled_at)
  VALUES (p_label, now(), v_s.sampled_at);
  RETURN QUERY SELECT p_label, now(), v_s.sampled_at, v_s.statements;
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_mark(text) IS
  'Set a deploy mark: take one sample now and record it under the label. Run it just before a '
  'release; query_regress_since(label) then shows what got slower since. Primary-only, like the sampler.';

CREATE FUNCTION @extschema@.query_regress_unmark(
  p_label text
)
RETURNS boolean
LANGUAGE sql
VOLATILE
SET search_path = pg_catalog, pg_temp
AS $fn$
  WITH d AS (DELETE FROM @extschema@.query_regress_mark m WHERE m.label = p_label RETURNING 1)
  SELECT count(*) > 0 FROM d;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_unmark(text) IS
  'Drop a deploy mark. The snapshot stays until query_regress_prune() removes it. Returns false when '
  'no such mark exists.';

CREATE FUNCTION @extschema@.query_regress_marks()
RETURNS TABLE (
  label      text,
  marked_at  timestamptz,
  sampled_at timestamptz,
  samples_since bigint,
  snapshot_kept boolean
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT m.label, m.marked_at, m.sampled_at,
         (SELECT count(*) FROM @extschema@.query_regress_snapshot s WHERE s.sampled_at > m.sampled_at),
         EXISTS (SELECT 1 FROM @extschema@.query_regress_snapshot s WHERE s.sampled_at = m.sampled_at)
    FROM @extschema@.query_regress_mark m
   ORDER BY m.marked_at DESC, m.label;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_marks() IS
  'The deploy marks, newest first, with the number of samples taken since each and whether the '
  'marked snapshot is still kept.';

CREATE FUNCTION @extschema@.query_regress_since(
  p_label  text DEFAULT NULL,
  p_factor double precision DEFAULT 2
)
RETURNS TABLE (
  rank                  int,
  dbid                  oid,
  queryid               bigint,
  toplevel              boolean,
  query                 text,
  baseline_at           timestamptz,
  current_at            timestamptz,
  requested_window      interval,
  observed_interval     interval,
  shorter_than_window   boolean,
  added_total_ms        double precision,
  added_exec_ms         double precision,
  added_plan_ms         double precision,
  added_calls           bigint,
  added_rows            bigint,
  added_shared_blks     bigint,
  added_temp_blks       bigint,
  added_wal_bytes       numeric,
  baseline_mean_ms      double precision,
  current_mean_ms       double precision,
  per_call_ratio        double precision,
  kind                  text,
  certainty             text,
  hint                  text,
  unknowns              text[],
  unattributed_rows     bigint
)
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_m      record;
  v_dbid   oid := (SELECT oid FROM pg_catalog.pg_database WHERE datname = pg_catalog.current_database());
  v_why    text;
  v_last   timestamptz;
BEGIN
  IF p_label IS NULL THEN
    SELECT * INTO v_m FROM @extschema@.query_regress_mark m ORDER BY m.marked_at DESC, m.label LIMIT 1;
  ELSE
    SELECT * INTO v_m FROM @extschema@.query_regress_mark m WHERE m.label = p_label;
  END IF;
  SELECT max(s.sampled_at) INTO v_last FROM @extschema@.query_regress_snapshot s;

  IF v_m.label IS NULL THEN
    v_why := CASE WHEN p_label IS NULL
                  THEN 'no deploy mark is set; run query_regress_mark(''<release>'') before the release'
                  ELSE format('no deploy mark is named %L; query_regress_marks() lists them', p_label) END;
  ELSIF NOT EXISTS (SELECT 1 FROM @extschema@.query_regress_snapshot s WHERE s.sampled_at = v_m.sampled_at) THEN
    v_why := format('the snapshot of mark %L (%s) has been pruned; marks must stay inside the prune interval', v_m.label, v_m.sampled_at);
  ELSIF v_last IS NULL OR v_last <= v_m.sampled_at THEN
    v_why := format('no sample was taken after mark %L; the comparison needs one (query_regress_sample())', v_m.label);
  END IF;
  IF v_why IS NOT NULL THEN
    RETURN QUERY SELECT
      NULL::int, v_dbid, NULL::bigint, NULL::boolean, NULL::text,
      v_m.sampled_at, v_last, NULL::interval, v_last - v_m.sampled_at, false,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::numeric,
      NULL::double precision, NULL::double precision, NULL::double precision,
      NULL::text, 'not established'::text, NULL::text,
      ARRAY[v_why]::text[], NULL::bigint;
    RETURN;
  END IF;

  -- query_regress() takes the latest snapshot at or before now() - window as its baseline, so a
  -- window of exactly now() - the mark's snapshot time selects that snapshot (now() is fixed for the
  -- transaction). The window is built from seconds only: timestamptz - timestamptz yields days, and
  -- subtracting days steps the local calendar, which is an hour off across a DST change.
  -- The comparison is query_regress()'s own; this needs EXECUTE on it too.
  RETURN QUERY
    SELECT * FROM @extschema@.query_regress(
      make_interval(secs => extract(epoch FROM now() - v_m.sampled_at)::double precision), p_factor);
END;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_since(text, double precision) IS
  'query_regress() with the deploy mark''s snapshot as the baseline: the statements that got slower '
  'since the mark (the latest mark when no label is given). Needs EXECUTE on query_regress() and '
  'SELECT on query_regress_mark too. Read-only.';

CREATE FUNCTION @extschema@.query_regress_since_text(
  p_label  text DEFAULT NULL,
  p_factor double precision DEFAULT 2
)
RETURNS SETOF text
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
SELECT CASE
         WHEN q.kind = 'no regression' THEN q.query
         WHEN q.rank IS NULL THEN
           format('not established: %s', array_to_string(q.unknowns, ' '))
         ELSE
           format('%s. %s ms added (%s exec, %s plan): %s to %s ms per call (%sx), added calls %s and added rows %s; kind %s; %s; certainty %s; query %s',
                  q.rank,
                  round(q.added_total_ms::numeric, 3),
                  round(q.added_exec_ms::numeric, 3),
                  round(q.added_plan_ms::numeric, 3),
                  round(q.baseline_mean_ms::numeric, 3),
                  round(q.current_mean_ms::numeric, 3),
                  round(q.per_call_ratio::numeric, 2),
                  q.added_calls,
                  q.added_rows,
                  q.kind,
                  coalesce(q.hint, 'no plan-change hint'),
                  q.certainty,
                  left(regexp_replace(coalesce(q.query, '[query text not visible]'), '[[:space:]]+', ' ', 'g'), 120))
       END
  FROM @extschema@.query_regress_since(p_label, p_factor) q
 ORDER BY q.rank NULLS LAST, q.added_total_ms DESC NULLS LAST, q.queryid, q.toplevel;
$fn$;

COMMENT ON FUNCTION @extschema@.query_regress_since_text(text, double precision) IS
  'The query_regress_since() rows as one short sentence per row. Read-only.';

REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_mark(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_unmark(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_marks() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_since(text, double precision) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION @extschema@.query_regress_since_text(text, double precision) FROM PUBLIC;

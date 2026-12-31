-- pg_query_regress 0.2.0 to 0.3.0: no label on statements that did not run, and deploy marks.
\echo Use "ALTER EXTENSION pg_query_regress UPDATE TO '0.3.0'" to load this file. \quit

-- Fix: a statement with no calls between the two snapshots (a one-off GRANT, for example) came back
-- as kind "mixed" with the hint "planning time now dominates", because 0 >= 0.5 * 0. Such a row now
-- has no kind and no hint, and the planning hint needs added time above zero. The rows were already
-- unranked, so no ranking changes. The signature is unchanged, so the grants stay.
CREATE OR REPLACE FUNCTION @extschema@.query_regress(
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

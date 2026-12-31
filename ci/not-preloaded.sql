-- ci/not-preloaded.sql: installed but not preloaded pg_stat_statements must return one not-established
-- row, not the view's error. The snapshots are rolled back.
BEGIN;

INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
VALUES (now() - interval '2 days', now() - interval '1 day', 0),
       (now(), now() - interval '1 day', 0);

DO $do$
DECLARE
    c bigint;
BEGIN
    SELECT count(*) INTO c
      FROM public.query_regress()
     WHERE certainty = 'not established';
    IF c <> 1 THEN
        RAISE EXCEPTION 'expected one not-established row, got %', c;
    END IF;
END
$do$;

ROLLBACK;

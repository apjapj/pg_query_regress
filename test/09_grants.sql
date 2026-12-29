-- 09_grants.sql: the documented monitoring and prune grants, including the internal helpers.
create extension if not exists pgtap;

begin;

select plan(4);

-- The monitoring role as first documented, without the internal helper.
create role qr_monitor;
grant usage on schema public to qr_monitor;
grant execute on function public.query_regress_command(bigint, boolean) to qr_monitor;
grant execute on function public.query_regress_command_row(bigint, boolean, text, double precision) to qr_monitor;

-- The documented prune role, with SELECT (sampled_at) and DELETE.
create role qr_prune;
grant usage on schema public to qr_prune;
grant select (sampled_at) on public.query_regress_snapshot, public.query_regress_history to qr_prune;
grant delete on public.query_regress_snapshot, public.query_regress_history to qr_prune;
grant execute on function public.query_regress_prune(interval) to qr_prune;

insert into public.query_regress_snapshot (sampled_at, stats_reset, dealloc)
values (now() - interval '31 days', now() - interval '1 day', 0),
       (now(), now() - interval '1 day', 0);

with ids as (
    select oid as dbid from pg_database where datname = current_database()
)
insert into public.query_regress_history
(sampled_at, dbid, queryid, toplevel, calls, rows, total_exec_time, total_plan_time,
 shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
 temp_blks_read, temp_blks_written, wal_records, wal_fpi, wal_bytes, stats_since)
select now() - interval '31 days', ids.dbid, 9001, true, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, null::timestamptz
  from ids
union all
select now(), ids.dbid, 9001, true, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, null::timestamptz
  from ids;

set role qr_monitor;
select is(
    (select count(*) from public.query_regress_command(0::bigint, true)),
    1::bigint,
    'the documented monitoring role can call the command'
);
reset role;

set role qr_prune;
select is(
    (select snapshots from public.query_regress_prune('30 days')),
    1::bigint,
    'the documented prune role can prune'
);
reset role;

create role qr_monitor_without_helper;
grant usage on schema public to qr_monitor_without_helper;
grant execute on function public.query_regress_command(bigint, boolean) to qr_monitor_without_helper;
set role qr_monitor_without_helper;
select throws_ok(
    'select * from public.query_regress_command(0::bigint, true)',
    '42501', null,
    'the monitoring role without the helper is refused'
);
reset role;

create role qr_prune_without_select;
grant usage on schema public to qr_prune_without_select;
grant delete on public.query_regress_snapshot, public.query_regress_history to qr_prune_without_select;
grant execute on function public.query_regress_prune(interval) to qr_prune_without_select;
set role qr_prune_without_select;
select throws_ok(
    'select * from public.query_regress_prune(''30 days'')',
    '42501', null,
    'the prune role without SELECT (sampled_at) is refused'
);
reset role;

select * from finish();
rollback;

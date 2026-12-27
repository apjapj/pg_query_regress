#!/usr/bin/env bash
# bench-overhead.sh: what one read of pg_query_regress costs, beside a hand-written baseline.
#
# Why this exists. Stage 5 needs a benchmark with a stated fixture and a self-check, not a number
# asserted in a document. The fixture is built inside one transaction and rolled back, so it creates
# no persistent rows and leaves no cleanup behind.
#
# What is measured. The median of N calls to query_regress() and query_regress_text(), plus a
# hand-written count over the same history rows. The baseline answers a smaller question and is a
# floor, not an equal. Each timed statement returns one integer, so client transfer stays constant.
#
# The fixture. 200 statement identities (configurable), each present in two snapshots two days
# apart. Every identity has a larger cumulative execution time in the second snapshot; the fixture
# must therefore produce exactly 200 ranked rows. The reader is called with its default one-day
# window. The fixture is rolled back even when a check fails.
#
# Usage:
#   ./scripts/bench-overhead.sh                 # 200 statements, median of 20
#   ./scripts/bench-overhead.sh --statements=500 --repeat=10
#   ./scripts/bench-overhead.sh --force         # required: writes then rolls back fixture rows
#
# Needs a server with pg_query_regress and pg_stat_statements installed. The fixture is uncommitted,
# so a concurrent reader does not see it.
set -uo pipefail
cd "$(dirname "$0")/.."

PSQL=${PSQL:-psql}
PGDATABASE=${PGDATABASE:-postgres}
export PGDATABASE
statements=200
repeat=20
force=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --statements=*) statements="${1#*=}" ;;
        --repeat=*)     repeat="${1#*=}" ;;
        --force)        force=1 ;;
        -h|--help)      sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
    shift
done

case "$statements$repeat" in
    ''|*[!0-9]*) echo "statements and repeat must be positive integers" >&2; exit 2 ;;
esac
[ "$statements" -gt 0 ] && [ "$repeat" -gt 0 ] || {
    echo "statements and repeat must be positive integers" >&2; exit 2
}

if [ "$force" -ne 1 ]; then
    cat >&2 <<'MSG'
  This script writes fixture rows into query_regress_snapshot and query_regress_history inside a
  transaction and rolls them back. It does not commit. Pass --force to confirm.
MSG
    exit 2
fi

q() { "$PSQL" -X -q -v ON_ERROR_STOP=1 -At -d "$PGDATABASE" -c "$1"; }

if [ "$(q "SELECT count(*) FROM pg_extension WHERE extname='pg_query_regress'")" != 1 ]; then
    echo "  pg_query_regress is not installed in $PGDATABASE" >&2
    exit 1
fi
if [ "$(q "SELECT count(*) FROM pg_extension WHERE extname='pg_stat_statements'")" != 1 ]; then
    echo "  pg_stat_statements is not installed in $PGDATABASE; the reader cannot rank" >&2
    exit 1
fi

version=$(q "SELECT current_setting('server_version')")
printf '\n  \033[1mpg_query_regress read-overhead benchmark\033[0m\n'
printf '  server %s, database %s, median of %s calls\n' "$version" "$PGDATABASE" "$repeat"
printf '  fixture: %s statement identities in two snapshots two days apart; rolled back\n\n' "$statements"

sql=$(mktemp)
out=$(mktemp)
cleanup() { rm -f "$sql" "$out" "$out.times"; }
trap cleanup EXIT

{
    printf 'BEGIN;\n'
    # The fixture is the only history in this transaction: a leftover committed sample from a
    # previous test would otherwise change which snapshots are selected. The deletes roll back.
    printf 'DELETE FROM public.query_regress_history;\n'
    printf 'DELETE FROM public.query_regress_snapshot;\n'
    printf "INSERT INTO public.query_regress_snapshot (sampled_at, stats_reset, dealloc) VALUES\n"
    printf "  (now() - interval '2 days', now() - interval '3 days', 0),\n"
    printf "  (now(), now() - interval '3 days', 0);\n"
    printf "WITH ids AS (SELECT oid AS dbid FROM pg_database WHERE datname = current_database())\n"
    printf "INSERT INTO public.query_regress_history\n"
    printf "  (sampled_at, dbid, queryid, toplevel, calls, rows, total_exec_time, total_plan_time,\n"
    printf "   shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,\n"
    printf "   temp_blks_read, temp_blks_written, wal_records, wal_fpi, wal_bytes, stats_since)\n"
    printf "SELECT now() - interval '2 days', ids.dbid, 900000 + g, true, 10, 10, g, 0,\n"
    printf "       0, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz\n"
    printf "  FROM ids CROSS JOIN generate_series(1, %s) g\n" "$statements"
    printf "UNION ALL\n"
    printf "SELECT now(), ids.dbid, 900000 + g, true, 20, 20, 2 * g, 0,\n"
    printf "       0, 0, 0, 0, 0, 0, 0, 0, 0, NULL::timestamptz\n"
    printf "  FROM ids CROSS JOIN generate_series(1, %s) g;\n" "$statements"
    printf "DO \$check\$\n"
    printf "DECLARE n bigint;\n"
    printf "BEGIN\n"
    printf "  SELECT count(*) INTO n FROM public.query_regress();\n"
    printf "  IF n <> %s THEN\n" "$((statements + 1))"
    printf "    RAISE EXCEPTION 'fixture wrong: query_regress() returned %% row(s), wanted %s', n;\n" "$((statements + 1))"
    printf "  END IF;\n"
    printf "END\n"
    printf "\$check\$;\n"
    printf '\\timing on\n'
    for _ in $(seq 1 "$repeat"); do printf 'SELECT count(*) FROM public.query_regress();\n'; done
    for _ in $(seq 1 "$repeat"); do printf 'SELECT count(*) FROM public.query_regress_text();\n'; done
    for _ in $(seq 1 "$repeat"); do
        printf "SELECT count(*) FROM public.query_regress_history\n"
        printf " WHERE sampled_at = (SELECT max(sampled_at) FROM public.query_regress_snapshot);\n"
    done
    printf '\\timing off\n'
    printf 'ROLLBACK;\n'
} > "$sql"

if ! "$PSQL" -X -q -A -t -v ON_ERROR_STOP=1 -d "$PGDATABASE" -f "$sql" > "$out" 2>&1; then
    cat "$out" >&2
    echo "  the benchmark fixture or read failed; no timing is reported" >&2
    exit 1
fi

grep '^Time:' "$out" | sed 's/^Time: //; s/ ms$//' > "$out.times" || true
n=$(wc -l < "$out.times")
if [ "$n" -ne $((3 * repeat)) ]; then
    echo "  expected $((3 * repeat)) timings, got $n; refusing to report a median from them" >&2
    sed -n '1,40p' "$out" >&2
    exit 1
fi

median_ms() {
    sort -n | awk '
        { a[NR] = $1 }
        END {
            if (NR == 0) { print "?"; exit }
            if (NR % 2) { printf "%.2f", a[(NR+1)/2] }
            else        { printf "%.2f", (a[NR/2] + a[NR/2+1]) / 2 }
        }'
}

text=$(sed -n "1,${repeat}p" "$out.times" | median_ms)
textfn=$(sed -n "$((repeat + 1)),$((2 * repeat))p" "$out.times" | median_ms)
base=$(sed -n "$((2 * repeat + 1)),$((3 * repeat))p" "$out.times" | median_ms)

printf '  %-26s %-26s %s\n' 'query_regress()' 'query_regress_text()' 'baseline: history count'
printf '  %s\n' '------------------------------------------------------------------------------------------'
printf '  %-26s %-26s %s\n' "$text" "$textfn" "$base"
printf '\n  all times in milliseconds. The fixture stayed inside a rolled-back transaction.\n\n'

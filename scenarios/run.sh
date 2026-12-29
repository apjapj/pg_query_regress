#!/usr/bin/env bash
# scenarios/run.sh: print the Diagnose answer for each recorded surprise. The stage 4 history shape is
# created by each scenario as a fixture and rolled back. Needs a superuser and pg_stat_statements.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)

if ! psql -X -q -d "${PGDATABASE:-postgres}" -c 'SELECT 1' >/dev/null 2>&1; then
    echo "scenarios/run.sh: cannot connect; set the standard libpq variables" >&2
    exit 2
fi

if ! psql -X -q -d "${PGDATABASE:-postgres}" -tAc \
        "SELECT 1 FROM pg_extension WHERE extname = 'pg_query_regress'" | grep -q 1; then
    echo "scenarios/run.sh: pg_query_regress is not installed in this database" >&2
    exit 2
fi

if ! psql -X -q -d "${PGDATABASE:-postgres}" -tAc \
        "SELECT 1 FROM pg_extension WHERE extname = 'pg_stat_statements'" | grep -q 1; then
    echo "scenarios/run.sh: pg_stat_statements is not installed in this database" >&2
    exit 2
fi

for s in "$HERE"/s1_ranking.sql "$HERE"/s2_short_window.sql "$HERE"/s3_reset.sql; do
    echo "=== $(basename "$s")"
    psql -X -v ON_ERROR_STOP=1 -d "${PGDATABASE:-postgres}" -f "$s" || exit 1
done

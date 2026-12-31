#!/usr/bin/env bash
# check-floor.sh: the automated PostgreSQL 13 floor check.
#
# The refusal is a DO block at the top of the release SQL. It cannot be exercised in the 14-to-19
# matrix, so this guard proves the block is present, runs before any extension object is created,
# and refuses everything below 140000. When PQR_PG13_PSQL is set to a psql command for a real
# PostgreSQL 13 server with this checkout installed, the guard also runs CREATE EXTENSION there and
# requires the documented refusal.
set -uo pipefail
cd "$(dirname "$0")/.."

fail=0
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ok()  { printf '  ok    %s\n' "$1"; }

version=$(sed -n "s/^default_version *= *'\([^']*\)'/\1/p" pg_query_regress.control)
sql="pg_query_regress--${version}.sql"
[ -f "$sql" ] || { echo "check-floor: $sql is missing" >&2; exit 2; }

first_create=$(grep -nE '^[[:space:]]*CREATE[[:space:]]+(FUNCTION|TABLE|VIEW|TYPE|INDEX|EXTENSION)' "$sql" | head -1 | cut -d: -f1)
guard_end=$(grep -n '^\$floor\$;' "$sql" | head -1 | cut -d: -f1)
[ -n "$first_create" ] || bad "the release SQL has no CREATE object to compare with the floor"
[ -n "$guard_end" ] || bad "the release SQL has no floor block"

if [ -n "$first_create" ] && [ -n "$guard_end" ]; then
    [ "$guard_end" -lt "$first_create" ] && ok "the floor block runs before the first CREATE object" \
        || bad "the floor block does not run before the first CREATE object"
fi

guard=$(sed -n "/^DO \\\$floor\\\$/,/^\\\$floor\\\$;/p" "$sql")
printf '%s\n' "$guard" | grep -q "server_version_num" && ok "the floor reads server_version_num" \
    || bad "the floor does not read server_version_num"
printf '%s\n' "$guard" | grep -qE '<[[:space:]]*140000' && ok "the floor refuses below 140000" \
    || bad "the floor does not use the 140000 threshold"
printf '%s\n' "$guard" | grep -qi 'RAISE EXCEPTION' && ok "the floor raises an exception" \
    || bad "the floor does not raise an exception"
printf '%s\n' "$guard" | grep -q 'PostgreSQL 14 or later' && ok "the floor names the supported floor" \
    || bad "the floor does not name PostgreSQL 14 or later"

if [ -n "${PQR_PG13_PSQL:-}" ]; then
    out=$(sh -c "$PQR_PG13_PSQL" 2>&1) || true
    case "$out" in
        *"needs PostgreSQL 14 or later"*) ok "a live PostgreSQL 13 server was refused" ;;
        *) bad "the live PostgreSQL 13 check did not return the refusal: $out" ;;
    esac
else
    echo "note  PQR_PG13_PSQL is unset; the live PostgreSQL 13 refusal was not run"
fi

[ "$fail" -eq 0 ] && echo "floor check passed" || echo "floor check failed"
exit "$fail"

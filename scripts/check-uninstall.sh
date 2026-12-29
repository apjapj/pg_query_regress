#!/usr/bin/env bash
# check-uninstall.sh: prove that DROP EXTENSION and the script pair leave no extension objects.
#
# It creates one uniquely named scratch database, installs the extension, records its schema and
# member count, drops it, then checks that the extension, its readers and every query_regress_*
# relation are gone. It repeats the same checks after scripts/sql/install.sql and
# scripts/sql/uninstall.sql. It removes exactly that one database by name on exit; it never drops a
# database by pattern and never prunes. Needs a role that can CREATE DATABASE.
#
# Usage: ./scripts/check-uninstall.sh
#        PSQL=/path/to/psql ./scripts/check-uninstall.sh
set -euo pipefail
cd "$(dirname "$0")/.."

EXT=pg_query_regress
PSQL=${PSQL:-psql}
PSQL_BASE=("$PSQL" -X -q -v ON_ERROR_STOP=1 -At)
db="qr_uninstall_$$"
cleanup() {
    dropdb --if-exists "$db" >/dev/null 2>&1 || true
}
trap cleanup EXIT

count() {
    "${PSQL_BASE[@]}" -d "$db" -c "$1"
}

createdb "$db"
"${PSQL_BASE[@]}" -d "$db" -c "CREATE EXTENSION $EXT"
schema=$(count "SELECT n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace WHERE e.extname='$EXT'")
version=$(count "SELECT extversion FROM pg_extension WHERE extname='$EXT'")
members=$(count "SELECT count(*) FROM pg_depend WHERE refclassid='pg_extension'::regclass AND refobjid=(SELECT oid FROM pg_extension WHERE extname='$EXT') AND deptype='e'")
[ -n "$schema" ] || { echo "check-uninstall: cannot read the extension schema" >&2; exit 2; }
[ "$members" -gt 0 ] || { echo "check-uninstall: the installed extension has no members" >&2; exit 1; }
echo "installed $EXT $version in $schema with $members extension members"

"${PSQL_BASE[@]}" -d "$db" -c "DROP EXTENSION $EXT"
check_absent() {
    local label=$1
    local ext funcs rels
    ext=$(count "SELECT count(*) FROM pg_extension WHERE extname='$EXT'")
    funcs=$(count "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
                    WHERE n.nspname='$schema' AND p.proname IN ('query_regress','query_regress_text','query_regress_spill','query_regress_spill_text','query_regress_command','query_regress_command_row','query_regress_sample','query_regress_find','query_regress_prune','query_regress_history_size','query_regress_notify','query_regress_notify_resolved')")
    rels=$(count "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
                   WHERE n.nspname='$schema' AND c.relname LIKE 'query_regress%'")
    [ "$ext" = 0 ] || { echo "check-uninstall: $label left an extension row" >&2; exit 1; }
    [ "$funcs" = 0 ] || { echo "check-uninstall: $label left query_regress readers" >&2; exit 1; }
    [ "$rels" = 0 ] || { echo "check-uninstall: $label left query_regress relations" >&2; exit 1; }
    echo "ok    $label left no extension, readers or relations"
}
check_absent "DROP EXTENSION"

"$PSQL" -X -q -v ON_ERROR_STOP=1 -d "$db" -f scripts/sql/install.sql
script_version=$(count "SELECT extversion FROM pg_extension WHERE extname='$EXT'")
want=$(count "SELECT default_version FROM pg_available_extensions WHERE name='$EXT'")
[ "$script_version" = "$want" ] || { echo "check-uninstall: install.sql created $script_version" >&2; exit 1; }
echo "install.sql created $script_version"
"$PSQL" -X -q -v ON_ERROR_STOP=1 -d "$db" -f scripts/sql/uninstall.sql
check_absent "the install/uninstall script pair"

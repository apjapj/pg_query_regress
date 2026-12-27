#!/usr/bin/env bash
# check-defects.sh [--local]: re-inject each recorded defect and require the named test to fail.
#
# Each defects/<id>.patch reverses one promise against the extension SQL, and its .meta names
# the test that must fail while the patch is applied. Every cell runs the named test on the
# pristine extension first (the control, which must pass) and then on the patched extension
# (which must fail). Local mode uses the running server libpq points at and swaps the installed
# release script in the PostgreSQL sharedir, restoring it on exit.
set -uo pipefail

case "${1:-}" in
    --local) shift ;;
    "") ;;
    *) echo "usage: check-defects.sh [--local]" >&2; exit 2 ;;
esac
[ "$#" -eq 0 ] || { echo "usage: check-defects.sh [--local]" >&2; exit 2; }
cd "$(dirname "$0")/.."

ext=pg_query_regress
default_version=$(sed -n "s/^default_version[[:space:]]*=[[:space:]]*'\([^']*\)'.*/\1/p" "$ext.control" | head -1)
script="$ext--${default_version}.sql"
[ -f "$script" ] || { echo "check-defects.sh: $script is missing" >&2; exit 1; }
command -v pg_config >/dev/null 2>&1 || { echo "check-defects.sh: pg_config is not on PATH" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || { echo "check-defects.sh: psql is not on PATH" >&2; exit 1; }
command -v patch >/dev/null 2>&1 || { echo "check-defects.sh: patch(1) is not on PATH" >&2; exit 1; }
extdir=$(pg_config --sharedir)/extension
[ -w "$extdir/$script" ] || {
    echo "check-defects.sh --local: $extdir/$script is not writable; run make install as the owner" >&2
    exit 1
}

work=$(mktemp -d)
backup="$work/$script"
cp "$extdir/$script" "$backup" || exit 1
restore() { cp "$backup" "$extdir/$script" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap restore EXIT

put() { cp "$1" "$extdir/$script" || return 1; }

db="qr_defect_$$"
psql_cmd=(psql -X -q -v ON_ERROR_STOP=1)
drop_db() { "${psql_cmd[@]}" -d postgres -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" >/dev/null 2>&1 || true; }
make_db_from() {
    local source=$1
    drop_db
    "${psql_cmd[@]}" -d postgres -c "CREATE DATABASE $db" >/dev/null || return 1
    "${psql_cmd[@]}" -d "$db" \
        -c 'CREATE EXTENSION IF NOT EXISTS pgtap; CREATE EXTENSION IF NOT EXISTS pg_stat_statements;' >/dev/null || return 1
    put "$source" || return 1
    "${psql_cmd[@]}" -d "$db" -c "CREATE EXTENSION $ext" >/dev/null || return 1
}
make_db() { make_db_from "$script"; }
run_test() {
    local out rc
    out=$("${psql_cmd[@]}" -d "$db" -v ON_ERROR_STOP=1 -f "$1" 2>&1)
    rc=$?
    printf '%s\n' "$out" > "$work/test.out"
    [ "$rc" -eq 0 ] || return 1
    case "$out" in
        *"not ok"*|*"Looks like you planned"*|*"Bad plan"*) return 1 ;;
    esac
    return 0
}

total=0; caught=0; missed=0; norun=0; hard_fail=0
for patch_file in defects/*.patch; do
    [ -e "$patch_file" ] || continue
    id=$(basename "$patch_file" .patch)
    meta="defects/$id.meta"
    test_file=$(sed -n 's/^test=//p' "$meta" 2>/dev/null | head -1)
    total=$((total+1))
    if [ -z "$test_file" ] || [ ! -f "$test_file" ]; then
        echo "  $id: COULD-NOT-RUN (no usable test= in $meta)"
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi

    if ! make_db; then
        echo "  $id: COULD-NOT-RUN (the pristine extension could not be installed)"
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi
    if ! run_test "$test_file"; then
        echo "  $id: COULD-NOT-RUN (the control failed on the clean tree)"
        grep -E 'not ok|ERROR' "$work/test.out" | tail -3 | sed 's/^/        /'
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi

    patched_dir="$work/$id"
    mkdir -p "$patched_dir"
    cp "$script" "$patched_dir/$script"
    if ! patch -s -p1 -d "$patched_dir" < "$patch_file"; then
        echo "  $id: COULD-NOT-RUN (the patch does not apply)"
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi
    if ! make_db_from "$patched_dir/$script"; then
        echo "  $id: COULD-NOT-RUN (the patched extension could not be installed)"
        norun=$((norun+1)); hard_fail=$((hard_fail+1)); continue
    fi

    if run_test "$test_file"; then
        echo "  $id: MISSED (the defect does not make $test_file fail)"
        missed=$((missed+1))
    else
        echo "  $id: caught (the defect makes $test_file fail)"
        caught=$((caught+1))
    fi
    put "$script" || { echo "  $id: COULD-NOT-RUN (could not restore the release script)"; hard_fail=$((hard_fail+1)); }
done

drop_db
den=$((caught+missed))
echo
echo "defects (local): $caught of $den caught, $missed missed, $norun could-not-run"
[ "$missed" -eq 0 ] && [ "$hard_fail" -eq 0 ] || exit 1
exit 0

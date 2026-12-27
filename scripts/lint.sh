#!/usr/bin/env bash
# vendored from the extension template at f2fbeaf5cae8; do not edit here.
# Edit the template and re-run its sync.sh for this repository.
# template-sha256: 2074091d2debc6051c238c47b7091875292a91f46da7f323f534c0f3c97c10c3
# lint.sh: every database-free check for the shared extension layout.
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ok()  { printf '  ok    %s\n' "$1"; }

ext=pg_query_regress
version=$(sed -n "s/^default_version *= *'\([^']*\)'/\1/p" "$ext.control")
required=(
    README.md INSTALL.md CHANGELOG.md LICENSE Makefile pgxn.toml "$ext.control"
    "$ext--${version}.sql" docs/design.md scripts/contract.conf
    ci/job.sh ci/in-container.sh ci/report-failure.sh ci/check-ci-contract.sh
    scripts/lint.sh scripts/check-contract.sh scripts/check-template-drift.sh
    test/00_install.sql scripts/template-manifest .forgejo/workflows/ci.yml
    scripts/release.sh scripts/pgxn-meta.py scripts/check-internal-refs.sh scripts/check-public-release.sh
)
# Paths release.sh leaves out of the public tree (pgxn.toml [archive] leave_out, the internal CI
# folder, .mailmap). In a public tree they are absent by design, so a missing one is not a failure.
left_out_rules=$(./scripts/pgxn-meta.py --print-leave-out 2>/dev/null || true)
is_left_out() {
    local p=$1 r
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        [ "$p" = "${r%/}" ] && return 0
        case "$r" in */) case "$p" in "$r"*) return 0;; esac;; esac
    done <<< "$left_out_rules"
    return 1
}
for f in "${required[@]}"; do
    if [ -f "$f" ]; then ok "$f exists"
    elif is_left_out "$f"; then ok "$f is left out of this public tree"
    else bad "$f is missing"; fi
done
[ -n "$version" ] && ok "the control file names a version" || bad "the control file has no default_version"
compgen -G 'test/*.sql' >/dev/null && ok "there is at least one test file" || bad "there is no test/*.sql"

if grep -nE "$ext--[0-9]+\.[0-9]+\.[0-9]+\.sql" ci/job.sh >/dev/null 2>&1; then
    bad "ci/job.sh hard-codes a release version"
else
    ok "ci/job.sh reads the release version from the control file"
fi

want_lic=192477323bd8950104ccbe4eec6649f9
got_lic=$(md5sum LICENSE | cut -d' ' -f1)
[ "$got_lic" = "$want_lic" ] && ok "LICENSE is the family licence" || bad "LICENSE md5 is $got_lic"

if grep -RInE 'https?://|/home/|192\.168|forgejo\.lan|wiki\.lan|([0-9]{1,3}\.){3}[0-9]{1,3}' \
        --exclude-dir=.git --exclude=.git --exclude=LICENSE --exclude=lint.sh \
        --exclude=secrets.yml --exclude=pgxn.toml . >/dev/null 2>&1; then
    bad "a URL, host, address or local path is present"
else
    ok "no URL, host, address or local path"
fi

if grep -q '^maintainer' pgxn.toml && grep -q '^license' pgxn.toml && grep -q '^postgresql' pgxn.toml; then
    ok "pgxn.toml has its stable fields"
else
    bad "pgxn.toml is missing a stable field"
fi

for s in scripts/*.sh ci/*.sh scenarios/*.sh; do
    [ -f "$s" ] || continue
    bash -n "$s" && ok "$s parses" || bad "$s does not parse"
done

# The design note's status must not still say "draft ... no code" once the release script defines an
# object. Correcting the line is the maintainer's decision, not the template's.
if [ -f docs/design.md ] && [ -f "$ext--${version}.sql" ] \
   && grep -qiE 'draft' docs/design.md && grep -qiE 'no code' docs/design.md \
   && grep -qE '^[[:space:]]*CREATE[[:space:]]+(FUNCTION|TABLE|VIEW|TYPE|MATERIALIZED[[:space:]]+VIEW)' "$ext--${version}.sql"; then
    bad "docs/design.md still says draft / no code, but $ext--${version}.sql defines objects"
else
    ok "the design status matches whether code exists"
fi

./scripts/check-contract.sh || fail=1
./ci/check-ci-contract.sh || fail=1
./scripts/check-template-drift.sh || fail=1
# What must never be published (private names, personal addresses, assistant mentions, a PG 19
# pre-release in CI) is caught on every change, not first at the release or the public push.
./scripts/check-public-release.sh || fail=1

[ "$fail" -eq 0 ] && echo "lint passed" || echo "lint failed"
exit "$fail"

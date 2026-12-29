#!/usr/bin/env bash
# ci/repo-hooks.sh: pg_query_regress's repository-owned CI steps, called by ci/job.sh,
# ci/in-container.sh and the workflow. The template never writes this file.
set -uo pipefail
phase=${1:?usage: repo-hooks.sh setup|checks}
mode=${PGREG_MODE:-runner}
cc=${PGREG_CONTAINER:-}
case "$phase" in
setup)
    # The shared runner already preloads pg_stat_statements. ci/job.sh copies only the default
    # version's script into its container; the upgrade check also needs every older script and the
    # update scripts, so copy them all (the runner and in-container modes get them from make install).
    if [ "$mode" = host ]; then
        sharedir=$(docker exec "$cc" pg_config --sharedir)
        for f in pg_query_regress--*.sql; do
            docker cp "$f" "$cc:$sharedir/extension/$f" >/dev/null || exit 1
        done
    fi
    ;;
checks)
    # The benchmark needs pg_stat_statements preloaded. Run it before the not-preloaded check below,
    # which deliberately removes that preload on the host-mode container.
    if [ "$mode" = host ]; then
        docker exec "$cc" mkdir -p /tmp/pg_query_regress-stage5/scripts >/dev/null
        docker cp scripts/. "$cc:/tmp/pg_query_regress-stage5/scripts" >/dev/null
        if ! docker exec -u postgres -e PGDATABASE=postgres "$cc" \
                sh -c 'cd /tmp/pg_query_regress-stage5 && bash scripts/bench-overhead.sh --force --statements=100 --repeat=3'; then
            fail=1
        fi
    else
        ./scripts/bench-overhead.sh --force --statements=100 --repeat=3 || fail=1
    fi

    # Installed but not preloaded: the view remains, so the reader must return one not-established
    # row rather than an error. Needs a server restart, so it runs where the runner owns the server.
    if [ "$mode" = host ]; then
        docker exec -e PGPASSWORD=test "$cc" psql -X -U postgres -v ON_ERROR_STOP=1 \
            -c "ALTER SYSTEM SET shared_preload_libraries = 'auto_explain'" >/dev/null
        docker restart "$cc" >/dev/null
        for _ in $(seq 1 90); do docker exec -u postgres "$cc" psql -X -tAc 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
        docker cp ci/not-preloaded.sql "$cc:/tmp/not-preloaded.sql" >/dev/null
        docker exec -e PGPASSWORD=test "$cc" psql -X -U postgres -v ON_ERROR_STOP=1 -f /tmp/not-preloaded.sql >/dev/null
    else
        echo "repo-hooks: the not-preloaded check needs a server restart; skipped in $mode mode" >&2
    fi

    # Stage 5 release checks. The upgrade and uninstall checks prove the release state.
    if [ "$mode" = host ]; then
        if ! docker exec -u postgres -e PGDATABASE=postgres "$cc" \
                sh -c 'cd /tmp/pg_query_regress-stage5 && bash scripts/check-upgrade.sh'; then
            fail=1
        fi
        if ! docker exec -u postgres -e PGDATABASE=postgres "$cc" \
                sh -c 'cd /tmp/pg_query_regress-stage5 && bash scripts/check-uninstall.sh'; then
            fail=1
        fi
    else
        ./scripts/check-upgrade.sh || fail=1
        ./scripts/check-uninstall.sh || fail=1
    fi

    # The PostgreSQL 13 floor guard still runs on every matrix job.
    ./scripts/check-floor.sh || fail=1

    # The template's release-tag hard stop is a release-time check, not a branch or pull request
    # prerequisite: its modes need a real vX.Y.Z tag. Run --verify only when this run is the push
    # of a v* tag. --no-ci is used here because this is the tag's own CI run (the run supplies the
    # CI result); the release ritual and a tag workflow run the full check with the forge token.
    case "${GITHUB_REF:-}" in
        refs/tags/v*)
            tag=${GITHUB_REF#refs/tags/}
            first=""
            previous=$(git ls-remote --tags origin 'refs/tags/v*' 2>/dev/null \
                | awk '{print $2}' | sed 's#refs/tags/##; s#\^{}##' \
                | grep -E '^v[0-9]' | grep -vx "$tag" | head -1)
            [ -n "$previous" ] || first="--first-release"
            if [ -x ./scripts/check-release-tag.sh ]; then
                ./scripts/check-release-tag.sh --verify "$tag" $first --no-ci || fail=1
            fi
            ;;
    esac

    [ "${fail:-0}" -eq 0 ] || exit 1
    ;;
*) echo "repo-hooks: unknown phase $phase" >&2; exit 2 ;;
esac

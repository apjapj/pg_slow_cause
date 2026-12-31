#!/usr/bin/env bash
# ci/repo-hooks.sh: pg_slow_cause's repository-owned CI steps, called by ci/job.sh,
# ci/in-container.sh and the workflow. The template never writes this file.
set -uo pipefail
phase=${1:?usage: repo-hooks.sh setup|checks}
mode=${PGREG_MODE:-runner}
cc=${PGREG_CONTAINER:-}
run() {
    if [ "$mode" = host ]; then docker exec -e PGPASSWORD=test "$cc" "$@"; else "$@"; fi
}
case "$phase" in
setup)
    # The test-only pg_bloat_cause fixture must be in the server's extension directory. In CI the
    # runner and container jobs run make install first, which installs it (see the Makefile), and
    # the shared runner runs this hook as postgres: it cannot write the root-owned extension
    # directory. Copy only what is missing; host-mode ci/job.sh installs just the extension itself.
    sharedir=$(run pg_config --sharedir)
    # Host-mode ci/job.sh copies only the default version's script; the upgrade check needs every
    # released script and the update scripts. Runner and container jobs get them from make install.
    if [ "$mode" = host ]; then
        for f in pg_slow_cause--*.sql; do
            docker cp "$f" "$cc:$sharedir/extension/$f" >/dev/null || exit 1
        done
    fi
    for f in test/fixtures/pg_bloat_cause.control test/fixtures/pg_bloat_cause--0.6.0.sql \
             test/fixtures/pg_bloat_cause--0.7.0.sql test/fixtures/pg_bloat_cause--0.7.0rc1.sql \
             test/fixtures/pg_bloat_cause--0.7.1.sql; do
        [ -f "$f" ] || continue
        name=$(basename "$f")
        if [ "$mode" = host ]; then
            docker cp "$f" "$cc:$sharedir/extension/$name" >/dev/null
        else
            dest="$sharedir/extension/$name"
            [ -e "$dest" ] && continue
            install -m 0644 "$f" "$dest"
        fi
    done
    ;;
checks)
    if [ "$mode" = host ]; then
        docker exec "$cc" mkdir -p /tmp/pg_slow_cause-stage >/dev/null
        docker cp scripts "$cc:/tmp/pg_slow_cause-stage/scripts" >/dev/null
        for s in check-upgrade check-uninstall bench-overhead; do
            docker exec -e PGPASSWORD=test -e PGUSER=postgres -e PGDATABASE=postgres "$cc" sh -c "cd /tmp/pg_slow_cause-stage && ./scripts/$s.sh $( [ "$s" = bench-overhead ] && echo --repeat=5 )" || exit 1
        done
    else
        ./scripts/check-upgrade.sh || exit 1
        ./scripts/check-uninstall.sh || exit 1
        ./scripts/bench-overhead.sh --repeat=5 || exit 1
    fi
    ;;
*) echo "repo-hooks: unknown phase $phase" >&2; exit 2 ;;
esac

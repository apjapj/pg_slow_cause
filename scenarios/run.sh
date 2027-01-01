#!/usr/bin/env bash
# scenarios/run.sh: print the Diagnose answer for the recorded plans. Needs a superuser and the
# extension installed; these are fixture requirements, not extension dependencies.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)

if ! psql -X -q -d "${PGDATABASE:-postgres}" -c 'SELECT 1' >/dev/null 2>&1; then
    echo "scenarios/run.sh: cannot connect; set the standard libpq variables" >&2
    exit 2
fi

if ! psql -X -q -d "${PGDATABASE:-postgres}" -tAc \
        "SELECT 1 FROM pg_extension WHERE extname = 'pg_slow_cause'" | grep -q 1; then
    echo "scenarios/run.sh: pg_slow_cause is not installed in this database" >&2
    exit 2
fi

for s in "$HERE"/s1_causes.sql; do
    echo "=== $(basename "$s")"
    psql -X -v ON_ERROR_STOP=1 -d "${PGDATABASE:-postgres}" -f "$s" || exit 1
done

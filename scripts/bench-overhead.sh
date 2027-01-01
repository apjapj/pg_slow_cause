#!/usr/bin/env bash
# bench-overhead.sh: what one call to the Diagnose readers costs on a stated real plan.
#
# The fixture is a temporary 20,000-row table with a primary key, followed by ANALYZE and an
# EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) of ORDER BY v with work_mem = 64kB. The plan is expected
# to contain an external sort. No permanent table is created; the fixture and the plan are
# session-scoped.
#
# The self-check runs before any timing: the plan must produce a measured 'disk sort or hash' cause,
# and slow_cause_text() must return the same number of rows as slow_cause(). If either is false, the
# script raises and exits non-zero instead of printing a median for an empty or broken fixture.
#
# Measurement: server-side clock_timestamp() around each call, with the same plan value and a fixed
# number of samples; the table prints samples, median, minimum and maximum in milliseconds. It
# measures the reader, not the query that produced the plan (that query runs once, before timing).
#
# Usage:
#   ./scripts/bench-overhead.sh
#   ./scripts/bench-overhead.sh --repeat=10
#
# Needs an installed pg_slow_cause in PGDATABASE and a writable temp schema. No superuser is needed
# by this script, although the extension itself needs one to install.
set -euo pipefail
cd "$(dirname "$0")/.."

PSQL=${PSQL:-psql}
repeat=30
while [ "$#" -gt 0 ]; do
    case "$1" in
        --repeat=*) repeat="${1#*=}" ;;
        -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
    shift
done
case "$repeat" in
    ''|*[!0-9]*|0) printf 'repeat must be a positive integer\n' >&2; exit 2 ;;
esac

if [ "$("$PSQL" -X -tAc "SELECT count(*) FROM pg_extension WHERE extname = 'pg_slow_cause'")" != "1" ]; then
    printf 'pg_slow_cause is not installed in the selected database\n' >&2
    exit 1
fi

sql=$(mktemp)
trap 'rm -f "$sql"' EXIT
cat > "$sql" <<'SQL'
\set ON_ERROR_STOP on
CREATE TEMP TABLE slow_bench_fixture (id int PRIMARY KEY, v int);
INSERT INTO slow_bench_fixture
SELECT g, g % 10 FROM generate_series(1, 20000) g;
ANALYZE slow_bench_fixture;

CREATE FUNCTION pg_temp.slow_bench_plan() RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) SELECT * FROM slow_bench_fixture ORDER BY v' INTO p;
    RETURN p;
END
$fn$;

SET work_mem = '64kB';
CREATE TEMP TABLE slow_bench_plan (j jsonb);
INSERT INTO slow_bench_plan SELECT pg_temp.slow_bench_plan();
RESET work_mem;

DO $fn$
DECLARE
    p jsonb;
    causes int;
    text_rows int;
BEGIN
    SELECT j INTO p FROM slow_bench_plan;
    SELECT count(*) INTO causes
      FROM slow_cause(p) c
     WHERE c.cause = 'disk sort or hash' AND c.certainty = 'measured';
    IF causes < 1 THEN
        RAISE EXCEPTION 'self-check failed: the fixture plan has no measured disk-sort cause';
    END IF;
    SELECT count(*) INTO causes FROM slow_cause(p);
    SELECT count(*) INTO text_rows FROM slow_cause_text(p);
    IF causes <> text_rows THEN
        RAISE EXCEPTION 'self-check failed: slow_cause returned % rows and slow_cause_text returned %',
            causes, text_rows;
    END IF;
END
$fn$;

CREATE TEMP TABLE slow_bench_timings (func text, ms numeric);
DO $fn$
DECLARE
    p jsonb;
    t0 timestamptz;
    i int;
BEGIN
    SELECT j INTO p FROM slow_bench_plan;
    FOR i IN 1..@REPEAT@ LOOP
        t0 := clock_timestamp();
        PERFORM count(*) FROM slow_cause(p);
        INSERT INTO slow_bench_timings
        VALUES ('slow_cause', extract(epoch FROM clock_timestamp() - t0) * 1000);
    END LOOP;
    FOR i IN 1..@REPEAT@ LOOP
        t0 := clock_timestamp();
        PERFORM count(*) FROM slow_cause_text(p);
        INSERT INTO slow_bench_timings
        VALUES ('slow_cause_text', extract(epoch FROM clock_timestamp() - t0) * 1000);
    END LOOP;
END
$fn$;

\echo 'fixture: 20000 rows, work_mem 64kB, external-sort plan; server-side milliseconds'
SELECT current_setting('server_version') AS server_version,
       (SELECT count(*) FROM slow_bench_fixture) AS fixture_rows,
       @REPEAT@ AS repeat;
SELECT func, count(*) AS samples,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY ms)::numeric, 2) AS median_ms,
       round(min(ms)::numeric, 2) AS min_ms,
       round(max(ms)::numeric, 2) AS max_ms
  FROM slow_bench_timings
 GROUP BY func
 ORDER BY func;
SQL
sed "s/@REPEAT@/$repeat/g" "$sql" > "$sql.run"
trap 'rm -f "$sql" "$sql.run"' EXIT
"$PSQL" -X -v ON_ERROR_STOP=1 -f "$sql.run"

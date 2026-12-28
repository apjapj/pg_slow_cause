\set ON_ERROR_STOP on

CREATE TEMP TABLE slow_scenario_sort (id int PRIMARY KEY, v int);
INSERT INTO slow_scenario_sort
SELECT g, g % 10 FROM generate_series(1, 10000) g;
ANALYZE slow_scenario_sort;

CREATE TEMP TABLE slow_scenario_filter (id int PRIMARY KEY, v int);
INSERT INTO slow_scenario_filter
SELECT g, g FROM generate_series(1, 100) g;
ANALYZE slow_scenario_filter;
CREATE INDEX slow_scenario_filter_v ON slow_scenario_filter(v);

CREATE FUNCTION pg_temp.slow_scenario_plan(q text, mem text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
    old_mem text;
BEGIN
    old_mem := current_setting('work_mem');
    IF mem IS NOT NULL THEN
        PERFORM set_config('work_mem', mem, true);
    END IF;
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || q INTO p;
    IF mem IS NOT NULL THEN
        PERFORM set_config('work_mem', old_mem, true);
    END IF;
    RETURN p;
END
$fn$;

\echo '--- a real external sort ---'
SELECT rank, cause, certainty, node_share, evidence, action, cost
  FROM slow_cause(pg_temp.slow_scenario_plan('SELECT * FROM slow_scenario_sort ORDER BY v', '64kB'))
 ORDER BY rank NULLS LAST;

\echo '--- the same answer as text ---'
SELECT * FROM slow_cause_text(pg_temp.slow_scenario_plan('SELECT * FROM slow_scenario_sort ORDER BY v', '64kB'));

\echo '--- a real filter that removes rows ---'
SELECT rank, cause, certainty, node_share, evidence, action, cost
  FROM slow_cause(pg_temp.slow_scenario_plan('SELECT * FROM slow_scenario_filter WHERE v = 50'))
 ORDER BY rank NULLS LAST;

-- The no-actuals case needs EXPLAIN without ANALYZE; use a second helper so the demonstration is
-- explicit rather than a modification of the real plan.
CREATE FUNCTION pg_temp.slow_scenario_plan_no_actuals(q text)
RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
BEGIN
    EXECUTE 'EXPLAIN (FORMAT JSON) ' || q INTO p;
    RETURN p;
END
$fn$;

SELECT rank, cause, certainty, unknowns
  FROM slow_cause(pg_temp.slow_scenario_plan_no_actuals('SELECT * FROM slow_scenario_filter WHERE v = 50'));

-- 09_parallel_share.sql: node_share below a Gather (0.3.0). Under a Gather or Gather Merge, Actual
-- Total Time is per process and Actual Loops counts the processes, so time times loops is summed over
-- the processes and could pass 100% of the plan's elapsed time. The share is now divided by the
-- processes that ran the node (Workers Launched + 1, never more than the node's loops).
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(5);

DROP EXTENSION IF EXISTS pg_bloat_cause;

-- A synthetic plan: two workers and the leader each scan for 9 ms of a 10 ms query.
CREATE TEMP TABLE par_plans (name text PRIMARY KEY, plan_json jsonb);
INSERT INTO par_plans VALUES ('synthetic', $j$
{"Plan": {"Node Type": "Gather", "Workers Planned": 2, "Workers Launched": 2,
          "Plan Rows": 100, "Actual Rows": 90, "Actual Loops": 1, "Actual Total Time": 10,
  "Plans": [{"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Relation Name": "par_t",
             "Plan Rows": 33, "Actual Rows": 30, "Actual Loops": 3, "Actual Total Time": 9,
             "Rows Removed by Filter": 100000}]},
 "Planning Time": 0, "Execution Time": 10}
$j$);
-- The same node with the leader not taking part: only the two workers ran it (loops = 2).
INSERT INTO par_plans VALUES ('no leader', jsonb_set(
    (SELECT plan_json FROM par_plans WHERE name = 'synthetic'), '{Plan,Plans,0,Actual Loops}', '2'));
-- A node outside any Gather keeps time times loops.
INSERT INTO par_plans VALUES ('serial', $j$
{"Plan": {"Node Type": "Nested Loop", "Join Type": "Inner", "Plan Rows": 10, "Actual Rows": 10,
          "Actual Loops": 1, "Actual Total Time": 10,
  "Plans": [{"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Relation Name": "par_a",
             "Plan Rows": 10, "Actual Rows": 10, "Actual Loops": 1, "Actual Total Time": 1},
            {"Node Type": "Seq Scan", "Parent Relationship": "Inner", "Relation Name": "par_b",
             "Plan Rows": 1, "Actual Rows": 1, "Actual Loops": 10, "Actual Total Time": 0.8,
             "Rows Removed by Filter": 100000}]},
 "Planning Time": 0, "Execution Time": 10}
$j$);

SELECT is(
    (SELECT node_share FROM slow_cause((SELECT plan_json FROM par_plans WHERE name = 'synthetic'))
      WHERE cause = 'rows removed by filter'),
    90.00::numeric,
    'a scan run by two workers and the leader is 90% of the elapsed time, not 270%'
);
SELECT is(
    (SELECT node_share FROM slow_cause((SELECT plan_json FROM par_plans WHERE name = 'no leader'))
      WHERE cause = 'rows removed by filter'),
    90.00::numeric,
    'with the leader not taking part the share is divided by the two workers'
);
SELECT is(
    (SELECT node_share FROM slow_cause((SELECT plan_json FROM par_plans WHERE name = 'serial'))
      WHERE cause = 'rows removed by filter'),
    80.00::numeric,
    'outside a Gather the share stays time times loops'
);
SELECT ok(
    (SELECT slow_cause_text((SELECT plan_json FROM par_plans WHERE name = 'synthetic'))
            LIKE '%(90.00% of the measured time)%'),
    'the text says the corrected share'
);

-- A real parallel plan: no share passes 100.
CREATE TABLE par_real AS SELECT g AS id, g % 100 AS v FROM generate_series(1, 300000) g;
ANALYZE par_real;
CREATE FUNCTION pg_temp.par_plan(q text) RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
BEGIN
    PERFORM set_config('parallel_setup_cost', '0', true);
    PERFORM set_config('parallel_tuple_cost', '0', true);
    PERFORM set_config('min_parallel_table_scan_size', '0', true);
    PERFORM set_config('max_parallel_workers_per_gather', '2', true);
    PERFORM set_config('jit', 'off', true);
    EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) ' || q INTO p;
    RETURN p;
END
$fn$;
INSERT INTO par_plans VALUES ('real', pg_temp.par_plan('SELECT * FROM par_real WHERE v = 7'));
SELECT ok(
    coalesce((SELECT max(node_share) FROM slow_cause((SELECT plan_json FROM par_plans WHERE name = 'real'))), 0) <= 100,
    'no share of a real parallel plan passes 100%'
);

SELECT * FROM finish();
ROLLBACK;

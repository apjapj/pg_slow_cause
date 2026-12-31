-- 07_compare.sql: slow_cause_compare() on real plans of the same query before and after an index,
-- identical plans, a scan that moved to another table, plans without actuals, and two saved plans
-- by id. The test runs in a transaction and rolls back.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(16);

DROP EXTENSION IF EXISTS pg_bloat_cause;

CREATE TABLE cmp_t (id int PRIMARY KEY, v int, w int);
INSERT INTO cmp_t SELECT g, g % 1000, g FROM generate_series(1, 50000) g;
ANALYZE cmp_t;
CREATE TABLE cmp_u (id int PRIMARY KEY, v int, w int);
INSERT INTO cmp_u SELECT g, g % 1000, g FROM generate_series(1, 50000) g;
ANALYZE cmp_u;

CREATE FUNCTION pg_temp.cmp_plan(q text, with_analyze boolean DEFAULT true) RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
BEGIN
    PERFORM set_config('max_parallel_workers_per_gather', '0', true);
    PERFORM set_config('jit', 'off', true);
    IF with_analyze THEN
        EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || q INTO p;
    ELSE
        EXECUTE 'EXPLAIN (FORMAT JSON) ' || q INTO p;
    END IF;
    RETURN p;
END
$fn$;

CREATE TEMP TABLE cmp_plans (name text PRIMARY KEY, plan_json jsonb);
INSERT INTO cmp_plans VALUES
    ('before', pg_temp.cmp_plan('SELECT * FROM cmp_t a JOIN cmp_t b ON b.id = a.w WHERE a.v = 7 ORDER BY a.w')),
    ('before_est', pg_temp.cmp_plan('SELECT * FROM cmp_t a JOIN cmp_t b ON b.id = a.w WHERE a.v = 7 ORDER BY a.w', false)),
    ('scan_t', pg_temp.cmp_plan('SELECT count(*) FROM cmp_t WHERE v = 3')),
    ('scan_u', pg_temp.cmp_plan('SELECT count(*) FROM cmp_u WHERE v = 3'));
CREATE INDEX cmp_t_v ON cmp_t (v);
INSERT INTO cmp_plans VALUES
    ('after', pg_temp.cmp_plan('SELECT * FROM cmp_t a JOIN cmp_t b ON b.id = a.w WHERE a.v = 7 ORDER BY a.w')),
    ('after_est', pg_temp.cmp_plan('SELECT * FROM cmp_t a JOIN cmp_t b ON b.id = a.w WHERE a.v = 7 ORDER BY a.w', false));

CREATE TEMP TABLE cmp_out AS
SELECT * FROM slow_cause_compare((SELECT plan_json FROM cmp_plans WHERE name = 'before'),
                                 (SELECT plan_json FROM cmp_plans WHERE name = 'after'));

SELECT results_eq(
    $$SELECT node_type FROM cmp_out WHERE step <= 2 ORDER BY step$$,
    $$VALUES ('Planning'::text), ('Execution'::text)$$,
    'planning and execution time come first'
);
SELECT ok(
    (SELECT before_ms > 0 AND after_ms > 0 AND time_change IS NOT NULL FROM cmp_out WHERE node_type = 'Execution'),
    'the execution row carries both times and the change'
);
SELECT ok(
    EXISTS (SELECT 1 FROM cmp_out WHERE change = 'removed' AND node_type = 'Seq Scan'
               AND relation_name = 'cmp_t' AND after_node_path IS NULL
               AND 'rows removed by filter' = ANY (causes_before)),
    'the sequential scan the index replaced is removed, with its filter cause'
);
SELECT ok(
    EXISTS (SELECT 1 FROM cmp_out WHERE change = 'added' AND node_type IN ('Bitmap Heap Scan', 'Index Scan')
               AND relation_name = 'cmp_t' AND before_node_path IS NULL),
    'the index scan is added'
);
SELECT ok(
    EXISTS (SELECT 1 FROM cmp_out WHERE change = 'same' AND node_type = 'Index Scan'
               AND relation_name = 'cmp_t' AND before_node_path IS NOT NULL AND after_node_path IS NOT NULL),
    'the inner index scan, unchanged, is matched on both sides'
);
SELECT is(
    (SELECT array_agg(step ORDER BY step) FROM cmp_out),
    (SELECT array_agg(g) FROM generate_series(1, (SELECT count(*)::int FROM cmp_out)) g),
    'steps are numbered without gaps'
);
SELECT ok(
    (SELECT count(*) FROM cmp_out WHERE before_node_path IS NOT NULL AND before_node_path <> 'plan')
      = (SELECT count(*) FROM slow_cause_compare((SELECT plan_json FROM cmp_plans WHERE name = 'before'),
                                                 (SELECT plan_json FROM cmp_plans WHERE name = 'before'))
          WHERE before_node_path <> 'plan')
    AND (SELECT count(*) FROM cmp_out WHERE after_node_path IS NOT NULL AND after_node_path <> 'plan')
      = (SELECT count(*) FROM slow_cause_compare((SELECT plan_json FROM cmp_plans WHERE name = 'after'),
                                                 (SELECT plan_json FROM cmp_plans WHERE name = 'after'))
          WHERE after_node_path <> 'plan'),
    'every node of each plan appears exactly once'
);
SELECT ok(
    NOT EXISTS (SELECT 1 FROM slow_cause_compare((SELECT plan_json FROM cmp_plans WHERE name = 'after'),
                                                 (SELECT plan_json FROM cmp_plans WHERE name = 'after'))
                 WHERE change <> 'same' OR time_change NOT IN ('same', 'tiny')),
    'a plan compared with itself is the same everywhere'
);
SELECT ok(
    EXISTS (SELECT 1 FROM slow_cause_compare((SELECT plan_json FROM cmp_plans WHERE name = 'scan_t'),
                                             (SELECT plan_json FROM cmp_plans WHERE name = 'scan_u'))
             WHERE change = 'changed' AND node_type = 'Seq Scan' AND relation_name = 'cmp_u'),
    'a scan that moved to another table in the same place is changed, not removed and added'
);
SELECT ok(
    EXISTS (SELECT 1 FROM slow_cause_compare((SELECT plan_json FROM cmp_plans WHERE name = 'before_est'),
                                             (SELECT plan_json FROM cmp_plans WHERE name = 'after_est'))
             WHERE change = 'removed' AND node_type = 'Seq Scan' AND before_plan_rows > 0
               AND before_ms IS NULL AND time_change IS NULL),
    'plans without actuals compare by structure and estimates, with no times'
);
SELECT throws_ok(
    format($$SELECT * FROM slow_cause_compare(%L::jsonb, '{"x": 1}'::jsonb)$$,
           (SELECT plan_json FROM cmp_plans WHERE name = 'before')),
    '22023', NULL,
    'a value that is not a plan is refused'
);
SELECT throws_ok(
    $$SELECT * FROM slow_cause_compare(NULL::jsonb, NULL::jsonb)$$,
    '22023', NULL,
    'two plans are required'
);

-- Saved plans, by id.
CREATE TEMP TABLE cmp_ids AS
SELECT slow_cause_save((SELECT plan_json FROM cmp_plans WHERE name = 'before'), label => 'cmp before') AS b,
       slow_cause_save((SELECT plan_json FROM cmp_plans WHERE name = 'after'), label => 'cmp after') AS a,
       slow_cause_save((SELECT plan_json FROM cmp_plans WHERE name = 'after'), label => 'cmp no text',
                       keep_plan => false) AS gone;
SELECT is(
    (SELECT count(*)::int FROM slow_cause_compare((SELECT b FROM cmp_ids), (SELECT a FROM cmp_ids))),
    (SELECT count(*)::int FROM cmp_out),
    'comparing two saved plans by id gives the same rows'
);
SELECT throws_ok(
    $$SELECT * FROM slow_cause_compare((SELECT b FROM cmp_ids), (SELECT gone FROM cmp_ids))$$,
    'P0002', NULL,
    'a saved plan without its text cannot be compared'
);
SELECT throws_ok(
    $$SELECT * FROM slow_cause_compare((SELECT b FROM cmp_ids), -1::bigint)$$,
    'P0002', NULL,
    'a plan id that was never saved is refused'
);

CREATE ROLE slow_test_findings_only;
GRANT EXECUTE ON FUNCTION slow_cause(jsonb, boolean), slow_cause_compare(jsonb, jsonb),
                          slow_cause_compare(bigint, bigint) TO slow_test_findings_only;
GRANT SELECT ON slow_cause_findings TO slow_test_findings_only;
GRANT SELECT ON cmp_ids TO slow_test_findings_only;
SET ROLE slow_test_findings_only;
SELECT throws_ok(
    $$SELECT * FROM slow_cause_compare((SELECT b FROM cmp_ids), (SELECT a FROM cmp_ids))$$,
    '42501', NULL,
    'comparing saved plans needs SELECT on the plan table, not just the findings view'
);
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;

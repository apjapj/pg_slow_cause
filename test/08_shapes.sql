-- 08_shapes.sql: plan shapes (0.3.0). A trigger fills slow_cause_plan.plan_shape from the plan text,
-- also with keep_plan => false, and keeps it when the text is cleared; the saver cannot write it;
-- the view shows it; slow_cause_shapes() groups saved plans per query id, keeps plans with actual
-- timings apart from estimate-only plans, and counts what cannot be grouped. The test runs in a
-- transaction and rolls back, roles included.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(32);

DROP EXTENSION IF EXISTS pg_bloat_cause;

CREATE TABLE shape_ev (k int, v int) PARTITION BY RANGE (k);
CREATE TABLE shape_ev_1 PARTITION OF shape_ev FOR VALUES FROM (0) TO (1000);
CREATE TABLE shape_ev_2 PARTITION OF shape_ev FOR VALUES FROM (1000) TO (2000);
INSERT INTO shape_ev SELECT g % 2000, g % 7 FROM generate_series(1, 20000) g;
CREATE INDEX ON shape_ev (k);
ANALYZE shape_ev;

CREATE FUNCTION pg_temp.shape_plan(q text, opts text DEFAULT 'ANALYZE, FORMAT JSON') RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
BEGIN
    PERFORM set_config('max_parallel_workers_per_gather', '0', true);
    PERFORM set_config('jit', 'off', true);
    EXECUTE 'EXPLAIN (' || opts || ') ' || q INTO p;
    RETURN p;
END
$fn$;

CREATE TEMP TABLE shape_plans (name text PRIMARY KEY, plan_json jsonb);
INSERT INTO shape_plans VALUES
    ('k5',      pg_temp.shape_plan('SELECT * FROM shape_ev WHERE k = 5')),
    ('k6',      pg_temp.shape_plan('SELECT * FROM shape_ev WHERE k = 6')),
    ('k1500',   pg_temp.shape_plan('SELECT * FROM shape_ev WHERE k = 1500')),
    ('est',     pg_temp.shape_plan('SELECT * FROM shape_ev WHERE k = 7', 'FORMAT JSON')),
    ('verbose', pg_temp.shape_plan('SELECT * FROM shape_ev WHERE k = 8', 'VERBOSE, FORMAT JSON') #- '{0,Query Identifier}'),
    ('all',     pg_temp.shape_plan('SELECT * FROM shape_ev', 'FORMAT JSON'));

SELECT has_column('public', 'slow_cause_plan', 'plan_shape', 'the saved plan table has a plan shape');
SELECT has_column('public', 'slow_cause_findings', 'plan_shape', 'the findings view shows the plan shape');
SELECT hasnt_column('public', 'slow_cause_findings', 'plan', 'the findings view still has no plan text');

CREATE TEMP TABLE shape_ids (name text PRIMARY KEY, id bigint);
INSERT INTO shape_ids
SELECT name, slow_cause_save(plan_json, source => 'log', queryid => 42, label => 'shape ' || name)
  FROM shape_plans WHERE name IN ('k5', 'k6');
INSERT INTO shape_ids
SELECT 'k1500', slow_cause_save((SELECT plan_json FROM shape_plans WHERE name = 'k1500'),
                                source => 'explain', queryid => 42, keep_plan => false);
INSERT INTO shape_ids
SELECT 'est', slow_cause_save((SELECT plan_json FROM shape_plans WHERE name = 'est'), queryid => 42);
INSERT INTO shape_ids
SELECT 'verbose', slow_cause_save((SELECT plan_json FROM shape_plans WHERE name = 'verbose'), queryid => 43, keep_plan => true);
INSERT INTO shape_ids
SELECT 'all', slow_cause_save((SELECT plan_json FROM shape_plans WHERE name = 'all'));

SELECT is(
    (SELECT plan_shape FROM slow_cause_plan WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'k5')),
    'Bitmap Heap Scan on shape_ev_1 [Bitmap Index Scan using shape_ev_1_k_idx]',
    'the shape names node types, relation and index, children in brackets'
);
SELECT ok(
    (SELECT plan IS NULL AND plan_cleared_at IS NOT NULL
            AND plan_shape = 'Bitmap Heap Scan on shape_ev_2 [Bitmap Index Scan using shape_ev_2_k_idx]'
       FROM slow_cause_plan WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'k1500')),
    'keep_plan => false keeps the shape and no plan text'
);
SELECT is(
    (SELECT plan_shape FROM slow_cause_plan WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'verbose')),
    (SELECT plan_shape FROM slow_cause_plan WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'k5')),
    'a VERBOSE plan gives the same shape as a plain one (no schema in the shape)'
);
SELECT is(
    (SELECT plan_shape FROM slow_cause_plan WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'all')),
    'Append [Seq Scan on shape_ev_1, Seq Scan on shape_ev_2]',
    'an Append shape lists its children'
);
INSERT INTO shape_ids
SELECT 'all reversed', slow_cause_save(
    jsonb_set((SELECT plan_json FROM shape_plans WHERE name = 'all'), '{0,Plan,Plans}',
              (SELECT jsonb_agg(c ORDER BY o DESC)
                 FROM jsonb_array_elements((SELECT plan_json FROM shape_plans WHERE name = 'all') -> 0 -> 'Plan' -> 'Plans')
                      WITH ORDINALITY AS x(c, o))));
SELECT is(
    (SELECT plan_shape FROM slow_cause_plan WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'all reversed')),
    (SELECT plan_shape FROM slow_cause_plan WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'all')),
    'Append children in another order give the same shape'
);
SELECT ok(
    NOT EXISTS (SELECT 1 FROM slow_cause_plan WHERE plan_shape ~ '[0-9]{2}'),
    'no shape carries a literal value'
);
SELECT ok(
    EXISTS (SELECT 1 FROM slow_cause_findings
             WHERE label = 'shape k5' AND plan_shape LIKE 'Bitmap Heap Scan on shape_ev_1%'),
    'the view carries the shape with the findings'
);

-- A shape reads back one way only (audit SC3-2): names that need it are quoted, strategy and join
-- type go in parentheses, fields that are not strings are left out.
INSERT INTO slow_cause_plan (same_source, has_actuals, plan, label) VALUES
 (false, false, '{"Plan":{"Node Type":"Append","Plans":[{"Node Type":"Seq Scan","Relation Name":"a, Seq Scan on b"}]}}', 'amb one'),
 (false, false, '{"Plan":{"Node Type":"Append","Plans":[{"Node Type":"Seq Scan","Relation Name":"a"},{"Node Type":"Seq Scan","Relation Name":"b"}]}}', 'amb two'),
 (false, false, '{"Plan":{"Node Type":"Seq Scan Plain"}}', 'amb type'),
 (false, false, '{"Plan":{"Node Type":"Seq Scan","Strategy":"Plain"}}', 'amb strategy'),
 (false, false, '{"Plan":{"Node Type":"Aggregate","Strategy":"Plain","Plans":[{"Node Type":"Hash Join","Join Type":"Inner","Relation Name":{"x":1},"Plans":[{"Node Type":"Seq Scan","Relation Name":"User"},{"Node Type":"Hash","Plans":[{"Node Type":"Index Scan","Relation Name":"t","Index Name":"t_pkey"}]}]}]}}', 'mixed'),
 (false, false, '{"Plan":{"Node Type":"seq scan] [x"}}', 'odd type');
SELECT isnt(
    (SELECT plan_shape FROM slow_cause_plan WHERE label = 'amb one'),
    (SELECT plan_shape FROM slow_cause_plan WHERE label = 'amb two'),
    'a relation name holding ", Seq Scan on" does not pass for a second node'
);
SELECT is(
    (SELECT plan_shape FROM slow_cause_plan WHERE label = 'amb one'),
    'Append [Seq Scan on "a, Seq Scan on b"]',
    'a name that needs it is quoted as an identifier'
);
SELECT isnt(
    (SELECT plan_shape FROM slow_cause_plan WHERE label = 'amb type'),
    (SELECT plan_shape FROM slow_cause_plan WHERE label = 'amb strategy'),
    'a node type cannot pass for a node type and a strategy'
);
SELECT is(
    (SELECT plan_shape FROM slow_cause_plan WHERE label = 'mixed'),
    'Aggregate (Plain) [Hash Join (Inner) [Seq Scan on "User", Hash [Index Scan on t using t_pkey]]]',
    'strategy and join type in parentheses, a non-string relation left out, a mixed-case name quoted'
);
SELECT is(
    (SELECT plan_shape FROM slow_cause_plan WHERE label = 'odd type'),
    '"seq scan] [x"',
    'a node type not written the way PostgreSQL writes them is quoted'
);
DELETE FROM slow_cause_plan WHERE label IN ('amb one', 'amb two', 'amb type', 'amb strategy', 'mixed', 'odd type');

-- Size (audit SC3-1): one pass, so a 10,000-node Append is fast; past the caps there is no shape.
CREATE FUNCTION pg_temp.wide(n int) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('Plan', jsonb_build_object('Node Type', 'Append', 'Plans',
           (SELECT jsonb_agg(jsonb_build_object('Node Type', 'Seq Scan', 'Relation Name', 'p_' || g))
              FROM generate_series(1, n) g)))
$f$;
CREATE FUNCTION pg_temp.deep(n int) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE
    j jsonb := '{"Node Type": "Seq Scan", "Relation Name": "t"}';
BEGIN
    FOR i IN 1 .. n - 1 LOOP
        j := jsonb_build_object('Node Type', 'Materialize', 'Plans', jsonb_build_array(j));
    END LOOP;
    RETURN jsonb_build_object('Plan', j);
END
$f$;
CREATE TEMP TABLE shape_big AS
SELECT 'wide' AS k, pg_temp.wide(10000) AS p
UNION ALL SELECT 'deep 1000', pg_temp.deep(1000)
UNION ALL SELECT 'deep 1001', pg_temp.deep(1001);
CREATE TEMP TABLE shape_clock (t0 timestamptz);
INSERT INTO shape_clock SELECT clock_timestamp();
INSERT INTO slow_cause_plan (same_source, has_actuals, plan, label)
SELECT false, false, p, 'big ' || k FROM shape_big WHERE k = 'wide';
SELECT ok(
    clock_timestamp() - (SELECT t0 FROM shape_clock) < interval '3 seconds',
    'the shape of a 10,000-node Append is built in under 3 seconds (about 0.1 s measured)'
);
SELECT ok(
    (SELECT plan_shape LIKE 'Append [Seq Scan on p_1, Seq Scan on p_10, %Seq Scan on p_9999]'
            AND length(plan_shape) > 190000
       FROM slow_cause_plan WHERE label = 'big wide'),
    'the wide shape lists every child, sorted'
);
INSERT INTO slow_cause_plan (same_source, has_actuals, plan, label)
SELECT false, false, p, 'big ' || k FROM shape_big WHERE k LIKE 'deep%';
SELECT ok(
    (SELECT plan_shape IS NOT NULL FROM slow_cause_plan WHERE label = 'big deep 1000')
    AND (SELECT plan_shape IS NULL FROM slow_cause_plan WHERE label = 'big deep 1001'),
    'a plan of 1,000 levels has a shape, one of 1,001 levels has none'
);
DELETE FROM slow_cause_plan WHERE label LIKE 'big %';

-- The shape is kept when the plan text is cleared, and recomputed when the text is set again.
UPDATE slow_cause_plan SET plan = NULL, plan_cleared_at = now()
 WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'k6');
SELECT ok(
    (SELECT plan IS NULL AND plan_shape LIKE 'Bitmap Heap Scan on shape_ev_1%'
       FROM slow_cause_plan WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'k6')),
    'clearing the plan text keeps the shape'
);
UPDATE slow_cause_plan SET plan = (SELECT plan_json FROM shape_plans WHERE name = 'all'), plan_cleared_at = NULL
 WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'k6');
SELECT is(
    (SELECT plan_shape FROM slow_cause_plan WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'k6')),
    'Append [Seq Scan on shape_ev_1, Seq Scan on shape_ev_2]',
    'setting the plan text again recomputes the shape'
);
UPDATE slow_cause_plan SET plan = (SELECT plan_json FROM shape_plans WHERE name = 'k6')
 WHERE plan_id = (SELECT id FROM shape_ids WHERE name = 'k6');

-- A row inserted without plan text, as a restore from pg_dump does, keeps the shape it carries.
INSERT INTO slow_cause_plan (same_source, has_actuals, plan, plan_cleared_at, plan_shape, label)
VALUES (false, false, NULL, now(), 'Seq Scan on restored', 'restored');
SELECT is(
    (SELECT plan_shape FROM slow_cause_plan WHERE label = 'restored'),
    'Seq Scan on restored',
    'a row inserted without plan text keeps its shape'
);
DELETE FROM slow_cause_plan WHERE label = 'restored';

-- slow_cause_shapes(): query 42 has two real shapes (partition 1 and partition 2) and one
-- estimate-only shape, which is not counted against the real ones.
SELECT results_eq(
    $$SELECT plan_shape, shapes_seen, analyses, from_logs FROM slow_cause_shapes()
       WHERE queryid = 42 AND has_actuals ORDER BY plan_shape$$,
    $$VALUES ('Bitmap Heap Scan on shape_ev_1 [Bitmap Index Scan using shape_ev_1_k_idx]'::text, 2::bigint, 2::bigint, 2::bigint),
             ('Bitmap Heap Scan on shape_ev_2 [Bitmap Index Scan using shape_ev_2_k_idx]'::text, 2::bigint, 1::bigint, 0::bigint)$$,
    'query 42 shows its two real shapes, with analyses and plans from logs per shape'
);
SELECT ok(
    NOT EXISTS (SELECT 1 FROM slow_cause_shapes() WHERE queryid = 42 AND NOT has_actuals),
    'a single estimate-only shape is not listed as a second shape'
);
SELECT ok(
    EXISTS (SELECT 1 FROM slow_cause_shapes(only_several => false) WHERE queryid = 42 AND NOT has_actuals
               AND shapes_seen = 1 AND median_execution_ms IS NULL),
    'only_several => false lists every shape; an estimate-only plan has no time'
);
SELECT ok(
    (SELECT median_execution_ms > 0 FROM slow_cause_shapes()
      WHERE queryid = 42 AND plan_shape LIKE '%shape_ev_1%'),
    'a real shape has a median execution time'
);
SELECT results_eq(
    $$SELECT analyses, queryid, plan_shape FROM slow_cause_shapes() WHERE note = 'no query id'$$,
    $$VALUES (2::bigint, NULL::bigint, NULL::text)$$,
    'analyses without a query id are counted in a closing row'
);
-- A plan saved before 0.3.0 whose text was already cleared has no shape.
INSERT INTO slow_cause_plan (same_source, has_actuals, queryid, plan, plan_cleared_at, label)
VALUES (false, true, 45, NULL, now(), 'old cleared');
INSERT INTO slow_cause_finding (plan_id, ordinal, cause, certainty)
SELECT plan_id, 1, 'what the plan does not show', 'not established' FROM slow_cause_plan WHERE label = 'old cleared';
SELECT results_eq(
    $$SELECT analyses FROM slow_cause_shapes() WHERE note = 'shape unknown'$$,
    $$VALUES (1::bigint)$$,
    'analyses without a shape are counted in a closing row'
);

-- Grants: the saver's 0.2.0 grant is enough, and it cannot write the shape; the reader reads shapes.
CREATE ROLE shape_test_saver;
CREATE ROLE shape_test_reader;
CREATE ROLE shape_test_nobody;
GRANT SELECT ON shape_plans TO PUBLIC;
GRANT EXECUTE ON FUNCTION slow_cause(jsonb, boolean),
                          slow_cause_save(jsonb, text, bigint, timestamptz, text, boolean, boolean)
   TO shape_test_saver;
GRANT INSERT (source, queryid, captured_at, label, same_source, has_actuals, planning_ms,
              execution_ms, plan, plan_cleared_at),
      SELECT (plan_id)
   ON slow_cause_plan TO shape_test_saver;
GRANT INSERT ON slow_cause_finding TO shape_test_saver;
GRANT SELECT ON slow_cause_findings TO shape_test_reader;
GRANT EXECUTE ON FUNCTION slow_cause_shapes(interval, boolean) TO shape_test_reader;

SET ROLE shape_test_saver;
SELECT lives_ok(
    format($$SELECT slow_cause_save(%L::jsonb, queryid => 44, label => 'shape by saver', keep_plan => false)$$,
           (SELECT plan_json FROM shape_plans WHERE name = 'k5')),
    'the saver role saves with the 0.2.0 grants, keep_plan => false included'
);
SELECT throws_ok(
    $$INSERT INTO slow_cause_plan (same_source, has_actuals, plan_cleared_at, plan_shape) VALUES (false, false, now(), 'forged')$$,
    '42501', NULL,
    'the saver role cannot write a shape itself'
);
RESET ROLE;
SELECT ok(
    (SELECT plan IS NULL AND plan_shape LIKE 'Bitmap Heap Scan on shape_ev_1%'
       FROM slow_cause_plan WHERE label = 'shape by saver'),
    'the trigger filled the shape for the saver'
);

SET ROLE shape_test_reader;
SELECT lives_ok(
    $$SELECT * FROM slow_cause_shapes()$$,
    'the reader role lists shapes with the documented grants'
);
RESET ROLE;
SET ROLE shape_test_nobody;
SELECT throws_ok(
    $$SELECT * FROM slow_cause_shapes()$$,
    '42501', NULL,
    'a role with no grant cannot list shapes'
);
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;

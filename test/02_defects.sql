-- 02_defects.sql: malformed input, the supplied-plan limit, and the reader grant. These are the
-- cases a refactor is most likely to break, and they need no live plan except one good plan for the
-- grant check.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(14);

CREATE TABLE slow_defect (id int PRIMARY KEY, v int);
INSERT INTO slow_defect SELECT g, g FROM generate_series(1, 100) g;
ANALYZE slow_defect;

CREATE FUNCTION pg_temp.slow_defect_plan() RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) SELECT * FROM slow_defect WHERE v = 50' INTO p;
    RETURN p;
END
$fn$;

SELECT throws_ok(
    $$SELECT * FROM slow_cause(NULL::jsonb)$$,
    '22023', NULL,
    'null is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause('[]'::jsonb)$$,
    '22023', NULL,
    'an empty array is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause('[{}]'::jsonb)$$,
    '22023', NULL,
    'an array entry without a Plan is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause('{"not": "a plan"}'::jsonb)$$,
    '22023', NULL,
    'an object without Plan or Node Type is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause('1'::jsonb)$$,
    '22023', NULL,
    'a scalar is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause(jsonb_build_array(
          (pg_temp.slow_defect_plan() -> 0),
          (pg_temp.slow_defect_plan() -> 0)))$$,
    '22023', NULL,
    'more than one plan is rejected as not a plan'
);


SELECT throws_ok(
    $$SELECT * FROM slow_cause('{"Plan":{"Node Type":"Seq Scan","Plans":"not an array"}}'::jsonb)$$,
    '22023', NULL,
    'a non-array Plans value is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause('{"Plan":{"Node Type":"Seq Scan","Plans":[42]}}'::jsonb)$$,
    '22023', NULL,
    'a non-object child node is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause('{"Plan":{"Node Type":"Sort","Sort Method":"external merge","Sort Space Used":-1,"Plan Rows":1,"Actual Rows":1,"Actual Loops":1,"Actual Total Time":1}}'::jsonb)$$,
    '22023', NULL,
    'a negative measured field is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause('{"Plan":{"Node Type":"Seq Scan","Plan Rows":1,"Actual Rows":1,"Actual Loops":1,"Actual Total Time":1,"Plans":[{"Node Type":"Seq Scan","Actual Rows":1,"Rows Removed by Filter":1}]}}'::jsonb)$$,
    '22023', NULL,
    'a partial actuals tree is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause('{"Plan":{"Node Type":"Seq Scan"},"Node Type":"Seq Scan"}'::jsonb)$$,
    '22023', NULL,
    'an ambiguous object with both Plan and Node Type is rejected as not a plan'
);

SELECT throws_ok(
    $$SELECT * FROM slow_cause_text('[{}]'::jsonb)$$,
    '22023', NULL,
    'the text function rejects malformed input through the reader'
);

CREATE ROLE slow_cause_reader;
GRANT SELECT ON slow_defect TO slow_cause_reader;
SET LOCAL ROLE slow_cause_reader;

SELECT throws_ok(
    $$SELECT * FROM slow_cause(pg_temp.slow_defect_plan())$$,
    '42501', NULL,
    'a role without the reader grant is refused'
);

RESET ROLE;
GRANT EXECUTE ON FUNCTION public.slow_cause(jsonb, boolean) TO slow_cause_reader;
GRANT EXECUTE ON FUNCTION public.slow_cause_text(jsonb, boolean) TO slow_cause_reader;
SET LOCAL ROLE slow_cause_reader;

SELECT ok(
    (SELECT count(*) FROM slow_cause(pg_temp.slow_defect_plan())) > 0
    AND (SELECT count(*) FROM slow_cause_text(pg_temp.slow_defect_plan())) > 0,
    'a role with the reader grants can call both readers'
);

RESET ROLE;

DROP OWNED BY slow_cause_reader;
DROP ROLE slow_cause_reader;

SELECT * FROM finish();
ROLLBACK;

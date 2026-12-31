-- 03_sibling.sql: the optional sibling contract, using a test-only pg_bloat_cause 0.7.0 fixture.
-- The fixture deliberately omits tables with zero dead rows, as pg_bloat_cause 0.7.0 does.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(11);

-- These cases need the test-only fixture versions (0.6.0, 0.7.0rc1, a failing 0.7.1), which CI's make
-- install places. Where the real pg_bloat_cause is available instead (the family run), one real-sibling
-- case runs and the rest are skipped; with no pg_bloat_cause at all (a plain install from the release
-- archive), all are skipped.
SELECT coalesce((SELECT comment LIKE 'Test-only%' FROM pg_available_extensions
                  WHERE name = 'pg_bloat_cause'), false) AS sib_fixture,
       EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_bloat_cause') AS sib_any \gset
\if :sib_fixture

DROP EXTENSION IF EXISTS pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause VERSION '0.7.0';

CREATE TABLE slow_sib_dead (id int PRIMARY KEY, v int);
INSERT INTO slow_sib_dead SELECT g, g FROM generate_series(1, 100) g;
ANALYZE slow_sib_dead;
DELETE FROM slow_sib_dead WHERE id <= 50;
ANALYZE slow_sib_dead;

CREATE TABLE slow_sib_healthy (id int PRIMARY KEY, v int);
INSERT INTO slow_sib_healthy SELECT g, g FROM generate_series(1, 100) g;
ANALYZE slow_sib_healthy;

CREATE FUNCTION pg_temp.slow_sib_plan(q text) RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || q INTO p;
    RETURN jsonb_set(p, '{0,Plan,Schema}', to_jsonb('public'::text));
END
$fn$;

CREATE TEMP TABLE slow_sib_plans (name text PRIMARY KEY, plan_json jsonb);
INSERT INTO slow_sib_plans VALUES
    ('healthy', pg_temp.slow_sib_plan('SELECT * FROM slow_sib_healthy WHERE v = 50')),
    ('dead', pg_temp.slow_sib_plan('SELECT * FROM slow_sib_dead WHERE v = 25'));

SELECT is(
    (SELECT c.bloat_state
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), true) c
      WHERE c.cause = 'rows removed by filter'),
    'measured',
    'a healthy relation with zero dead rows is a measured sibling row'
);

SELECT is(
    (SELECT c.bloat_dead_rows
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), true) c
      WHERE c.cause = 'rows removed by filter'),
    0::bigint,
    'the healthy relation reports zero dead rows rather than not established'
);

SELECT is(
    (SELECT c.bloat_dead_rows_source
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), true) c
      WHERE c.cause = 'rows removed by filter'),
    'inferred',
    'the healthy relation carries the inferred source label'
);

SELECT ok(
    (SELECT c.bloat_dead_bytes = 0 AND c.bloat_dead_pct = 0
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), true) c
      WHERE c.cause = 'rows removed by filter'),
    'the healthy relation measures zero dead bytes and zero dead percent'
);

SELECT is(
    (SELECT c.bloat_state
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'dead'), true) c
      WHERE c.cause = 'rows removed by filter'),
    'measured',
    'a relation with dead rows is a measured sibling row'
);

SELECT ok(
    (SELECT c.bloat_dead_rows > 0 AND c.bloat_dead_rows_source = 'estimated'
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'dead'), true) c
      WHERE c.cause = 'rows removed by filter'),
    'the dead relation carries measured rows and the sibling estimated source label'
);

DROP EXTENSION pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause VERSION '0.7.0rc1';

SELECT is(
    (SELECT c.bloat_state
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), true) c
      WHERE c.cause = 'rows removed by filter'),
    'not supported',
    'a prerelease sibling version is not supported, never not established'
);

DROP EXTENSION pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause VERSION '0.6.0';

SELECT is(
    (SELECT c.bloat_state
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), true) c
      WHERE c.cause = 'rows removed by filter'),
    'not supported',
    'an older release sibling is not supported, and its missing reader is never called'
);

DROP EXTENSION pg_bloat_cause;
CREATE EXTENSION pg_bloat_cause VERSION '0.7.1';

SELECT throws_ok(
    $$SELECT * FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), true)$$,
    '22012', 'fixture unexpected sibling failure',
    'an unexpected sibling error is not hidden as not established'
);

DROP EXTENSION pg_bloat_cause;

SELECT is(
    (SELECT c.bloat_state
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), true) c
      WHERE c.cause = 'rows removed by filter'),
    'not installed',
    'an absent sibling says not installed'
);

SELECT is(
    (SELECT array_agg(c.cause ORDER BY c.cause)
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), true) c),
    (SELECT array_agg(c.cause ORDER BY c.cause)
       FROM slow_cause((SELECT plan_json FROM slow_sib_plans WHERE name = 'healthy'), false) c),
    'the basic cause rows are identical without the sibling'
);

\elif :sib_any
-- The real sibling: a healthy relation in the same database is a measured sibling row.
CREATE EXTENSION IF NOT EXISTS pg_bloat_cause;
CREATE TABLE slow_sib_real (id int PRIMARY KEY, v int);
INSERT INTO slow_sib_real SELECT g, g FROM generate_series(1, 100) g;
ANALYZE slow_sib_real;
CREATE FUNCTION pg_temp.slow_sib_real_plan() RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) SELECT * FROM slow_sib_real WHERE v = 50' INTO p;
    RETURN jsonb_set(p, '{0,Plan,Schema}', to_jsonb(current_schema()::text));
END
$fn$;
SELECT is(
    (SELECT c.bloat_state
       FROM slow_cause(pg_temp.slow_sib_real_plan(), true) c
      WHERE c.cause = 'rows removed by filter'),
    'measured',
    'with the real pg_bloat_cause, a healthy relation is a measured sibling row'
);
SELECT skip('these cases need the test-only fixture, and the real pg_bloat_cause is available here', 10);
\else
SELECT skip('neither the test-only fixture nor pg_bloat_cause is available here', 11);
\endif

SELECT * FROM finish();
ROLLBACK;

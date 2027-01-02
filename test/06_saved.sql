-- 06_saved.sql: saved analyses. slow_cause_save() stores the plan, where it came from and the
-- findings; the view carries no plan text; the grants matrix in INSTALL.md is tried as real roles;
-- slow_cause_prune() clears plan text first and deletes whole analyses later; slow_cause_repeats()
-- counts per cause and relation. The test runs in a transaction and rolls back, roles included.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(34);

DROP EXTENSION IF EXISTS pg_bloat_cause;

CREATE TABLE saved_t (id int PRIMARY KEY, v int);
INSERT INTO saved_t SELECT g, g % 10 FROM generate_series(1, 10000) g;
ANALYZE saved_t;
INSERT INTO saved_t SELECT g + 10000, 999 FROM generate_series(1, 5000) g;

CREATE FUNCTION pg_temp.saved_plan(q text, with_verbose boolean DEFAULT false) RETURNS jsonb
LANGUAGE plpgsql
AS $fn$
DECLARE
    p jsonb;
BEGIN
    PERFORM set_config('max_parallel_workers_per_gather', '0', true);
    PERFORM set_config('jit', 'off', true);
    IF with_verbose THEN
        PERFORM set_config('compute_query_id', 'on', true);
        EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, VERBOSE, FORMAT JSON) ' || q INTO p;
    ELSE
        EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || q INTO p;
    END IF;
    RETURN p;
END
$fn$;

CREATE TEMP TABLE saved_plans (name text PRIMARY KEY, plan_json jsonb);
INSERT INTO saved_plans VALUES
    ('stale', pg_temp.saved_plan('SELECT * FROM saved_t WHERE v = 999')),
    ('verbose', pg_temp.saved_plan('SELECT * FROM saved_t WHERE v = 998', true));

-- The objects and their PUBLIC state.
SELECT has_table('public', 'slow_cause_plan', 'the saved plan table exists');
SELECT has_table('public', 'slow_cause_finding', 'the saved finding table exists');
SELECT has_view('public', 'slow_cause_findings', 'the findings view exists');
SELECT hasnt_column('public', 'slow_cause_findings', 'plan', 'the findings view has no plan text');
SELECT ok(
    (SELECT count(*) FROM pg_extension e, unnest(e.extconfig) c
      WHERE e.extname = 'pg_slow_cause'
        AND c IN ('public.slow_cause_plan'::regclass, 'public.slow_cause_finding'::regclass,
                  'public.slow_cause_plan_plan_id_seq'::regclass)) = 3,
    'both tables and the plan id sequence are dumped by pg_dump'
);

-- Saving as the superuser.
SELECT ok(
    slow_cause_save((SELECT plan_json FROM saved_plans WHERE name = 'stale'),
                    source => 'explain', label => 'stale run') > 0,
    'slow_cause_save() returns the new plan id'
);
SELECT is(
    (SELECT count(*)::int FROM slow_cause_findings WHERE label = 'stale run'),
    (SELECT count(*)::int FROM slow_cause((SELECT plan_json FROM saved_plans WHERE name = 'stale'))),
    'every slow_cause() row of the plan is saved'
);
SELECT ok(
    EXISTS (SELECT 1 FROM slow_cause_findings
             WHERE label = 'stale run' AND cause = 'row-estimate error' AND relation_name = 'saved_t'
               AND source = 'explain' AND plan_kept AND has_actuals AND execution_ms > 0),
    'the view shows the finding with where the plan came from'
);
SELECT ok(
    (SELECT queryid IS NULL AND captured_at IS NULL FROM slow_cause_plan WHERE label = 'stale run'),
    'an unknown query id and capture time stay empty'
);
CREATE TEMP TABLE saved_ids (name text PRIMARY KEY, id bigint);
INSERT INTO saved_ids
SELECT 'verbose', slow_cause_save((SELECT plan_json FROM saved_plans WHERE name = 'verbose'),
                                  source => 'log', label => 'verbose run',
                                  captured_at => now() - interval '1 hour');
SELECT is(
    (SELECT queryid FROM slow_cause_plan WHERE plan_id = (SELECT id FROM saved_ids WHERE name = 'verbose')),
    ((SELECT plan_json FROM saved_plans WHERE name = 'verbose') -> 0 ->> 'Query Identifier')::bigint,
    'a VERBOSE plan''s Query Identifier fills the query id'
);
SELECT ok(
    (SELECT captured_at = now() - interval '1 hour' AND source = 'log'
       FROM slow_cause_plan WHERE label = 'verbose run'),
    'the capture time and source are stored as given'
);
SELECT throws_ok(
    format($$SELECT slow_cause_save(%L::jsonb, queryid => 1)$$,
           jsonb_set((SELECT plan_json FROM saved_plans WHERE name = 'verbose'), '{0,Query Identifier}', '2'::jsonb)),
    '22023', NULL,
    'a query id that disagrees with the plan''s Query Identifier is refused'
);
SELECT throws_ok(
    format($$SELECT slow_cause_save(%L::jsonb)$$,
           jsonb_set((SELECT plan_json FROM saved_plans WHERE name = 'verbose'), '{0,Query Identifier}', '99999999999999999999'::jsonb)),
    '22023', NULL,
    'a Query Identifier outside bigint is refused as not a plan'
);
SELECT throws_ok(
    format($$SELECT slow_cause_save(%L::jsonb, source => 'pasted')$$,
           (SELECT plan_json FROM saved_plans WHERE name = 'stale')),
    '22023', NULL,
    'an unknown source is refused'
);
SELECT throws_ok(
    format($$SELECT slow_cause_save(%L::jsonb, captured_at => now() + interval '1 day')$$,
           (SELECT plan_json FROM saved_plans WHERE name = 'stale')),
    '22023', NULL,
    'a capture time in the future is refused'
);
SELECT throws_ok(
    $$SELECT slow_cause_save('{"not": "a plan"}'::jsonb)$$,
    '22023', NULL,
    'a value that is not a plan is refused and nothing is saved'
);
SELECT is(
    (SELECT count(*)::int FROM slow_cause_plan),
    2,
    'refused saves left no rows behind'
);
INSERT INTO saved_ids
SELECT 'findings only', slow_cause_save((SELECT plan_json FROM saved_plans WHERE name = 'stale'),
                                        label => 'findings only', keep_plan => false);
SELECT ok(
    (SELECT plan IS NULL AND plan_cleared_at IS NOT NULL FROM slow_cause_plan
      WHERE plan_id = (SELECT id FROM saved_ids WHERE name = 'findings only')),
    'keep_plan => false saves the findings without the plan text'
);
SELECT ok(
    EXISTS (SELECT 1 FROM slow_cause_findings WHERE label = 'findings only' AND NOT plan_kept
               AND cause = 'row-estimate error'),
    'the findings of a plan saved without its text are in the view'
);

-- The grants matrix, as real roles.
CREATE ROLE slow_test_saver;
CREATE ROLE slow_test_reader;
CREATE ROLE slow_test_pruner;
CREATE ROLE slow_test_nobody;
GRANT SELECT ON saved_plans TO PUBLIC;
GRANT EXECUTE ON FUNCTION slow_cause(jsonb, boolean),
                          slow_cause_save(jsonb, text, bigint, timestamptz, text, boolean, boolean)
   TO slow_test_saver;
GRANT INSERT (source, queryid, captured_at, label, same_source, has_actuals, planning_ms,
              execution_ms, plan, plan_cleared_at),
      SELECT (plan_id)
   ON slow_cause_plan TO slow_test_saver;
GRANT INSERT ON slow_cause_finding TO slow_test_saver;
GRANT SELECT ON slow_cause_findings TO slow_test_reader;
GRANT EXECUTE ON FUNCTION slow_cause_repeats(interval) TO slow_test_reader;
GRANT EXECUTE ON FUNCTION slow_cause_prune(interval, interval) TO slow_test_pruner;
GRANT DELETE, SELECT (saved_at, plan_cleared_at), UPDATE (plan, plan_cleared_at)
   ON slow_cause_plan TO slow_test_pruner;

SET ROLE slow_test_saver;
SELECT lives_ok(
    format($$SELECT slow_cause_save(%L::jsonb, source => 'tool', label => 'by saver')$$,
           (SELECT plan_json FROM saved_plans WHERE name = 'stale')),
    'the saver role saves with the documented grants'
);
SELECT throws_ok(
    $$SELECT plan FROM slow_cause_plan$$,
    '42501', NULL,
    'the saver role cannot read saved plan text'
);
SELECT throws_ok(
    $$INSERT INTO slow_cause_plan (saved_by, same_source, has_actuals, plan_cleared_at) VALUES ('someone', false, false, now())$$,
    '42501', NULL,
    'the saver role cannot write saved_by itself'
);
RESET ROLE;
SELECT is(
    (SELECT saved_by::text FROM slow_cause_plan WHERE label = 'by saver'),
    'slow_test_saver',
    'saved_by is the role that saved'
);

SET ROLE slow_test_reader;
SELECT ok(
    (SELECT count(*) FROM slow_cause_findings WHERE label = 'by saver') > 0,
    'the reader role reads the findings view'
);
SELECT throws_ok(
    $$SELECT plan FROM slow_cause_plan$$,
    '42501', NULL,
    'the reader role cannot read saved plan text'
);
SELECT ok(
    EXISTS (SELECT 1 FROM slow_cause_repeats()
             WHERE cause = 'row-estimate error' AND relation_name = 'saved_t'
               AND analyses = 3 AND findings = 3 AND queries = 0 AND without_queryid = 3
               AND from_logs = 0),
    'repeats counts the three analyses of the same cause and relation'
);
SELECT ok(
    EXISTS (SELECT 1 FROM slow_cause_repeats()
             WHERE relation_name = 'saved_t' AND from_logs = 1 AND queries = 1),
    'repeats counts the analysis copied from a log and its query id'
);
SELECT throws_ok(
    $$SELECT slow_cause_prune()$$,
    '42501', NULL,
    'the reader role cannot prune'
);
RESET ROLE;

SET ROLE slow_test_nobody;
SELECT throws_ok(
    $$SELECT * FROM slow_cause_findings$$,
    '42501', NULL,
    'a role with no grant cannot read the findings view'
);
SELECT throws_ok(
    format($$SELECT slow_cause_save(%L::jsonb)$$, (SELECT plan_json FROM saved_plans WHERE name = 'stale')),
    '42501', NULL,
    'a role with no grant cannot save'
);
RESET ROLE;

-- Pruning: plan text after 7 days, whole analyses after 180 (30 before 0.3.0), as the pruner role.
UPDATE slow_cause_plan SET saved_at = now() - interval '8 days' WHERE label = 'stale run';
UPDATE slow_cause_plan SET saved_at = now() - interval '181 days' WHERE label = 'verbose run';
SET ROLE slow_test_pruner;
SELECT results_eq(
    $$SELECT analyses_deleted, plan_texts_cleared FROM slow_cause_prune()$$,
    $$VALUES (1::bigint, 1::bigint)$$,
    'prune deletes the 181-day-old analysis and clears the 8-day-old plan text'
);
RESET ROLE;
SELECT ok(
    NOT EXISTS (SELECT 1 FROM slow_cause_finding f JOIN slow_cause_plan p USING (plan_id) WHERE p.label = 'verbose run')
    AND NOT EXISTS (SELECT 1 FROM slow_cause_findings WHERE label = 'verbose run'),
    'a deleted analysis takes its findings with it'
);
SELECT ok(
    (SELECT plan IS NULL FROM slow_cause_plan WHERE label = 'stale run')
    AND EXISTS (SELECT 1 FROM slow_cause_findings WHERE label = 'stale run' AND NOT plan_kept),
    'a cleared plan keeps its findings'
);
SELECT throws_ok(
    $$SELECT slow_cause_prune(NULL)$$,
    '22023', NULL,
    'a null interval is refused'
);

SELECT * FROM finish();
ROLLBACK;

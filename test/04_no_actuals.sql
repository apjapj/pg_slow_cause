-- 04_no_actuals.sql: synthetic plans without an actuals tree must not produce measured causes.
CREATE EXTENSION IF NOT EXISTS pgtap;

BEGIN;

SELECT plan(5);

SELECT is(
    (SELECT count(*) FROM slow_cause('{"Plan":{"Node Type":"Sort","Sort Method":"external merge","Sort Space Type":"Disk","Sort Space Used":1}}'::jsonb)
      WHERE certainty = 'measured'),
    0::bigint,
    'a synthetic sort field without actuals is not measured'
);

SELECT is(
    (SELECT count(*) FROM slow_cause('{"Plan":{"Node Type":"Bitmap Heap Scan","Lossy Heap Blocks":5}}'::jsonb)
      WHERE certainty = 'measured'),
    0::bigint,
    'synthetic lossy heap blocks without actuals are not measured'
);

SELECT is(
    (SELECT count(*) FROM slow_cause('{"Plan":{"Node Type":"Seq Scan","Rows Removed by Filter":5}}'::jsonb)
      WHERE certainty = 'measured'),
    0::bigint,
    'synthetic rows removed without actuals are not measured'
);

SELECT is(
    (SELECT count(*) FROM slow_cause('{"Plan":{"Node Type":"Sort","Sort Method":"external merge","Sort Space Type":"Disk","Sort Space Used":1}}'::jsonb)
      WHERE cause = 'what the plan does not show' AND certainty = 'not established'),
    1::bigint,
    'a plan without actuals gets the not-established context row'
);

SELECT ok(
    (SELECT slow_cause_text('{"Plan":{"Node Type":"Sort","Sort Method":"external merge","Sort Space Type":"Disk","Sort Space Used":1}}'::jsonb)
            LIKE 'not established:%'),
    'the text renderer starts with not established for the synthetic plan'
);

SELECT * FROM finish();
ROLLBACK;

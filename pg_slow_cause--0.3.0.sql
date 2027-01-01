-- pg_slow_cause 0.3.0: Diagnose, saved analyses with plan shapes, plan comparison, repeat offenders
-- and shapes per statement.
--
-- There is still no sampler, sender, channel or alert state; scripts/check-contract.sh and
-- test/00_install.sql enforce that. slow_cause() itself stores nothing. Only slow_cause_save(),
-- called on purpose, writes a plan and its findings to the two saved-analysis tables.
--
-- The input is a supplied EXPLAIN (FORMAT JSON) plan. The extension never runs EXPLAIN or the query,
-- never connects to the source database and never reads a log.

DO $floor$
BEGIN
  IF current_setting('server_version_num')::int < 140000 THEN
    RAISE EXCEPTION 'pg_slow_cause needs PostgreSQL 14 or later; this is %', current_setting('server_version');
  END IF;
END
$floor$;

CREATE FUNCTION @extschema@.slow_cause(plan jsonb, same_source boolean DEFAULT false)
RETURNS TABLE (
  rank             int,
  cause            text,
  node_path        text,
  node_type        text,
  relation_schema  name,
  relation_name    name,
  node_share       numeric,
  certainty        text,
  evidence         jsonb,
  action           text,
  cost             text,
  unknowns         text[],
  bloat_state      text,
  bloat_dead_rows  bigint,
  bloat_dead_pct   numeric,
  bloat_dead_bytes bigint,
  bloat_dead_rows_source text,
  bloat_cause      text,
  bloat_detail     text,
  bloat_unknowns   text[]
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $fn$
#variable_conflict use_column
DECLARE
  doc              jsonb;
  root             jsonb;
  execution_time   numeric;
  planning_time    numeric;
  root_total       numeric;
  has_actuals      boolean;
  ext_version      text;
  ext_schema       name;
  sibling_found    boolean;
  v_node           jsonb;
  v_path           text;
  v_field          text;
  v_num            numeric;
  v_count          int;
  v_any            int;
  v_all            int;
  r                record;
BEGIN
  IF plan IS NULL THEN
    RAISE EXCEPTION 'not a plan: the input is null' USING ERRCODE = '22023';
  END IF;

  IF jsonb_typeof(plan) = 'array' THEN
    IF jsonb_array_length(plan) <> 1 THEN
      RAISE EXCEPTION 'not a plan: expected one plan, got %', jsonb_array_length(plan)
        USING ERRCODE = '22023';
    END IF;
    doc := plan -> 0;
  ELSIF jsonb_typeof(plan) = 'object' THEN
    doc := plan;
  ELSE
    RAISE EXCEPTION 'not a plan: top-level value is %', jsonb_typeof(plan)
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_typeof(doc) <> 'object' THEN
    RAISE EXCEPTION 'not a plan: the plan entry is not an object' USING ERRCODE = '22023';
  END IF;

  IF doc ? 'Plan' THEN
    root := doc -> 'Plan';
  ELSIF doc ? 'Node Type' THEN
    root := doc;
    doc := jsonb_build_object('Plan', doc);
  ELSE
    RAISE EXCEPTION 'not a plan: no Plan object and no Node Type' USING ERRCODE = '22023';
  END IF;

  IF jsonb_typeof(root) <> 'object'
     OR NOT (root ? 'Node Type')
     OR jsonb_typeof(root -> 'Node Type') <> 'string' THEN
    RAISE EXCEPTION 'not a plan: Plan is not an object with a Node Type' USING ERRCODE = '22023';
  END IF;

  IF doc ? 'Plan' AND doc ? 'Node Type' THEN
    RAISE EXCEPTION 'not a plan: both Plan and Node Type are present' USING ERRCODE = '22023';
  END IF;

  -- Validate the whole tree before ranking it. A malformed child, a non-array Plans value, a
  -- negative measured field or a partial actuals tree is not guessed at.
  FOR v_node, v_path IN
    WITH RECURSIVE nodes AS (
      SELECT '0'::text AS path, root AS node
      UNION ALL
      SELECT n.path || '.' || (c.ord - 1)::text, c.child
        FROM nodes n
        CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(n.node -> 'Plans') = 'array' THEN n.node -> 'Plans' ELSE '[]'::jsonb END) WITH ORDINALITY AS c(child, ord)
    )
    SELECT node, path FROM nodes
  LOOP
    IF jsonb_typeof(v_node) <> 'object' THEN
      RAISE EXCEPTION 'not a plan: node % is not an object', v_path USING ERRCODE = '22023';
    END IF;
    IF NOT (v_node ? 'Node Type')
       OR jsonb_typeof(v_node -> 'Node Type') <> 'string' THEN
      RAISE EXCEPTION 'not a plan: node % has no string Node Type', v_path USING ERRCODE = '22023';
    END IF;
    IF v_node ? 'Plans' AND jsonb_typeof(v_node -> 'Plans') <> 'array' THEN
      RAISE EXCEPTION 'not a plan: node % has a non-array Plans value', v_path USING ERRCODE = '22023';
    END IF;
    FOREACH v_field IN ARRAY ARRAY[
      'Plan Rows', 'Actual Rows', 'Actual Loops', 'Actual Startup Time', 'Actual Total Time',
      'Rows Removed by Filter', 'Rows Removed by Join Filter',
      'Shared Hit Blocks', 'Shared Read Blocks', 'Sort Space Used',
      'Hash Batches', 'Lossy Heap Blocks', 'Workers Planned', 'Workers Launched', 'Heap Fetches'
    ]::text[] LOOP
      IF v_node ? v_field THEN
        IF jsonb_typeof(v_node -> v_field) <> 'number' THEN
          RAISE EXCEPTION 'not a plan: node % field % is not a number', v_path, v_field
            USING ERRCODE = '22023';
        END IF;
        v_num := (v_node ->> v_field)::numeric;
        IF v_num < 0 THEN
          RAISE EXCEPTION 'not a plan: node % field % is negative', v_path, v_field
            USING ERRCODE = '22023';
        END IF;
      END IF;
    END LOOP;
  END LOOP;

  IF doc ? 'Planning Time' THEN
    IF jsonb_typeof(doc -> 'Planning Time') <> 'number'
       OR (doc ->> 'Planning Time')::numeric < 0 THEN
      RAISE EXCEPTION 'not a plan: Planning Time is not a non-negative number'
        USING ERRCODE = '22023';
    END IF;
  END IF;
  IF doc ? 'Execution Time' THEN
    IF jsonb_typeof(doc -> 'Execution Time') <> 'number'
       OR (doc ->> 'Execution Time')::numeric < 0 THEN
      RAISE EXCEPTION 'not a plan: Execution Time is not a non-negative number'
        USING ERRCODE = '22023';
    END IF;
  END IF;

  -- JIT and Triggers are top-level sections of an EXPLAIN ANALYZE plan. Only the fields the causes
  -- read are checked; JIT Timing Generation is a number before PostgreSQL 17 and an object after,
  -- and only Total is read.
  IF doc ? 'JIT' THEN
    IF jsonb_typeof(doc -> 'JIT') <> 'object' THEN
      RAISE EXCEPTION 'not a plan: JIT is not an object' USING ERRCODE = '22023';
    END IF;
    IF (doc -> 'JIT') ? 'Timing' THEN
      IF jsonb_typeof(doc -> 'JIT' -> 'Timing') <> 'object' THEN
        RAISE EXCEPTION 'not a plan: JIT Timing is not an object' USING ERRCODE = '22023';
      END IF;
      IF (doc -> 'JIT' -> 'Timing') ? 'Total'
         AND (jsonb_typeof(doc -> 'JIT' -> 'Timing' -> 'Total') <> 'number'
              OR (doc -> 'JIT' -> 'Timing' ->> 'Total')::numeric < 0) THEN
        RAISE EXCEPTION 'not a plan: JIT Timing Total is not a non-negative number'
          USING ERRCODE = '22023';
      END IF;
    END IF;
    IF (doc -> 'JIT') ? 'Functions'
       AND (jsonb_typeof(doc -> 'JIT' -> 'Functions') <> 'number'
            OR (doc -> 'JIT' ->> 'Functions')::numeric < 0) THEN
      RAISE EXCEPTION 'not a plan: JIT Functions is not a non-negative number' USING ERRCODE = '22023';
    END IF;
  END IF;
  IF doc ? 'Triggers' THEN
    IF jsonb_typeof(doc -> 'Triggers') <> 'array' THEN
      RAISE EXCEPTION 'not a plan: Triggers is not an array' USING ERRCODE = '22023';
    END IF;
    FOR v_node, v_path IN
      SELECT t.trig, (t.ord - 1)::text
        FROM jsonb_array_elements(doc -> 'Triggers') WITH ORDINALITY AS t(trig, ord)
    LOOP
      IF jsonb_typeof(v_node) <> 'object'
         OR NOT (v_node ? 'Trigger Name')
         OR jsonb_typeof(v_node -> 'Trigger Name') <> 'string' THEN
        RAISE EXCEPTION 'not a plan: trigger % has no string Trigger Name', v_path USING ERRCODE = '22023';
      END IF;
      FOREACH v_field IN ARRAY ARRAY['Time', 'Calls']::text[] LOOP
        IF v_node ? v_field
           AND (jsonb_typeof(v_node -> v_field) <> 'number'
                OR (v_node ->> v_field)::numeric < 0) THEN
          RAISE EXCEPTION 'not a plan: trigger % field % is not a non-negative number', v_path, v_field
            USING ERRCODE = '22023';
        END IF;
      END LOOP;
      IF v_node ? 'Relation' AND jsonb_typeof(v_node -> 'Relation') <> 'string' THEN
        RAISE EXCEPTION 'not a plan: trigger % Relation is not a string', v_path USING ERRCODE = '22023';
      END IF;
    END LOOP;
  END IF;

  has_actuals := root ? 'Actual Total Time'
                 AND root ? 'Actual Rows'
                 AND root ? 'Actual Loops';

  WITH RECURSIVE nodes AS (
    SELECT '0'::text AS path, root AS node
    UNION ALL
    SELECT n.path || '.' || (c.ord - 1)::text, c.child
      FROM nodes n
      CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(n.node -> 'Plans') = 'array' THEN n.node -> 'Plans' ELSE '[]'::jsonb END) WITH ORDINALITY AS c(child, ord)
  )
  SELECT count(*)::int,
         (count(*) FILTER (WHERE node ? 'Actual Rows'
                              OR node ? 'Actual Loops'
                              OR node ? 'Actual Total Time'))::int,
         (count(*) FILTER (WHERE node ? 'Actual Rows'
                              AND node ? 'Actual Loops'
                              AND node ? 'Actual Total Time'))::int
    INTO v_count, v_any, v_all
    FROM nodes;

  IF has_actuals AND (v_any <> v_count OR v_all <> v_count) THEN
    RAISE EXCEPTION 'not a plan: actual rows, loops or total time are partial'
      USING ERRCODE = '22023';
  ELSIF NOT has_actuals AND v_any <> 0 THEN
    RAISE EXCEPTION 'not a plan: actual rows, loops or total time are partial'
      USING ERRCODE = '22023';
  END IF;

  execution_time := CASE
    WHEN doc ? 'Execution Time' AND jsonb_typeof(doc -> 'Execution Time') = 'number'
      THEN (doc ->> 'Execution Time')::numeric
  END;
  planning_time := CASE
    WHEN doc ? 'Planning Time' AND jsonb_typeof(doc -> 'Planning Time') = 'number'
      THEN (doc ->> 'Planning Time')::numeric
  END;
  root_total := coalesce(planning_time, 0) + coalesce(
    execution_time,
    CASE WHEN root ? 'Actual Total Time' AND jsonb_typeof(root -> 'Actual Total Time') = 'number'
         THEN (root ->> 'Actual Total Time')::numeric END
  );
  FOR r IN
    WITH RECURSIVE globals AS (
      SELECT array_remove(ARRAY[
        'live locks, wait events, other sessions and whether a concurrent query is the real cause are not in the plan.'::text,
        'operating-system CPU, I/O, memory and filesystem cache state are not in the plan.'::text,
        'statistics freshness and why an estimate is wrong are not in the plan.'::text,
        'parameter values, a generic versus custom plan, and whether this plan is representative are not in the plan.'::text,
        'the query text is not read; the plan is not a SQL parser.'::text,
        'the source server, version, extensions and settings are not known unless the JSON carries them.'::text,
        'trigger, rule and function effects beyond what the plan reports are not shown.'::text,
        'whether running EXPLAIN ANALYZE changed data, and what that execution cost, is not in the plan.'::text,
        CASE WHEN NOT has_actuals
             THEN 'the plan has no actual rows, times or buffers; actual-based causes are not established.'::text END,
        CASE WHEN planning_time IS NULL
             THEN 'planning time was not supplied.'::text END,
        CASE WHEN execution_time IS NULL
             THEN 'execution time was not supplied.'::text END
      ], NULL::text) AS u
    ),
    nodes AS (
      SELECT 0 AS depth, '0'::text AS path, root AS node,
             NULL::text AS parent_path, NULL::text AS parent_type, NULL::jsonb AS parent_node,
             1::numeric AS procs
      UNION ALL
      SELECT n.depth + 1,
             n.path || '.' || (c.ord - 1)::text,
             c.child,
             n.path,
             n.node ->> 'Node Type',
             n.node,
             -- Below a Gather or Gather Merge a node runs in each process (the workers and, usually,
             -- the leader): Actual Total Time is per process and Actual Loops counts the processes.
             CASE WHEN n.node ->> 'Node Type' IN ('Gather', 'Gather Merge')
                  THEN 1 + CASE WHEN jsonb_typeof(n.node -> 'Workers Launched') = 'number'
                                     AND (n.node ->> 'Workers Launched')::numeric > 0
                                THEN (n.node ->> 'Workers Launched')::numeric ELSE 0 END
                  ELSE n.procs END
        FROM nodes n
        CROSS JOIN LATERAL jsonb_array_elements(
          CASE WHEN jsonb_typeof(n.node -> 'Plans') = 'array'
               THEN n.node -> 'Plans' ELSE '[]'::jsonb END
        ) WITH ORDINALITY AS c(child, ord)
    ),
    m AS (
      SELECT n.depth, n.path, n.node,
             n.node ->> 'Node Type' AS node_type,
             nullif(n.node ->> 'Schema', '')::name AS relation_schema,
             nullif(n.node ->> 'Relation Name', '')::name AS relation_name,
             CASE WHEN jsonb_typeof(n.node -> 'Plan Rows') = 'number'
                  THEN (n.node ->> 'Plan Rows')::numeric END AS plan_rows,
             CASE WHEN jsonb_typeof(n.node -> 'Actual Rows') = 'number'
                  THEN (n.node ->> 'Actual Rows')::numeric END AS actual_rows,
             CASE WHEN jsonb_typeof(n.node -> 'Actual Loops') = 'number'
                  THEN (n.node ->> 'Actual Loops')::numeric END AS actual_loops,
             CASE WHEN jsonb_typeof(n.node -> 'Actual Total Time') = 'number'
                  THEN (n.node ->> 'Actual Total Time')::numeric END AS actual_time,
             CASE WHEN jsonb_typeof(n.node -> 'Rows Removed by Filter') = 'number'
                  THEN (n.node ->> 'Rows Removed by Filter')::numeric END AS rows_filter,
             CASE WHEN jsonb_typeof(n.node -> 'Rows Removed by Join Filter') = 'number'
                  THEN (n.node ->> 'Rows Removed by Join Filter')::numeric END AS rows_join_filter,
             CASE WHEN jsonb_typeof(n.node -> 'Shared Hit Blocks') = 'number'
                  THEN (n.node ->> 'Shared Hit Blocks')::numeric END AS shared_hit,
             CASE WHEN jsonb_typeof(n.node -> 'Shared Read Blocks') = 'number'
                  THEN (n.node ->> 'Shared Read Blocks')::numeric END AS shared_read,
             n.node ->> 'Sort Method' AS sort_method,
             n.node ->> 'Sort Space Type' AS sort_space_type,
             CASE WHEN jsonb_typeof(n.node -> 'Sort Space Used') = 'number'
                  THEN (n.node ->> 'Sort Space Used')::numeric END AS sort_space_used,
             CASE WHEN jsonb_typeof(n.node -> 'Hash Batches') = 'number'
                  THEN (n.node ->> 'Hash Batches')::numeric END AS hash_batches,
             CASE WHEN jsonb_typeof(n.node -> 'Lossy Heap Blocks') = 'number'
                  THEN (n.node ->> 'Lossy Heap Blocks')::numeric END AS lossy_heap_blocks,
             CASE WHEN jsonb_typeof(n.node -> 'Workers Planned') = 'number'
                  THEN (n.node ->> 'Workers Planned')::numeric END AS workers_planned,
             CASE WHEN jsonb_typeof(n.node -> 'Workers Launched') = 'number'
                  THEN (n.node ->> 'Workers Launched')::numeric END AS workers_launched,
             CASE WHEN jsonb_typeof(n.node -> 'Heap Fetches') = 'number'
                  THEN (n.node ->> 'Heap Fetches')::numeric END AS heap_fetches,
             n.node ->> 'Parent Relationship' AS parent_relationship,
             n.node ->> 'Subplan Name' AS subplan_name,
             n.node ->> 'Index Name' AS index_name,
             n.parent_path,
             n.parent_type,
             CASE WHEN jsonb_typeof(n.parent_node -> 'Plan Rows') = 'number'
                  THEN (n.parent_node ->> 'Plan Rows')::numeric END AS parent_plan_rows,
             n.procs
        FROM nodes n
    ),
    measured AS (
      SELECT m.*,
             m.actual_rows * m.actual_loops AS actual_total_rows,
             m.actual_time * m.actual_loops AS actual_total_time,
             -- The share is of the plan's elapsed time. Summed over parallel processes the time
             -- would pass 100%, so below a Gather it is divided by the processes that ran the node
             -- (never more than its loops, which is how many took part when the leader did not).
             CASE WHEN root_total > 0 AND m.actual_time IS NOT NULL AND m.actual_loops > 0
                  THEN round(100 * (m.actual_time * m.actual_loops)
                             / least(m.actual_loops, m.procs) / root_total, 2) END AS share,
             CASE WHEN m.shared_hit + m.shared_read > 0
                  THEN m.shared_hit / (m.shared_hit + m.shared_read) END AS cache_hit_ratio,
             coalesce(m.rows_filter, 0) + coalesce(m.rows_join_filter, 0) AS rows_removed,
             CASE
               WHEN m.plan_rows IS NULL OR m.actual_rows IS NULL OR m.actual_loops IS NULL THEN NULL
               WHEN m.plan_rows = 0 AND m.actual_rows * m.actual_loops = 0 THEN NULL
               WHEN m.plan_rows = 0 THEN m.actual_rows * m.actual_loops
               WHEN m.actual_rows * m.actual_loops = 0 THEN m.plan_rows
               ELSE greatest(m.plan_rows, m.actual_rows * m.actual_loops)
                    / least(m.plan_rows, m.actual_rows * m.actual_loops)
             END AS row_factor
        FROM m
    ),
    findings AS (
      -- A row estimate is reported only when the factor is at least 10 and the larger side is at
      -- least 10 rows. The threshold is a fixed product label, not a caller setting.
      SELECT 'row-estimate error'::text AS cause, path, node_type,
             relation_schema, relation_name, share, 'measured'::text AS certainty,
             jsonb_build_object(
               'Plan Rows', plan_rows,
               'Actual Rows', actual_rows,
               'Actual Loops', actual_loops,
               'Actual Rows Total', actual_total_rows,
               'factor', round(row_factor, 2)
             ) AS evidence,
             'ANALYZE the relation, add extended statistics, or rewrite the query'::text AS action,
             'ANALYZE reads a sample; a rewrite changes the query and may change results'::text AS cost,
             g.u || ARRAY['why the estimate is wrong is not established.'::text] AS unknowns,
             row_factor AS magnitude
        FROM measured m CROSS JOIN globals g
       WHERE row_factor >= 10
         AND greatest(plan_rows, actual_total_rows) >= 10
      UNION ALL
      SELECT 'disk sort or hash', path, node_type, relation_schema, relation_name, share, 'measured',
             jsonb_build_object(
               'Sort Method', sort_method,
               'Sort Space Type', sort_space_type,
               'Sort Space Used', sort_space_used,
               'Hash Batches', hash_batches
             ),
             'increase work_mem, reduce rows, or add an index that avoids the sort or hash',
             'memory is taken from the server and concurrency multiplies it',
             g.u,
             coalesce(sort_space_used, 0) + coalesce(hash_batches - 1, 0)
        FROM measured m CROSS JOIN globals g
       WHERE lower(coalesce(sort_method, '')) LIKE 'external%'
          OR sort_space_type = 'Disk'
          OR hash_batches > 1
      UNION ALL
      SELECT 'lossy bitmap', path, node_type, relation_schema, relation_name, share, 'measured',
             jsonb_build_object('Lossy Heap Blocks', lossy_heap_blocks),
             'increase work_mem, use a better index, or use a plain index scan',
             'memory and the risk that the plan chooses the bitmaps differently next time',
             g.u,
             lossy_heap_blocks
        FROM measured m CROSS JOIN globals g
       WHERE lossy_heap_blocks > 0
      UNION ALL
      SELECT 'low cache hit', path, node_type, relation_schema, relation_name, share, 'measured',
             jsonb_build_object(
               'Shared Hit Blocks', shared_hit,
               'Shared Read Blocks', shared_read,
               'hit_ratio', round(cache_hit_ratio, 4)
             ),
             'repeat the query, check storage, or reduce the blocks read with an index',
             'a repeat executes the query and a warm cache may hide the problem',
             g.u || ARRAY['a low hit ratio is a candidate, not a cause by itself.'::text],
             shared_read
        FROM measured m CROSS JOIN globals g
       WHERE shared_hit + shared_read > 0
         AND cache_hit_ratio < 0.90
      UNION ALL
      SELECT 'rows removed by filter', path, node_type, relation_schema, relation_name, share, 'measured',
             jsonb_build_object(
               'Rows Removed by Filter', rows_filter,
               'Rows Removed by Join Filter', rows_join_filter,
               'Rows Removed Total', rows_removed,
               'Actual Rows', actual_rows,
               'Actual Loops', actual_loops
             ),
             'add an index or partial index, rewrite the predicate, or change the join order',
             'an index costs writes and space, and the planner may not use it',
             g.u,
             rows_removed
        FROM measured m CROSS JOIN globals g
       WHERE rows_removed > 0
      UNION ALL
      SELECT 'excessive planning time', 'plan'::text, 'Planning'::text,
             NULL::name, NULL::name,
             round(100 * planning_time / (planning_time + execution_time), 2),
             'measured',
             jsonb_build_object(
               'Planning Time', planning_time,
               'Execution Time', execution_time,
               'planning_share', round(100 * planning_time / (planning_time + execution_time), 2)
             ),
             'use prepared or generic plans, fewer partitions, or a simpler query',
             'plan caching changes behaviour for other parameter values',
             g.u || ARRAY['planning time at or above half of the total is a fixed product label.'::text],
             planning_time
        FROM globals g
       WHERE planning_time IS NOT NULL
         AND execution_time IS NOT NULL
         AND planning_time + execution_time > 0
         AND planning_time >= 0.5 * (planning_time + execution_time)
      UNION ALL
      -- 0.2.0 causes, with fixed labels: JIT at or above 10 percent of the execution time, a step
      -- repeated at least 1000 times, heap fetches at least 100 and at least a tenth of the rows
      -- returned, and a trigger at or above 10 percent of the execution time.
      SELECT 'slow JIT compilation', 'plan'::text, 'JIT'::text, NULL::name, NULL::name,
             CASE WHEN root_total > 0 THEN round(100 * jit_total / root_total, 2) END,
             'measured',
             jsonb_build_object(
               'JIT Functions', jit_functions,
               'JIT Total Time', jit_total,
               'Execution Time', execution_time,
               'jit_share', round(100 * jit_total / execution_time, 2)
             ),
             'raise jit_above_cost, or SET jit = off for queries like this one',
             'long analytic queries can lose the speed-up that JIT gives them',
             g.u || ARRAY['JIT at or above a tenth of the execution time is a fixed product label.'::text],
             jit_total
        FROM globals g
        CROSS JOIN LATERAL (
          SELECT CASE WHEN jsonb_typeof(doc -> 'JIT' -> 'Timing' -> 'Total') = 'number'
                      THEN (doc -> 'JIT' -> 'Timing' ->> 'Total')::numeric END AS jit_total,
                 CASE WHEN jsonb_typeof(doc -> 'JIT' -> 'Functions') = 'number'
                      THEN (doc -> 'JIT' ->> 'Functions')::numeric END AS jit_functions
        ) j
       WHERE execution_time > 0
         AND jit_total >= 0.1 * execution_time
      UNION ALL
      SELECT 'fewer parallel workers than planned', path, node_type, relation_schema, relation_name,
             share, 'measured',
             jsonb_build_object(
               'Workers Planned', workers_planned,
               'Workers Launched', workers_launched
             ),
             'check max_parallel_workers and max_worker_processes against how many parallel queries run at once',
             'more workers take CPU and memory from other sessions',
             g.u || ARRAY['why the workers did not start is not in the plan.'::text],
             workers_planned - workers_launched
        FROM measured m CROSS JOIN globals g
       WHERE node_type IN ('Gather', 'Gather Merge')
         AND workers_launched < workers_planned
      UNION ALL
      SELECT 'repeated inner step', path, node_type, relation_schema, relation_name, share, 'measured',
             jsonb_build_object(
               'Actual Loops', actual_loops,
               'Actual Total Time', actual_time,
               'Actual Total Time All Loops', actual_total_time,
               'Parent Relationship', parent_relationship,
               'Subplan Name', subplan_name,
               'parent_node_path', parent_path,
               'parent_node_type', parent_type
             ),
             CASE WHEN parent_relationship = 'SubPlan'
                  THEN 'rewrite the correlated subquery as a join, or index the column it is correlated on'
                  ELSE 'fix the outer row estimate, or index the inner lookup so each repeat is cheap' END,
             'an index costs writes and space; a rewrite changes the query and may change results',
             g.u || ARRAY['a step repeated at least 1000 times is a fixed product label.'::text],
             actual_loops
        FROM measured m CROSS JOIN globals g
       WHERE actual_loops >= 1000
         AND ((parent_type = 'Nested Loop' AND parent_relationship = 'Inner')
              OR (parent_relationship = 'SubPlan'
                  AND coalesce(subplan_name, '') NOT LIKE 'CTE %'))
      UNION ALL
      SELECT 'index-only scan reading the table', path, node_type, relation_schema, relation_name,
             share, 'measured',
             jsonb_build_object(
               'Heap Fetches', heap_fetches,
               'Actual Rows', actual_rows,
               'Actual Loops', actual_loops,
               'Actual Rows Total', actual_total_rows,
               'Index Name', index_name
             ),
             'VACUUM the table so the visibility map marks its pages all-visible; if it recurs, make autovacuum visit the table more often',
             'VACUUM reads the table and adds I/O; it does not block reads or writes',
             g.u || ARRAY['why the pages are not all-visible is not in the plan.'::text],
             heap_fetches
        FROM measured m CROSS JOIN globals g
       WHERE node_type = 'Index Only Scan'
         AND heap_fetches >= 100
         AND heap_fetches >= 0.1 * coalesce(actual_total_rows, 0)
      UNION ALL
      SELECT 'slow trigger', 'trigger.' || (t.ord - 1)::text, 'Trigger'::text,
             NULL::name, nullif(t.trig ->> 'Relation', '')::name,
             CASE WHEN root_total > 0 THEN round(100 * (t.trig ->> 'Time')::numeric / root_total, 2) END,
             'measured',
             jsonb_build_object(
               'Trigger Name', t.trig ->> 'Trigger Name',
               'Constraint Name', t.trig ->> 'Constraint Name',
               'Relation', t.trig ->> 'Relation',
               'Time', (t.trig ->> 'Time')::numeric,
               'Calls', CASE WHEN jsonb_typeof(t.trig -> 'Calls') = 'number'
                             THEN (t.trig ->> 'Calls')::numeric END,
               'trigger_share', round(100 * (t.trig ->> 'Time')::numeric / execution_time, 2)
             ),
             CASE WHEN t.trig ? 'Constraint Name'
                  THEN 'index the referencing columns of the foreign key, or batch the change'
                  ELSE 'make the trigger function cheaper, or move its work out of the statement' END,
             'an index costs writes and space; changing a trigger changes what the write does',
             g.u || ARRAY['what the trigger does inside is not in the plan; the trigger relation has no schema in the plan.'::text,
                          'a trigger at or above a tenth of the execution time is a fixed product label.'::text],
             (t.trig ->> 'Time')::numeric
        FROM globals g
        CROSS JOIN LATERAL jsonb_array_elements(
          CASE WHEN jsonb_typeof(doc -> 'Triggers') = 'array' THEN doc -> 'Triggers' ELSE '[]'::jsonb END
        ) WITH ORDINALITY AS t(trig, ord)
       WHERE execution_time > 0
         AND jsonb_typeof(t.trig -> 'Time') = 'number'
         AND (t.trig ->> 'Time')::numeric >= 0.1 * execution_time
    ),
    ranked AS (
      SELECT (row_number() OVER (
                ORDER BY share DESC NULLS LAST, magnitude DESC NULLS LAST, cause, path
              ))::int AS rank,
             cause, path, node_type, relation_schema, relation_name, share,
             certainty, evidence, action, cost, unknowns
        FROM findings
       -- A plan without an actuals tree establishes no measured cause, even when a caller
       -- supplies a field such as Sort Method, Lossy Heap Blocks or Rows Removed by Filter.
       WHERE has_actuals
    )
    SELECT rank, cause, path AS node_path, node_type, relation_schema, relation_name,
           share AS node_share, certainty, evidence, action, cost, unknowns,
           'not established'::text AS bloat_state,
           NULL::bigint AS bloat_dead_rows,
           NULL::numeric AS bloat_dead_pct,
           NULL::bigint AS bloat_dead_bytes,
           NULL::text AS bloat_dead_rows_source,
           NULL::text AS bloat_cause,
           NULL::text AS bloat_detail,
           ARRAY[]::text[] AS bloat_unknowns
      FROM ranked
    UNION ALL
    SELECT NULL::int, 'what the plan does not show', NULL::text, NULL::text,
           NULL::name, NULL::name, NULL::numeric, 'not established',
           jsonb_build_object(
             'has_actuals', has_actuals,
             'planning_time', planning_time,
             'execution_time', execution_time
           ),
           NULL::text, NULL::text,
           g.u || ARRAY['no cause is established by the fields in this plan.'::text],
           'not established', NULL::bigint, NULL::numeric, NULL::bigint,
           NULL::text, NULL::text, NULL::text, ARRAY[]::text[]
      FROM globals g
     WHERE NOT EXISTS (SELECT 1 FROM ranked)
     ORDER BY 1 NULLS LAST, 2, 3
  LOOP
    rank := r.rank;
    cause := r.cause;
    node_path := r.node_path;
    node_type := r.node_type;
    relation_schema := r.relation_schema;
    relation_name := r.relation_name;
    node_share := r.node_share;
    certainty := r.certainty;
    evidence := r.evidence;
    action := r.action;
    cost := r.cost;
    unknowns := r.unknowns;
    bloat_state := 'not established';
    bloat_dead_rows := NULL;
    bloat_dead_pct := NULL;
    bloat_dead_bytes := NULL;
    bloat_dead_rows_source := NULL;
    bloat_cause := NULL;
    bloat_detail := NULL;
    bloat_unknowns := ARRAY[]::text[];

    -- The optional sibling is joined only on the caller's explicit same-source assertion. The
    -- basic row is already complete; these fields add local bloat context and never change it.
    IF NOT same_source THEN
      bloat_state := 'not established';
      bloat_unknowns := ARRAY['same_source is false; the supplied plan is not joined to local catalogs without the caller''s assertion.'];
    ELSIF relation_schema IS NULL OR relation_name IS NULL THEN
      bloat_state := 'not established';
      bloat_unknowns := ARRAY['the cause has no relation that can be resolved unambiguously.'];
    ELSE
      SELECT e.extversion, n.nspname
        INTO ext_version, ext_schema
        FROM pg_catalog.pg_extension e
        JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
       WHERE e.extname = 'pg_bloat_cause';

      IF NOT FOUND THEN
        bloat_state := 'not installed';
        bloat_unknowns := ARRAY['pg_bloat_cause is not installed.'];
      ELSIF ext_version !~ '^[0-9]+\.[0-9]+\.[0-9]+$' THEN
        bloat_state := 'not supported';
        bloat_unknowns := ARRAY[format('pg_bloat_cause version %s is not a supported release version.', ext_version)];
      ELSIF string_to_array(ext_version, '.')::int[] < ARRAY[0, 7, 0] THEN
        bloat_state := 'not supported';
        bloat_unknowns := ARRAY[format('pg_bloat_cause %s is older than 0.7.0.', ext_version)];
      ELSE
        BEGIN
          sibling_found := false;
          EXECUTE format(
            'SELECT true, f.dead_rows, f.dead_pct, f.dead_bytes, f.dead_rows_source, '
            'f.cause, f.cause_detail, f.unknowns '
            'FROM %I.bloat_cause_findings() f WHERE f.schemaname = $1 AND f.relname = $2',
            ext_schema
          )
          INTO sibling_found, bloat_dead_rows, bloat_dead_pct, bloat_dead_bytes,
               bloat_dead_rows_source, bloat_cause, bloat_detail, bloat_unknowns
          USING relation_schema, relation_name;

          IF NOT coalesce(sibling_found, false) THEN
            IF EXISTS (
              SELECT 1 FROM pg_catalog.pg_stat_user_tables s
               WHERE s.schemaname = relation_schema
                 AND s.relname = relation_name
            ) THEN
              bloat_state := 'measured';
              bloat_dead_rows := 0;
              bloat_dead_pct := 0;
              bloat_dead_bytes := 0;
              bloat_dead_rows_source := 'inferred';
              bloat_cause := 'none';
              bloat_detail := 'no dead rows; nothing for vacuum to clean';
              bloat_unknowns := ARRAY['zero dead rows inferred from local statistics because pg_bloat_cause omits tables with no dead rows.'];
            ELSE
              bloat_state := 'not established';
              bloat_unknowns := ARRAY[format('pg_bloat_cause has no row for %I.%I.', relation_schema, relation_name)];
            END IF;
          ELSE
            bloat_state := 'measured';
            bloat_unknowns := coalesce(bloat_unknowns, ARRAY[]::text[]);
          END IF;
        EXCEPTION
          WHEN insufficient_privilege THEN
            bloat_state := 'not established';
            bloat_unknowns := ARRAY['the caller has no EXECUTE privilege on bloat_cause_findings().'];
          WHEN undefined_function OR undefined_table THEN
            bloat_state := 'not supported';
            bloat_unknowns := ARRAY['pg_bloat_cause is installed but does not provide the documented reader.'];
          WHEN undefined_column OR datatype_mismatch THEN
            bloat_state := 'not supported';
            bloat_unknowns := ARRAY['pg_bloat_cause is installed but its reader shape is not supported.'];
        END;
      END IF;
    END IF;

    RETURN NEXT;
  END LOOP;
  RETURN;
END
$fn$;

COMMENT ON FUNCTION @extschema@.slow_cause(jsonb, boolean) IS
  'What in this supplied EXPLAIN plan is making the query slow: ranked causes, certainty, evidence, '
  'Act advice, unknowns and optional same-source bloat context. Read-only; never runs the plan and '
  'stores nothing.';

CREATE FUNCTION @extschema@.slow_cause_text(plan jsonb, same_source boolean DEFAULT false)
RETURNS SETOF text
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $fn$
SELECT CASE
         WHEN c.rank IS NULL THEN
           format('not established: %s', array_to_string(c.unknowns, ' '))
         ELSE
           format('%s. %s at %s%s%s; certainty %s; try: %s; cost: %s%s',
                  c.rank,
                  c.cause,
                  coalesce(c.node_type, 'the plan'),
                  CASE WHEN c.relation_name IS NOT NULL AND c.relation_schema IS NOT NULL
                       THEN format(' on %I.%I', c.relation_schema, c.relation_name)
                       WHEN c.relation_name IS NOT NULL
                       THEN format(' on %I', c.relation_name)
                       ELSE '' END,
                  CASE WHEN c.node_share IS NOT NULL
                       THEN format(' (%s%% of the measured time)', c.node_share)
                       ELSE '' END,
                  c.certainty,
                  c.action,
                  c.cost,
                  CASE WHEN cardinality(c.unknowns) = 0 THEN ''
                       ELSE format('; caveats: %s', array_to_string(c.unknowns, ' ')) END)
       END
  FROM @extschema@.slow_cause(plan, same_source) c
 ORDER BY c.rank NULLS LAST, c.cause, c.node_path;
$fn$;

COMMENT ON FUNCTION @extschema@.slow_cause_text(jsonb, boolean) IS
  'The Diagnose rows as short sentences, with certainty and caveats. Read-only; never runs the plan.';


-- Saved analyses (0.2.0). slow_cause() stays a pure reader; slow_cause_save() is the only writer.
--
-- A saved plan can hold literal values from the query (filter and index conditions, parameters in
-- a VERBOSE plan). The plan text therefore sits in its own column of slow_cause_plan, which only the
-- roles an administrator names may read. The findings view slow_cause_findings carries the findings
-- and where each plan came from, but never the plan text, so a monitoring role reads it with a grant
-- on the view alone. slow_cause_prune() clears plan text after a shorter time than it deletes the
-- whole analysis. Nothing here is granted to PUBLIC.

CREATE TABLE @extschema@.slow_cause_plan (
  plan_id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  saved_at        timestamptz NOT NULL DEFAULT pg_catalog.now(),
  saved_by        name NOT NULL DEFAULT CURRENT_USER,
  source          text CHECK (source OPERATOR(pg_catalog.=) ANY (ARRAY['explain', 'log', 'tool', 'other']::pg_catalog.text[])),
  queryid         bigint,
  captured_at     timestamptz,
  label           text,
  same_source     boolean NOT NULL,
  has_actuals     boolean NOT NULL,
  planning_ms     numeric,
  execution_ms    numeric,
  plan            jsonb,
  plan_cleared_at timestamptz,
  plan_shape      text,
  CONSTRAINT slow_cause_plan_text_state CHECK ((plan IS NULL) OPERATOR(pg_catalog.=) (plan_cleared_at IS NOT NULL))
);

COMMENT ON TABLE @extschema@.slow_cause_plan IS
  'One row per plan saved with slow_cause_save(): where it came from, its query id and capture time '
  'when known (empty when not), and the plan text unless it was not kept or has been pruned. The plan '
  'text can hold literal values from the query; grant SELECT on this table only to roles that may '
  'read them.';
COMMENT ON COLUMN @extschema@.slow_cause_plan.source IS
  'Where the plan came from, as the caller said: explain (the caller ran EXPLAIN), log (copied from a '
  'server log such as auto_explain), tool (another monitoring tool) or other. Empty when not said.';
COMMENT ON COLUMN @extschema@.slow_cause_plan.queryid IS
  'The query id given by the caller or carried by the plan (Query Identifier, in a VERBOSE plan with '
  'compute_query_id on). Empty when neither has it; never guessed.';
COMMENT ON COLUMN @extschema@.slow_cause_plan.plan_shape IS
  'The plan''s node tree without values: node type, (strategy, join type), relation and index of '
  'each node, names quoted where needed, children in brackets, Append children sorted. Empty for a '
  'plan deeper than 1,000 levels or larger than 100,000 nodes. Filled from the plan text by a trigger, also '
  'when keep_plan => false, and kept when the text is cleared. Empty for a plan saved before 0.3.0 '
  'whose text was already cleared.';
COMMENT ON COLUMN @extschema@.slow_cause_plan.captured_at IS
  'When the plan was captured, as the caller said. Empty when not said; saved_at is when it was saved.';

CREATE INDEX slow_cause_plan_saved_at_idx ON @extschema@.slow_cause_plan (saved_at);
CREATE INDEX slow_cause_plan_queryid_idx ON @extschema@.slow_cause_plan (queryid)
  WHERE queryid IS NOT NULL;

CREATE TABLE @extschema@.slow_cause_finding (
  plan_id                bigint NOT NULL
                           REFERENCES @extschema@.slow_cause_plan (plan_id) ON DELETE CASCADE,
  ordinal                int NOT NULL,
  rank                   int,
  cause                  text NOT NULL,
  node_path              text,
  node_type              text,
  relation_schema        name,
  relation_name          name,
  node_share             numeric,
  certainty              text NOT NULL,
  evidence               jsonb,
  action                 text,
  cost                   text,
  unknowns               text[],
  bloat_state            text,
  bloat_dead_rows        bigint,
  bloat_dead_pct         numeric,
  bloat_dead_bytes       bigint,
  bloat_dead_rows_source text,
  bloat_cause            text,
  bloat_detail           text,
  bloat_unknowns         text[],
  PRIMARY KEY (plan_id, ordinal)
);

COMMENT ON TABLE @extschema@.slow_cause_finding IS
  'The slow_cause() rows of each saved plan, as they were when it was saved. No plan text.';

-- Plan shapes (0.3.0). A shape is the plan's node tree without values: each node's type, then its
-- strategy and join type in parentheses, its relation and its index, children in brackets. The
-- children of an Append or Merge Append are sorted by their own label, because their order follows
-- partition order, not a plan choice. It holds no literal and no schema (a VERBOSE plan and a plain
-- plan of one statement give the same shape), so it is kept when the plan text is cleared and is
-- shown in the findings view.
--
-- A shape reads back one way only. Node type, strategy and join type are written as they are when
-- every word starts with a capital letter, as PostgreSQL writes them, and quoted otherwise; relation
-- and index names are quoted as identifiers when they need it (quote_ident); a field that is not a
-- JSON string is left out. So a name holding ", " or " [" cannot pass for another node.
--
-- The shape is built in one pass: the nodes are put in pre-order once, sorted by a path key, and the
-- brackets follow from the change in depth between neighbours. A plan deeper than 1,000 levels or
-- larger than 100,000 nodes gets no shape; slow_cause_shapes() counts it as shape unknown.
--
-- The trigger fills plan_shape from the plan text on insert and whenever the plan text is set
-- again, and keeps it when the text is cleared. A saver needs no grant on plan_shape and cannot
-- write it: the trigger overrides any value given with a plan. slow_cause_save(keep_plan => false)
-- inserts the plan with plan_cleared_at set; the trigger takes the shape, then drops the text, so
-- the row holds a shape and no text. A row inserted without plan text (a restore from pg_dump)
-- keeps the shape it carries.

CREATE FUNCTION @extschema@.slow_cause_plan_fill_shape()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_doc   jsonb;
  v_shape text;
  v_nodes bigint;
  v_deep  boolean;
BEGIN
  IF NEW.plan IS NULL THEN
    IF TG_OP = 'UPDATE' THEN
      NEW.plan_shape := OLD.plan_shape;
    END IF;
    RETURN NEW;
  END IF;

  v_doc := CASE WHEN jsonb_typeof(NEW.plan) = 'array' THEN NEW.plan -> 0 ELSE NEW.plan END;
  IF jsonb_typeof(v_doc) = 'object' AND v_doc ? 'Plan' THEN
    v_doc := v_doc -> 'Plan';
  END IF;

  v_shape := NULL;
  IF jsonb_typeof(v_doc) = 'object' AND jsonb_typeof(v_doc -> 'Node Type') = 'string' THEN
    WITH RECURSIVE nodes AS (
      -- key is the pre-order sort key, one element per level, each ending in '/'. Below an Append
      -- or Merge Append an element is the child's label in hex and its position, elsewhere only the
      -- position. Hex digits and '.' sort below '/' under COLLATE "C", so a node's subtree always
      -- follows it and comes before its next sibling.
      SELECT 0 AS depth, ''::text AS key, v_doc AS node,
             concat_ws(' ',
               CASE WHEN jsonb_typeof(v_doc -> 'Node Type') = 'string' THEN
                   CASE WHEN v_doc ->> 'Node Type' ~ '^[A-Z][A-Za-z]*( [A-Z][A-Za-z]*)*$' THEN v_doc ->> 'Node Type'
                        ELSE quote_ident(v_doc ->> 'Node Type') END END,
               '(' || nullif(concat_ws(', ', CASE WHEN jsonb_typeof(v_doc -> 'Strategy') = 'string' THEN
                   CASE WHEN v_doc ->> 'Strategy' ~ '^[A-Z][A-Za-z]*( [A-Z][A-Za-z]*)*$' THEN v_doc ->> 'Strategy'
                        ELSE quote_ident(v_doc ->> 'Strategy') END END, CASE WHEN jsonb_typeof(v_doc -> 'Join Type') = 'string' THEN
                   CASE WHEN v_doc ->> 'Join Type' ~ '^[A-Z][A-Za-z]*( [A-Z][A-Za-z]*)*$' THEN v_doc ->> 'Join Type'
                        ELSE quote_ident(v_doc ->> 'Join Type') END END), '') || ')',
               'on ' || CASE WHEN jsonb_typeof(v_doc -> 'Relation Name') = 'string' THEN quote_ident(v_doc ->> 'Relation Name') END,
               'using ' || CASE WHEN jsonb_typeof(v_doc -> 'Index Name') = 'string' THEN quote_ident(v_doc ->> 'Index Name') END) AS label
      UNION ALL
      SELECT n.depth + 1,
             n.key
               || CASE WHEN n.node ->> 'Node Type' IN ('Append', 'Merge Append')
                       THEN encode(convert_to(c.label, 'UTF8'), 'hex') || '.' ELSE '' END
               || lpad(c.o::text, 6, '0') || '/',
             c.child,
             c.label
        FROM nodes n
        CROSS JOIN LATERAL (
          SELECT x.child, x.o,
                 concat_ws(' ',
               CASE WHEN jsonb_typeof(x.child -> 'Node Type') = 'string' THEN
                   CASE WHEN x.child ->> 'Node Type' ~ '^[A-Z][A-Za-z]*( [A-Z][A-Za-z]*)*$' THEN x.child ->> 'Node Type'
                        ELSE quote_ident(x.child ->> 'Node Type') END END,
               '(' || nullif(concat_ws(', ', CASE WHEN jsonb_typeof(x.child -> 'Strategy') = 'string' THEN
                   CASE WHEN x.child ->> 'Strategy' ~ '^[A-Z][A-Za-z]*( [A-Z][A-Za-z]*)*$' THEN x.child ->> 'Strategy'
                        ELSE quote_ident(x.child ->> 'Strategy') END END, CASE WHEN jsonb_typeof(x.child -> 'Join Type') = 'string' THEN
                   CASE WHEN x.child ->> 'Join Type' ~ '^[A-Z][A-Za-z]*( [A-Z][A-Za-z]*)*$' THEN x.child ->> 'Join Type'
                        ELSE quote_ident(x.child ->> 'Join Type') END END), '') || ')',
               'on ' || CASE WHEN jsonb_typeof(x.child -> 'Relation Name') = 'string' THEN quote_ident(x.child ->> 'Relation Name') END,
               'using ' || CASE WHEN jsonb_typeof(x.child -> 'Index Name') = 'string' THEN quote_ident(x.child ->> 'Index Name') END) AS label
            FROM jsonb_array_elements(
                   CASE WHEN jsonb_typeof(n.node -> 'Plans') = 'array' THEN n.node -> 'Plans' ELSE '[]'::jsonb END
                 ) WITH ORDINALITY AS x(child, o)
           WHERE jsonb_typeof(x.child) = 'object'
        ) c
       WHERE n.depth < 999
    ),
    ordered AS (
      SELECT depth, label, node,
             lag(depth) OVER (ORDER BY key COLLATE "C") AS prev_depth,
             row_number() OVER (ORDER BY key COLLATE "C") AS rn,
             count(*) OVER () AS total
        FROM nodes
    )
    SELECT string_agg(
             CASE WHEN prev_depth IS NULL THEN ''
                  WHEN depth > prev_depth THEN ' ['
                  ELSE repeat(']', prev_depth - depth) || ', ' END
             || label
             || CASE WHEN rn = total THEN repeat(']', depth) ELSE '' END,
             '' ORDER BY rn),
           max(total),
           bool_or(depth = 999 AND jsonb_typeof(node -> 'Plans') = 'array'
                   AND jsonb_array_length(node -> 'Plans') > 0)
      INTO v_shape, v_nodes, v_deep
      FROM ordered;
    IF v_nodes > 100000 OR v_deep THEN
      v_shape := NULL;
    END IF;
  END IF;
  NEW.plan_shape := v_shape;

  IF TG_OP = 'INSERT' AND NEW.plan_cleared_at IS NOT NULL THEN
    NEW.plan := NULL;
  END IF;
  RETURN NEW;
END
$fn$;

COMMENT ON FUNCTION @extschema@.slow_cause_plan_fill_shape() IS
  'Trigger on slow_cause_plan: fills plan_shape from the plan text in one pass, keeps it when the '
  'text is cleared, and drops the text of a row inserted with plan_cleared_at set.';

CREATE TRIGGER slow_cause_plan_shape
  BEFORE INSERT OR UPDATE OF plan ON @extschema@.slow_cause_plan
  FOR EACH ROW EXECUTE FUNCTION @extschema@.slow_cause_plan_fill_shape();

SELECT pg_catalog.pg_extension_config_dump('@extschema@.slow_cause_plan', '');
SELECT pg_catalog.pg_extension_config_dump('@extschema@.slow_cause_finding', '');
SELECT pg_catalog.pg_extension_config_dump('@extschema@.slow_cause_plan_plan_id_seq', '');

CREATE VIEW @extschema@.slow_cause_findings AS
SELECT p.plan_id,
       p.saved_at,
       p.saved_by,
       p.source,
       p.queryid,
       p.captured_at,
       p.label,
       p.same_source,
       p.has_actuals,
       p.planning_ms,
       p.execution_ms,
       p.plan_cleared_at IS NULL AS plan_kept,
       f.ordinal,
       f.rank,
       f.cause,
       f.node_path,
       f.node_type,
       f.relation_schema,
       f.relation_name,
       f.node_share,
       f.certainty,
       f.evidence,
       f.action,
       f.cost,
       f.unknowns,
       f.bloat_state,
       f.bloat_dead_rows,
       f.bloat_dead_pct,
       f.bloat_dead_bytes,
       f.bloat_dead_rows_source,
       f.bloat_cause,
       f.bloat_detail,
       f.bloat_unknowns,
       p.plan_shape
  FROM @extschema@.slow_cause_plan p
  JOIN @extschema@.slow_cause_finding f ON f.plan_id OPERATOR(pg_catalog.=) p.plan_id;

COMMENT ON VIEW @extschema@.slow_cause_findings IS
  'Every finding of every saved plan with where the plan came from, its query id, capture time and '
  'plan shape, but no plan text. A role with SELECT on this view reads it without any grant on the tables.';

CREATE FUNCTION @extschema@.slow_cause_save(
  plan        jsonb,
  source      text DEFAULT NULL,
  queryid     bigint DEFAULT NULL,
  captured_at timestamptz DEFAULT NULL,
  label       text DEFAULT NULL,
  same_source boolean DEFAULT false,
  keep_plan   boolean DEFAULT true
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_doc       jsonb;
  v_root      jsonb;
  v_plan_qid  bigint;
  v_queryid   bigint;
  v_has       boolean;
  v_planning  numeric;
  v_execution numeric;
  v_rows      int;
  v_id        bigint;
BEGIN
  IF source IS NOT NULL AND source NOT IN ('explain', 'log', 'tool', 'other') THEN
    RAISE EXCEPTION 'slow_cause_save: source must be explain, log, tool, other or null, not %', source
      USING ERRCODE = '22023';
  END IF;
  IF same_source IS NULL OR keep_plan IS NULL THEN
    RAISE EXCEPTION 'slow_cause_save: same_source and keep_plan must not be null' USING ERRCODE = '22023';
  END IF;
  IF captured_at > pg_catalog.now() + interval '5 minutes' THEN
    RAISE EXCEPTION 'slow_cause_save: captured_at % is in the future', captured_at
      USING ERRCODE = '22023';
  END IF;

  -- slow_cause() validates the plan and raises "not a plan" (22023) on anything it would not rank.
  SELECT count(*)::int INTO v_rows FROM @extschema@.slow_cause(plan, false);

  v_doc := CASE WHEN jsonb_typeof(plan) = 'array' THEN plan -> 0 ELSE plan END;
  IF v_doc ? 'Plan' THEN
    v_root := v_doc -> 'Plan';
  ELSE
    v_root := v_doc;
    v_doc := jsonb_build_object('Plan', v_doc);
  END IF;
  v_has := v_root ? 'Actual Total Time' AND v_root ? 'Actual Rows' AND v_root ? 'Actual Loops';
  v_planning := CASE WHEN jsonb_typeof(v_doc -> 'Planning Time') = 'number'
                     THEN (v_doc ->> 'Planning Time')::numeric END;
  v_execution := CASE WHEN jsonb_typeof(v_doc -> 'Execution Time') = 'number'
                      THEN (v_doc ->> 'Execution Time')::numeric END;

  -- The query id comes from the caller or from the plan itself, never from a guess. A plan made with
  -- EXPLAIN VERBOSE and compute_query_id on carries it as Query Identifier.
  -- The plan is always inserted; with keep_plan => false plan_cleared_at is set and the shape
  -- trigger drops the text after taking the shape, so the text is never stored.
  IF v_doc ? 'Query Identifier' THEN
    IF jsonb_typeof(v_doc -> 'Query Identifier') <> 'number'
       OR (v_doc ->> 'Query Identifier') !~ '^-?[0-9]{1,19}$'
       OR (v_doc ->> 'Query Identifier')::numeric NOT BETWEEN -9223372036854775808 AND 9223372036854775807 THEN
      RAISE EXCEPTION 'not a plan: Query Identifier is not an integer' USING ERRCODE = '22023';
    END IF;
    v_plan_qid := (v_doc ->> 'Query Identifier')::bigint;
  END IF;
  IF queryid IS NOT NULL AND v_plan_qid IS NOT NULL AND queryid <> v_plan_qid THEN
    RAISE EXCEPTION 'slow_cause_save: queryid % does not match the plan''s Query Identifier %',
      queryid, v_plan_qid USING ERRCODE = '22023';
  END IF;
  v_queryid := coalesce(queryid, v_plan_qid);

  INSERT INTO @extschema@.slow_cause_plan
         (source, queryid, captured_at, label, same_source, has_actuals,
          planning_ms, execution_ms, plan, plan_cleared_at)
  VALUES (source, v_queryid, captured_at, label, same_source, v_has,
          v_planning, v_execution,
          plan,
          CASE WHEN keep_plan THEN NULL ELSE pg_catalog.now() END)
  RETURNING plan_id INTO v_id;

  INSERT INTO @extschema@.slow_cause_finding
         (plan_id, ordinal, rank, cause, node_path, node_type, relation_schema, relation_name,
          node_share, certainty, evidence, action, cost, unknowns,
          bloat_state, bloat_dead_rows, bloat_dead_pct, bloat_dead_bytes, bloat_dead_rows_source,
          bloat_cause, bloat_detail, bloat_unknowns)
  SELECT v_id, (row_number() OVER ())::int,
         c.rank, c.cause, c.node_path, c.node_type, c.relation_schema, c.relation_name,
         c.node_share, c.certainty, c.evidence, c.action, c.cost, c.unknowns,
         c.bloat_state, c.bloat_dead_rows, c.bloat_dead_pct, c.bloat_dead_bytes,
         c.bloat_dead_rows_source, c.bloat_cause, c.bloat_detail, c.bloat_unknowns
    FROM @extschema@.slow_cause(plan, same_source) c;

  RETURN v_id;
END
$fn$;

COMMENT ON FUNCTION @extschema@.slow_cause_save(jsonb, text, bigint, timestamptz, text, boolean, boolean) IS
  'Analyse a supplied plan with slow_cause() and save the plan and its findings; returns the plan_id. '
  'source, queryid and captured_at are stored as given and stay empty when unknown; a VERBOSE plan''s '
  'Query Identifier fills queryid. keep_plan => false saves the findings and the plan shape without '
  'the plan text.';

CREATE FUNCTION @extschema@.slow_cause_prune(
  older_than           interval DEFAULT '180 days',
  plan_text_older_than interval DEFAULT '7 days'
)
RETURNS TABLE (
  analyses_deleted   bigint,
  plan_texts_cleared bigint
)
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_deleted bigint;
  v_cleared bigint;
BEGIN
  IF older_than IS NULL OR older_than < interval '0'
     OR plan_text_older_than IS NULL OR plan_text_older_than < interval '0' THEN
    RAISE EXCEPTION 'slow_cause_prune: both intervals must be zero or greater' USING ERRCODE = '22023';
  END IF;
  DELETE FROM @extschema@.slow_cause_plan
   WHERE saved_at < pg_catalog.now() - older_than;
  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  UPDATE @extschema@.slow_cause_plan
     SET plan = NULL, plan_cleared_at = pg_catalog.now()
   WHERE saved_at < pg_catalog.now() - plan_text_older_than
     AND plan_cleared_at IS NULL;
  GET DIAGNOSTICS v_cleared = ROW_COUNT;
  RETURN QUERY SELECT v_deleted, v_cleared;
END
$fn$;

COMMENT ON FUNCTION @extschema@.slow_cause_prune(interval, interval) IS
  'Delete saved analyses older than older_than (default 180 days, their findings with them) and clear '
  'the plan text of analyses older than plan_text_older_than (default 7 days), keeping their findings '
  'and plan shape. '
  'Returns the counts. Nothing calls it on its own; schedule it.';

CREATE FUNCTION @extschema@.slow_cause_repeats(since interval DEFAULT '30 days')
RETURNS TABLE (
  cause            text,
  relation_schema  name,
  relation_name    name,
  analyses         bigint,
  findings         bigint,
  queries          bigint,
  without_queryid  bigint,
  from_logs        bigint,
  worst_share      numeric,
  first_saved_at   timestamptz,
  last_saved_at    timestamptz
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $fn$
SELECT f.cause,
       f.relation_schema,
       f.relation_name,
       count(DISTINCT f.plan_id),
       count(*),
       count(DISTINCT f.queryid),
       count(DISTINCT f.plan_id) FILTER (WHERE f.queryid IS NULL),
       count(DISTINCT f.plan_id) FILTER (WHERE f.source = 'log'),
       max(f.node_share),
       min(f.saved_at),
       max(f.saved_at)
  FROM @extschema@.slow_cause_findings f
 WHERE f.rank IS NOT NULL
   AND f.saved_at >= pg_catalog.now() - since
 GROUP BY f.cause, f.relation_schema, f.relation_name
 ORDER BY 4 DESC, 5 DESC, 9 DESC NULLS LAST, 1, 2 NULLS FIRST, 3 NULLS FIRST;
$fn$;

COMMENT ON FUNCTION @extschema@.slow_cause_repeats(interval) IS
  'Repeat offenders: one row per cause and relation across the analyses saved in the window, with how '
  'many analyses, findings and distinct query ids, how many came from logs, and the worst share. '
  'Reads slow_cause_findings only; no plan text.';

CREATE FUNCTION @extschema@.slow_cause_shapes(since interval DEFAULT '30 days', only_several boolean DEFAULT true)
RETURNS TABLE (
  queryid             bigint,
  has_actuals         boolean,
  plan_shape          text,
  shapes_seen         bigint,
  analyses            bigint,
  from_logs           bigint,
  median_execution_ms numeric,
  worst_execution_ms  numeric,
  first_saved_at      timestamptz,
  last_saved_at       timestamptz,
  note                text
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $fn$
WITH p AS (
  SELECT DISTINCT f.plan_id, f.queryid, f.has_actuals, f.plan_shape, f.source, f.execution_ms, f.saved_at
    FROM @extschema@.slow_cause_findings f
   WHERE f.saved_at >= pg_catalog.now() - since
),
g AS (
  SELECT p.queryid, p.has_actuals, p.plan_shape,
         count(*) AS analyses,
         count(*) FILTER (WHERE p.source = 'log') AS from_logs,
         round(percentile_cont(0.5) WITHIN GROUP (ORDER BY p.execution_ms)::numeric, 3) AS median_ms,
         max(p.execution_ms) AS worst_ms,
         min(p.saved_at) AS first_at,
         max(p.saved_at) AS last_at
    FROM p
   WHERE p.queryid IS NOT NULL AND p.plan_shape IS NOT NULL
   GROUP BY p.queryid, p.has_actuals, p.plan_shape
),
s AS (
  SELECT g.*, count(*) OVER (PARTITION BY g.queryid, g.has_actuals) AS seen
    FROM g
)
SELECT s.queryid, s.has_actuals, s.plan_shape, s.seen, s.analyses, s.from_logs,
       s.median_ms, s.worst_ms, s.first_at, s.last_at, NULL::text
  FROM s
 WHERE NOT only_several OR s.seen > 1
UNION ALL
SELECT NULL::bigint, NULL::boolean, NULL::text, NULL::bigint, count(*), count(*) FILTER (WHERE p.source = 'log'),
       NULL::numeric, NULL::numeric, min(p.saved_at), max(p.saved_at),
       CASE WHEN p.queryid IS NULL THEN 'no query id' ELSE 'shape unknown' END
  FROM p
 WHERE p.queryid IS NULL OR p.plan_shape IS NULL
 GROUP BY 11
 ORDER BY 11 NULLS FIRST, 1, 2 DESC, 9, 3;
$fn$;

COMMENT ON FUNCTION @extschema@.slow_cause_shapes(interval, boolean) IS
  'Plan shapes per statement: one row per query id, kind of plan (with actual timings or estimates '
  'only) and shape across the analyses saved in the window, by default only for statements seen '
  'with more than one shape of the same kind. Several shapes are often normal (skewed values, '
  'partitions). Two closing rows count the analyses that cannot be grouped: no query id, or no '
  'shape. Reads slow_cause_findings only; no plan text.';

-- Plan comparison (0.2.0). Nodes are matched in plan order by kind and target: node type, strategy,
-- relation and join type.
-- The longest common run of keys is matched first; in a gap between two matches a before node is
-- then paired with the next unmatched after node of the same type (an index scan that changed
-- index, a scan that moved to another table), and anything left is removed or added.

CREATE FUNCTION @extschema@.slow_cause_compare(before jsonb, after jsonb)
RETURNS TABLE (
  step             int,
  change           text,
  node_type        text,
  relation_schema  name,
  relation_name    name,
  before_node_path text,
  after_node_path  text,
  before_ms        numeric,
  after_ms         numeric,
  time_change      text,
  before_total_ms  numeric,
  after_total_ms   numeric,
  before_rows      numeric,
  after_rows       numeric,
  before_plan_rows numeric,
  after_plan_rows  numeric,
  before_loops     numeric,
  after_loops      numeric,
  causes_before    text[],
  causes_after     text[]
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  d1       jsonb;
  d2       jsonb;
  c1       jsonb;
  c2       jsonb;
  k1       text[];  k2 text[];
  t1       text[];  t2 text[];
  l1       text[];  l2 text[];
  p1       text[];  p2 text[];
  s1       name[];  s2 name[];
  r1       name[];  r2 name[];
  o1       numeric[]; o2 numeric[];
  x1       numeric[]; x2 numeric[];
  w1       numeric[]; w2 numeric[];
  e1       numeric[]; e2 numeric[];
  q1       numeric[]; q2 numeric[];
  n        int;
  m        int;
  w        int;
  dp       int[];
  i        int;
  j        int;
  k        int;
  hit      int;
  ma       int[] := ARRAY[]::int[];
  mb       int[] := ARRAY[]::int[];
  pa       int[] := ARRAY[]::int[];
  pb       int[] := ARRAY[]::int[];
  ga       int;
  gb       int;
BEGIN
  IF before IS NULL OR after IS NULL THEN
    RAISE EXCEPTION 'slow_cause_compare: both plans are required' USING ERRCODE = '22023';
  END IF;

  -- slow_cause() validates each plan ("not a plan", 22023) and gives the causes per node path.
  SELECT coalesce(jsonb_object_agg(x.p, x.causes), '{}'::jsonb) INTO c1
    FROM (SELECT coalesce(s.node_path, 'plan') AS p, jsonb_agg(s.cause ORDER BY s.rank) AS causes
            FROM @extschema@.slow_cause(before, false) s
           WHERE s.rank IS NOT NULL
           GROUP BY 1) x;
  SELECT coalesce(jsonb_object_agg(x.p, x.causes), '{}'::jsonb) INTO c2
    FROM (SELECT coalesce(s.node_path, 'plan') AS p, jsonb_agg(s.cause ORDER BY s.rank) AS causes
            FROM @extschema@.slow_cause(after, false) s
           WHERE s.rank IS NOT NULL
           GROUP BY 1) x;

  d1 := CASE WHEN jsonb_typeof(before) = 'array' THEN before -> 0 ELSE before END;
  d2 := CASE WHEN jsonb_typeof(after) = 'array' THEN after -> 0 ELSE after END;
  IF NOT (d1 ? 'Plan') THEN d1 := jsonb_build_object('Plan', d1); END IF;
  IF NOT (d2 ? 'Plan') THEN d2 := jsonb_build_object('Plan', d2); END IF;

  -- Flatten both plans in plan order (depth first). A node's own time is its time over all loops
  -- less its children's, never below zero; InitPlan children are not part of it.
  WITH RECURSIVE nodes AS (
    SELECT s.side, ARRAY[0]::int[] AS ord, '0'::text AS path, s.doc -> 'Plan' AS node
      FROM (VALUES (1, d1), (2, d2)) s(side, doc)
    UNION ALL
    SELECT n.side, n.ord || c.o::int, n.path || '.' || (c.o - 1)::text, c.child
      FROM nodes n
      CROSS JOIN LATERAL jsonb_array_elements(
        CASE WHEN jsonb_typeof(n.node -> 'Plans') = 'array' THEN n.node -> 'Plans' ELSE '[]'::jsonb END
      ) WITH ORDINALITY AS c(child, o)
  ),
  f AS (
    SELECT n.side, n.ord, n.path, n.node,
           n.node ->> 'Node Type' AS t,
           concat_ws('|', n.node ->> 'Node Type', coalesce(n.node ->> 'Strategy', ''),
                     coalesce(n.node ->> 'Relation Name', ''), coalesce(n.node ->> 'Join Type', '')) AS key,
           CASE
             WHEN n.node ->> 'Node Type' = 'Aggregate' AND n.node ->> 'Strategy' = 'Hashed' THEN 'HashAggregate'
             WHEN n.node ->> 'Node Type' = 'Aggregate' AND n.node ->> 'Strategy' = 'Sorted' THEN 'GroupAggregate'
             WHEN n.node ->> 'Node Type' = 'Aggregate' AND n.node ->> 'Strategy' = 'Mixed' THEN 'MixedAggregate'
             WHEN n.node ->> 'Node Type' = 'SetOp' AND n.node ->> 'Strategy' = 'Hashed' THEN 'HashSetOp'
             ELSE n.node ->> 'Node Type'
           END AS base_label,
           nullif(n.node ->> 'Schema', '')::name AS sch,
           nullif(n.node ->> 'Relation Name', '')::name AS rel,
           CASE WHEN jsonb_typeof(n.node -> 'Actual Total Time') = 'number'
                     AND jsonb_typeof(n.node -> 'Actual Loops') = 'number'
                THEN (n.node ->> 'Actual Total Time')::numeric * (n.node ->> 'Actual Loops')::numeric END AS total,
           CASE WHEN jsonb_typeof(n.node -> 'Actual Rows') = 'number'
                     AND jsonb_typeof(n.node -> 'Actual Loops') = 'number'
                THEN (n.node ->> 'Actual Rows')::numeric * (n.node ->> 'Actual Loops')::numeric END AS arows,
           CASE WHEN jsonb_typeof(n.node -> 'Plan Rows') = 'number'
                THEN (n.node ->> 'Plan Rows')::numeric END AS prows,
           CASE WHEN jsonb_typeof(n.node -> 'Actual Loops') = 'number'
                THEN (n.node ->> 'Actual Loops')::numeric END AS loops
      FROM nodes n
  ),
  labelled AS (
    SELECT f.*,
           CASE WHEN f.node ->> 'Partial Mode' IN ('Partial', 'Finalize')
                THEN (f.node ->> 'Partial Mode') || ' ' ELSE '' END
           || CASE
                WHEN coalesce(f.node ->> 'Join Type', 'Inner') <> 'Inner' AND f.base_label = 'Nested Loop'
                  THEN 'Nested Loop ' || (f.node ->> 'Join Type') || ' Join'
                WHEN coalesce(f.node ->> 'Join Type', 'Inner') <> 'Inner' AND f.base_label IN ('Hash Join', 'Merge Join')
                  THEN replace(f.base_label, ' Join', ' ' || (f.node ->> 'Join Type') || ' Join')
                ELSE f.base_label
              END AS label
      FROM f
  ),
  own AS (
    SELECT l.*,
           CASE WHEN l.total IS NULL THEN NULL
                ELSE round(greatest(0, l.total - coalesce((
                  SELECT sum(c.total) FROM labelled c
                   WHERE c.side = l.side
                     AND cardinality(c.ord) = cardinality(l.ord) + 1
                     AND c.ord[1:cardinality(l.ord)] = l.ord
                     AND coalesce(c.node ->> 'Parent Relationship', '') <> 'InitPlan'), 0)), 3)
           END AS own_ms
      FROM labelled l
  )
  SELECT array_agg(o.key ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.key ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(o.t ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.t ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(o.label ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.label ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(o.path ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.path ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(o.sch ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.sch ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(o.rel ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.rel ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(o.own_ms ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.own_ms ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(round(o.total, 3) ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(round(o.total, 3) ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(o.arows ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.arows ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(o.prows ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.prows ORDER BY o.ord) FILTER (WHERE o.side = 2),
         array_agg(o.loops ORDER BY o.ord) FILTER (WHERE o.side = 1),
         array_agg(o.loops ORDER BY o.ord) FILTER (WHERE o.side = 2)
    INTO k1, k2, t1, t2, l1, l2, p1, p2, s1, s2, r1, r2, o1, o2, x1, x2, w1, w2, e1, e2, q1, q2
    FROM own o;

  n := cardinality(k1);
  m := cardinality(k2);
  IF n::bigint * m::bigint > 1000000 THEN
    RAISE EXCEPTION 'slow_cause_compare: the plans have % and % nodes; at most a million node pairs are compared', n, m
      USING ERRCODE = '54000';
  END IF;

  -- Longest common subsequence of the keys, filled from the end so the walk reads forwards.
  w := m + 1;
  dp := array_fill(0, ARRAY[(n + 1) * w]);
  FOR i IN REVERSE n .. 1 LOOP
    FOR j IN REVERSE m .. 1 LOOP
      IF k1[i] = k2[j] THEN
        dp[(i - 1) * w + j] := dp[i * w + j + 1] + 1;
      ELSE
        dp[(i - 1) * w + j] := greatest(dp[i * w + j], dp[(i - 1) * w + j + 1]);
      END IF;
    END LOOP;
  END LOOP;
  i := 1; j := 1;
  WHILE i <= n AND j <= m LOOP
    IF k1[i] = k2[j] THEN
      ma := ma || i; mb := mb || j;
      i := i + 1; j := j + 1;
    ELSIF dp[i * w + j] >= dp[(i - 1) * w + j + 1] THEN
      i := i + 1;
    ELSE
      j := j + 1;
    END IF;
  END LOOP;
  -- A match past both ends closes the last gap.
  ma := ma || (n + 1); mb := mb || (m + 1);

  -- Walk the gaps and matches into one ordered list of pairs (before index, after index).
  ga := 1; gb := 1;
  FOR k IN 1 .. cardinality(ma) LOOP
    j := gb;
    FOR i IN ga .. ma[k] - 1 LOOP
      hit := j;
      WHILE hit <= mb[k] - 1 AND t2[hit] IS DISTINCT FROM t1[i] LOOP
        hit := hit + 1;
      END LOOP;
      IF hit > mb[k] - 1 THEN
        pa := pa || i; pb := pb || NULL::int;
      ELSE
        WHILE j < hit LOOP
          pa := pa || NULL::int; pb := pb || j;
          j := j + 1;
        END LOOP;
        pa := pa || i; pb := pb || hit;
        j := hit + 1;
      END IF;
    END LOOP;
    WHILE j <= mb[k] - 1 LOOP
      pa := pa || NULL::int; pb := pb || j;
      j := j + 1;
    END LOOP;
    IF ma[k] <= n THEN
      pa := pa || ma[k]; pb := pb || mb[k];
    END IF;
    ga := ma[k] + 1; gb := mb[k] + 1;
  END LOOP;

  RETURN QUERY
  WITH plan_rows AS (
    SELECT x.o, x.label,
           CASE WHEN jsonb_typeof(d1 -> x.field) = 'number' THEN (d1 ->> x.field)::numeric END AS b_ms,
           CASE WHEN jsonb_typeof(d2 -> x.field) = 'number' THEN (d2 ->> x.field)::numeric END AS a_ms,
           CASE WHEN x.label = 'Execution' THEN
             ARRAY(SELECT e.c FROM jsonb_each(c1) kv
                     CROSS JOIN LATERAL jsonb_array_elements_text(kv.value) WITH ORDINALITY e(c, eo)
                    WHERE kv.key !~ '^[0-9]' ORDER BY kv.key, e.eo)
             ELSE ARRAY[]::text[] END AS cb,
           CASE WHEN x.label = 'Execution' THEN
             ARRAY(SELECT e.c FROM jsonb_each(c2) kv
                     CROSS JOIN LATERAL jsonb_array_elements_text(kv.value) WITH ORDINALITY e(c, eo)
                    WHERE kv.key !~ '^[0-9]' ORDER BY kv.key, e.eo)
             ELSE ARRAY[]::text[] END AS ca
      FROM (VALUES (1, 'Planning', 'Planning Time'), (2, 'Execution', 'Execution Time')) x(o, label, field)
  ),
  all_rows AS (
    SELECT pr.o AS o,
           CASE WHEN pr.b_ms IS NULL AND pr.a_ms IS NULL THEN 'not established'
                WHEN pr.b_ms IS NULL THEN 'added'
                WHEN pr.a_ms IS NULL THEN 'removed'
                ELSE 'same' END AS chg,
           pr.label AS nt, NULL::name AS sch, NULL::name AS rel,
           'plan'::text AS bp, 'plan'::text AS ap,
           pr.b_ms AS bms, pr.a_ms AS ams, pr.b_ms AS btot, pr.a_ms AS atot,
           NULL::numeric AS brows, NULL::numeric AS arows,
           NULL::numeric AS bprows, NULL::numeric AS aprows,
           NULL::numeric AS bloops, NULL::numeric AS aloops,
           pr.cb, pr.ca
      FROM plan_rows pr
    UNION ALL
    SELECT 2 + p.o::int,
           CASE WHEN p.ai IS NULL THEN 'added'
                WHEN p.bi IS NULL THEN 'removed'
                WHEN l1[p.ai] = l2[p.bi] AND k1[p.ai] = k2[p.bi] THEN 'same'
                ELSE 'changed' END,
           coalesce(l2[p.bi], l1[p.ai]),
           coalesce(s2[p.bi], s1[p.ai]),
           coalesce(r2[p.bi], r1[p.ai]),
           p1[p.ai], p2[p.bi],
           o1[p.ai], o2[p.bi], x1[p.ai], x2[p.bi],
           w1[p.ai], w2[p.bi], e1[p.ai], e2[p.bi], q1[p.ai], q2[p.bi],
           coalesce(ARRAY(SELECT jsonb_array_elements_text(c1 -> p1[p.ai])), ARRAY[]::text[]),
           coalesce(ARRAY(SELECT jsonb_array_elements_text(c2 -> p2[p.bi])), ARRAY[]::text[])
      FROM unnest(pa, pb) WITH ORDINALITY AS p(ai, bi, o)
  )
  SELECT ar.o::int, ar.chg, ar.nt, ar.sch, ar.rel, ar.bp, ar.ap, ar.bms, ar.ams,
         -- Below 0.05 ms both ways is tiny; within 10 percent is the same.
         CASE
           WHEN ar.bms IS NULL OR ar.ams IS NULL THEN NULL
           WHEN ar.bms < 0.05 AND ar.ams < 0.05 THEN 'tiny'
           WHEN ar.bms < 0.05 THEN 'after up from ~0'
           WHEN ar.ams < 0.05 THEN 'after down to ~0'
           WHEN ar.ams / ar.bms BETWEEN 0.9 AND 1.1 THEN 'same'
           WHEN ar.ams > ar.bms THEN format('after x%s slower', round(ar.ams / ar.bms, 1))
           ELSE format('after x%s faster', round(ar.bms / ar.ams, 1))
         END,
         ar.btot, ar.atot, ar.brows, ar.arows, ar.bprows, ar.aprows, ar.bloops, ar.aloops,
         ar.cb, ar.ca
    FROM all_rows ar
   ORDER BY ar.o;
END
$fn$;

COMMENT ON FUNCTION @extschema@.slow_cause_compare(jsonb, jsonb) IS
  'What changed between two plans of the same query: planning and execution time, then every node '
  'matched in plan order by type, strategy, relation and join type, with its '
  'own time, rows, loops and the slow_cause() causes on each side. Read-only; never runs a plan.';

CREATE FUNCTION @extschema@.slow_cause_compare(before_plan_id bigint, after_plan_id bigint)
RETURNS TABLE (
  step             int,
  change           text,
  node_type        text,
  relation_schema  name,
  relation_name    name,
  before_node_path text,
  after_node_path  text,
  before_ms        numeric,
  after_ms         numeric,
  time_change      text,
  before_total_ms  numeric,
  after_total_ms   numeric,
  before_rows      numeric,
  after_rows       numeric,
  before_plan_rows numeric,
  after_plan_rows  numeric,
  before_loops     numeric,
  after_loops      numeric,
  causes_before    text[],
  causes_after     text[]
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_before jsonb;
  v_after  jsonb;
  v_found  boolean;
  v_id     bigint;
BEGIN
  FOREACH v_id IN ARRAY ARRAY[before_plan_id, after_plan_id] LOOP
    IF v_id IS NULL THEN
      RAISE EXCEPTION 'slow_cause_compare: both plan ids are required' USING ERRCODE = '22023';
    END IF;
    SELECT true, p.plan INTO v_found, v_before
      FROM @extschema@.slow_cause_plan p WHERE p.plan_id = v_id;
    IF NOT coalesce(v_found, false) THEN
      RAISE EXCEPTION 'slow_cause_compare: no saved plan %', v_id USING ERRCODE = 'P0002';
    ELSIF v_before IS NULL THEN
      RAISE EXCEPTION 'slow_cause_compare: the plan text of saved plan % was not kept or has been pruned', v_id
        USING ERRCODE = 'P0002';
    END IF;
    v_found := NULL;
  END LOOP;
  SELECT p.plan INTO v_before FROM @extschema@.slow_cause_plan p WHERE p.plan_id = before_plan_id;
  SELECT p.plan INTO v_after FROM @extschema@.slow_cause_plan p WHERE p.plan_id = after_plan_id;
  RETURN QUERY SELECT * FROM @extschema@.slow_cause_compare(v_before, v_after);
END
$fn$;

COMMENT ON FUNCTION @extschema@.slow_cause_compare(bigint, bigint) IS
  'slow_cause_compare() for two saved plans, by plan_id. Needs SELECT on slow_cause_plan, which holds '
  'the plan text; refuses a plan whose text was not kept or has been pruned.';

REVOKE ALL ON FUNCTION @extschema@.slow_cause(jsonb, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.slow_cause_text(jsonb, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.slow_cause_save(jsonb, text, bigint, timestamptz, text, boolean, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.slow_cause_prune(interval, interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.slow_cause_repeats(interval) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.slow_cause_shapes(interval, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.slow_cause_plan_fill_shape() FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.slow_cause_compare(jsonb, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.slow_cause_compare(bigint, bigint) FROM PUBLIC;
REVOKE ALL ON TABLE @extschema@.slow_cause_plan FROM PUBLIC;
REVOKE ALL ON TABLE @extschema@.slow_cause_finding FROM PUBLIC;
REVOKE ALL ON TABLE @extschema@.slow_cause_findings FROM PUBLIC;

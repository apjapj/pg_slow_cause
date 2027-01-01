-- pg_slow_cause 0.1.0: Diagnose only.
--
-- v0.1 has no Detect or Review. This script creates no sender, channel, history table or alert
-- state; scripts/check-contract.sh and test/00_install.sql enforce that.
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
      'Hash Batches', 'Lossy Heap Blocks'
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
      SELECT 0 AS depth, '0'::text AS path, root AS node
      UNION ALL
      SELECT n.depth + 1,
             n.path || '.' || (c.ord - 1)::text,
             c.child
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
                  THEN (n.node ->> 'Lossy Heap Blocks')::numeric END AS lossy_heap_blocks
        FROM nodes n
    ),
    measured AS (
      SELECT m.*,
             m.actual_rows * m.actual_loops AS actual_total_rows,
             m.actual_time * m.actual_loops AS actual_total_time,
             CASE WHEN root_total > 0 AND m.actual_time IS NOT NULL
                  THEN round(100 * (m.actual_time * m.actual_loops) / root_total, 2) END AS share,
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
  'Act advice, unknowns and optional same-source bloat context. Read-only; never runs the plan.';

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

REVOKE ALL ON FUNCTION @extschema@.slow_cause(jsonb, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION @extschema@.slow_cause_text(jsonb, boolean) FROM PUBLIC;

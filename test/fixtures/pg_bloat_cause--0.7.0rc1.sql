-- Test-only fixture: the shape and the zero-row omission of pg_bloat_cause 0.7.0.
CREATE FUNCTION @extschema@.bloat_cause_findings(
  min_holder_age interval DEFAULT interval '1 minute',
  min_standby_xid_gap bigint DEFAULT 1000
)
RETURNS TABLE (
  schemaname        name,
  relname           name,
  relid             oid,
  dead_rows         bigint,
  dead_pct          numeric,
  dead_bytes        bigint,
  dead_rows_source  text,
  cause             text,
  cause_detail      text,
  cause_since       timestamptz,
  "then"            text[],
  unknowns          text[]
)
LANGUAGE sql STABLE
AS $fn$
SELECT s.schemaname, s.relname, s.relid,
       CASE WHEN s.relname = 'slow_sib_dead' THEN greatest(s.n_dead_tup, 1)::bigint
            ELSE s.n_dead_tup::bigint END,
       CASE WHEN s.relname = 'slow_sib_dead'
            THEN round(100.0 * greatest(s.n_dead_tup, 1) / nullif(s.n_live_tup + greatest(s.n_dead_tup, 1), 0), 2)
            ELSE round(100.0 * s.n_dead_tup / nullif(s.n_live_tup + s.n_dead_tup, 0), 2) END,
       (CASE WHEN s.relname = 'slow_sib_dead' THEN greatest(s.n_dead_tup, 1) ELSE s.n_dead_tup END * 8)::bigint,
       'estimated'::text,
       'fixture dead rows'::text,
       'fixture row for a table with dead rows'::text,
       NULL::timestamptz,
       ARRAY[]::text[],
       ARRAY['fixture sibling']::text[]
  FROM pg_catalog.pg_stat_user_tables s
 WHERE s.n_dead_tup > 0 OR s.relname = 'slow_sib_dead'
$fn$;

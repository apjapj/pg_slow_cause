-- Test-only fixture: a supported version whose reader raises an unexpected error.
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
LANGUAGE plpgsql
AS $fn$
BEGIN
    RAISE EXCEPTION 'fixture unexpected sibling failure' USING ERRCODE = '22012';
END
$fn$;

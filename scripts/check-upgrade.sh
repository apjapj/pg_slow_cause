#!/usr/bin/env bash
# check-upgrade.sh: prove the upgrade path of pg_slow_cause.
#
# Every released version has an update script to the default version. For each source version
# that pg_extension_update_paths() offers, this script proves that CREATE EXTENSION VERSION
# '<source>' plus ALTER EXTENSION UPDATE leaves the same extension version and the same fingerprint
# as a fresh CREATE EXTENSION: members, routine definitions, ACLs and comments, table columns,
# defaults, constraints and indexes, view definitions, relation ACLs and the tables pg_dump keeps.
# It also proves that CREATE EXTENSION VERSION '<default>' plus ALTER EXTENSION UPDATE is a no-op,
# and that a grant made on 0.1.0's slow_cause() survives the update.
#
# It uses uniquely named scratch databases and removes exactly those, by name, on exit. It never
# drops a database by pattern and never prunes. Needs a role that can CREATE DATABASE and CREATE ROLE.
#
# Usage: ./scripts/check-upgrade.sh
#        PSQL=/path/to/psql ./scripts/check-upgrade.sh
set -euo pipefail
cd "$(dirname "$0")/.."

EXT=pg_slow_cause
PSQL=${PSQL:-psql}
PSQL_BASE=("$PSQL" -X -q -v ON_ERROR_STOP=1 -At)
fresh="slow_upgrade_fresh_$$"
grant_role="slow_upgrade_reader_$$"
updates=()
work=$(mktemp -d)
cleanup() {
    dropdb --if-exists "$fresh" >/dev/null 2>&1 || true
    for d in "${updates[@]}"; do dropdb --if-exists "$d" >/dev/null 2>&1 || true; done
    "${PSQL_BASE[@]}" -d postgres -c "DROP ROLE IF EXISTS $grant_role" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

default=$("${PSQL_BASE[@]}" -d postgres -c \
    "SELECT default_version FROM pg_available_extensions WHERE name = '$EXT'")
[ -n "$default" ] || { echo "check-upgrade: $EXT is not installed on this server" >&2; exit 2; }

sources=$("${PSQL_BASE[@]}" -d postgres -c \
    "SELECT source FROM pg_extension_update_paths('$EXT') WHERE target = '$default' AND source <> target AND path IS NOT NULL ORDER BY source")
echo "available $EXT $default; update paths to it from: ${sources:-none}"
# 0.1.0 is the first public release; every later default version must be reachable from it.
if [ "$default" != "0.1.0" ] && ! printf '%s\n' $sources | grep -qx '0.1.0'; then
    echo "check-upgrade: no update path from the released 0.1.0 to $default" >&2
    exit 1
fi

fingerprint_sql=$(cat <<'SQL'
WITH ext AS (SELECT oid FROM pg_extension WHERE extname = 'pg_slow_cause'),
mem AS (
  SELECT classid, objid FROM pg_depend, ext
   WHERE refclassid = 'pg_extension'::regclass
     AND refobjid = ext.oid AND deptype = 'e'
), rels AS (
  SELECT c.oid, c.relname, c.relkind, c.relacl
    FROM mem m JOIN pg_class c ON m.classid = 'pg_class'::regclass AND m.objid = c.oid
), lines AS (
  SELECT 'member ' || pg_describe_object(classid, objid, 0) AS line FROM mem
  UNION ALL
  SELECT 'routine ' || p.oid::regprocedure || E'\n' || pg_get_functiondef(p.oid)
         || E'\nacl=' || coalesce(p.proacl::text, 'default')
         || E'\ncomment=' || coalesce(obj_description(p.oid, 'pg_proc'), '')
    FROM mem m
    JOIN pg_proc p ON m.classid = 'pg_proc'::regclass AND m.objid = p.oid
  UNION ALL
  SELECT 'relation ' || r.relname || ' kind=' || r.relkind::text
         || ' acl=' || coalesce(r.relacl::text, 'default')
         || ' comment=' || coalesce(obj_description(r.oid, 'pg_class'), '')
         || CASE WHEN r.relkind = 'v' THEN E'\n' || pg_get_viewdef(r.oid) ELSE '' END
    FROM rels r
  UNION ALL
  SELECT 'column ' || r.relname || '.' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod)
         || CASE WHEN a.attnotnull THEN ' not null' ELSE '' END
         || CASE WHEN a.attidentity <> '' THEN ' identity=' || a.attidentity::text ELSE '' END
         || ' default=' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
         || ' acl=' || coalesce(a.attacl::text, 'default')
         || ' comment=' || coalesce(col_description(r.oid, a.attnum), '')
    FROM rels r
    JOIN pg_attribute a ON a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped
    LEFT JOIN pg_attrdef d ON d.adrelid = r.oid AND d.adnum = a.attnum
  UNION ALL
  SELECT 'constraint ' || r.relname || ' ' || co.conname || ' ' || pg_get_constraintdef(co.oid)
    FROM rels r JOIN pg_constraint co ON co.conrelid = r.oid
  UNION ALL
  SELECT 'index ' || pg_get_indexdef(i.indexrelid)
    FROM rels r JOIN pg_index i ON i.indrelid = r.oid
  UNION ALL
  SELECT 'dumped ' || c::regclass::text
    FROM pg_extension e, unnest(e.extconfig) c WHERE e.extname = 'pg_slow_cause'
)
SELECT string_agg(line, E'\n' ORDER BY line) FROM lines;
SQL
)

fingerprint() {
    "${PSQL_BASE[@]}" -d "$1" -c "$fingerprint_sql"
}

createdb "$fresh"
"${PSQL_BASE[@]}" -d "$fresh" -c "CREATE EXTENSION $EXT"
fresh_version=$("${PSQL_BASE[@]}" -d "$fresh" -c \
    "SELECT extversion FROM pg_extension WHERE extname = '$EXT'")
[ "$fresh_version" = "$default" ] || { echo "check-upgrade: fresh version $fresh_version != $default" >&2; exit 1; }
fingerprint "$fresh" > "$work/fresh.fingerprint"

n=0
for source in "$default" $sources; do
    n=$((n + 1))
    db="slow_upgrade_update_$$_$n"
    updates+=("$db")
    createdb "$db"
    "${PSQL_BASE[@]}" -d "$db" -c "CREATE EXTENSION $EXT VERSION '$source'" \
        -c "ALTER EXTENSION $EXT UPDATE"
    got=$("${PSQL_BASE[@]}" -d "$db" -c \
        "SELECT extversion FROM pg_extension WHERE extname = '$EXT'")
    [ "$got" = "$default" ] || { echo "check-upgrade: $source updated to $got, not $default" >&2; exit 1; }
    fingerprint "$db" > "$work/update-$n.fingerprint"
    if diff -u --label "fresh $default" --label "$source + ALTER EXTENSION UPDATE" \
            "$work/fresh.fingerprint" "$work/update-$n.fingerprint"; then
        echo "ok    fresh $default and $source + ALTER EXTENSION UPDATE have identical members"
    else
        echo "FAIL  $source + ALTER EXTENSION UPDATE differs from a fresh $default" >&2
        exit 1
    fi
done

# A grant an administrator made on 0.1.0 must survive the update: CREATE OR REPLACE keeps it.
if printf '%s\n' $sources | grep -qx '0.1.0'; then
    db="slow_upgrade_grant_$$"
    updates+=("$db")
    createdb "$db"
    "${PSQL_BASE[@]}" -d postgres -c "CREATE ROLE $grant_role"
    "${PSQL_BASE[@]}" -d "$db" -c "CREATE EXTENSION $EXT VERSION '0.1.0'" \
        -c "GRANT EXECUTE ON FUNCTION slow_cause(jsonb, boolean), slow_cause_text(jsonb, boolean) TO $grant_role" \
        -c "ALTER EXTENSION $EXT UPDATE"
    kept=$("${PSQL_BASE[@]}" -d "$db" -c \
        "SELECT has_function_privilege('$grant_role', 'slow_cause(jsonb, boolean)', 'EXECUTE')
            AND has_function_privilege('$grant_role', 'slow_cause_text(jsonb, boolean)', 'EXECUTE')
            AND NOT has_function_privilege('$grant_role', 'slow_cause_save(jsonb, text, bigint, timestamptz, text, boolean, boolean)', 'EXECUTE')
            AND NOT has_table_privilege('$grant_role', 'slow_cause_plan', 'SELECT')")
    dropdb --if-exists "$db" >/dev/null 2>&1 || true
    if [ "$kept" = "t" ]; then
        echo "ok    a 0.1.0 grant on the readers survives the update; the new objects are not granted"
    else
        echo "FAIL  the update lost a 0.1.0 grant or granted a new object" >&2
        exit 1
    fi
fi

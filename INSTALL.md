# Installing pg_slow_cause

**For: whoever installs it and whoever grants a monitoring role access to it.**

## Requirements

| | |
|---|---|
| PostgreSQL | **14 or later.** On 13 and earlier `CREATE EXTENSION` refuses and says why. |
| Preloaded libraries | None. Pure SQL, no restart. |
| Privileges to install | A superuser, for `CREATE EXTENSION`. |
| Input | A supplied `EXPLAIN` plan as `jsonb`. The extension never runs the query or reads a log. |

## Install

```bash
pgxn install pg_slow_cause
```

Or from source:

```bash
git clone https://github.com/apjapj/pg_slow_cause.git
cd pg_slow_cause
sudo make install
```

```sql
CREATE EXTENSION pg_slow_cause;
```

The extension files must be on the server. Managed services that do not allow this are not promised.

## Alternative script pair

After `make install`, the same extension can be created or removed with:

```bash
psql -f scripts/sql/install.sql
psql -f scripts/sql/uninstall.sql
```

This is a convenience pair, not a route for managed services that refuse `CREATE EXTENSION`.

## Grants matrix

| Object | Grant | Why | Without it |
|---|---|---|---|
| `CREATE EXTENSION` | superuser | installs the extension files | refused |
| `slow_cause(jsonb, boolean)` | `EXECUTE` to the monitoring role | the caller supplies a plan and reads the ranked rows | refused |
| `slow_cause_text(jsonb, boolean)` | `EXECUTE` to the monitoring role | the same result as text | refused |
| any table | none | v0.1 reads only the supplied `jsonb` | not applicable |
| `pg_read_all_stats` | not needed | no live session or replication view is read | no change |
| `pg_bloat_cause` reader | the caller needs its own `EXECUTE` when `same_source => true` | the optional sibling lookup | the sibling fields are `not established` |

Both functions run with the caller's rights, never `SECURITY DEFINER`. `EXECUTE` is revoked from
`PUBLIC`; grant it to the monitoring role. v0.1 writes no table, has no history or alert table, and
needs no write grant.

## Supplying the plan

`slow_cause()` accepts the full array from `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)`, or the bare
`Plan` object. It rejects null, a scalar, an empty or multi-entry array, and an object that is not a
plan with SQLSTATE `22023`. It reads the numbers as text and does not resolve the plan's objects,
statistics or settings locally.

Use `EXPLAIN (FORMAT JSON)` when actual rows, times or buffers are not available or when running the
query is not safe. The actual-based causes are then `not established`; the tool does not guess a
lower rank.

## Sibling

`same_source => true` asserts that the plan came from the same database and cluster. Only then does
the extension look up `pg_bloat_cause` 0.7.0 or later and join its `bloat_cause_findings()` row for
the plan's relation. The optional fields include `bloat_dead_rows_source`, copied from the sibling's
`dead_rows_source`; an inferred zero for a local relation with no dead rows is marked `inferred`. The
values are `estimated` and `measured` from the sibling, plus `inferred` for the local zero.
Without the assertion the sibling fields are `not established`. The extension does not read a sibling
table and does not change a sibling setting.

## Release checks

```bash
make bench-overhead    # the stated fixture and its self-check
make check-upgrade     # fresh 0.1.0 and ALTER EXTENSION UPDATE agree
make check-uninstall   # DROP EXTENSION and the script pair leave no objects
```

The benchmark uses a temporary 20,000-row external-sort plan; it does not create a permanent table.
The upgrade check uses scratch databases and removes exactly those by name. The uninstall check does
the same.

## Uninstall

```sql
DROP EXTENSION pg_slow_cause;
```

There is no history to lose. `make check-uninstall` proves a clean drop and a clean script pair.

## What it never does

It never runs `EXPLAIN` or the query, never connects to the source database, never reads a log, and
never runs `auto_explain`. `EXPLAIN ANALYZE` executes the query; the caller decides whether that is
safe before supplying the plan.

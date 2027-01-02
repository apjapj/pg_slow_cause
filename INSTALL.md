# Installing pg_slow_cause

**For: whoever installs it and whoever grants a monitoring role access to it.**

## Requirements

| | |
|---|---|
| PostgreSQL | **14 or later.** On 13 and earlier `CREATE EXTENSION` refuses and says why. |
| Preloaded libraries | None. Pure SQL, no restart. |
| Privileges to install | A superuser, for `CREATE EXTENSION`. |
| Input | A supplied `EXPLAIN` plan as `jsonb`. The extension never runs the query or reads a log. |
| Storage | Only plans saved on purpose with `slow_cause_save()`; nothing else writes. |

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

Four roles, all optional; name them as you like. `monitoring` reads the analysis of plans it
supplies and the saved findings, `saver` saves plans, `plan_reader` may read the saved plan text,
and `pruner` runs retention.

| Object | Grant | Why | Without it |
|---|---|---|---|
| `CREATE EXTENSION` | superuser | installs the extension files | refused |
| `slow_cause(jsonb, boolean)`, `slow_cause_text(jsonb, boolean)` | `EXECUTE` to `monitoring` | analyse a supplied plan; stores nothing | refused |
| `slow_cause_compare(jsonb, jsonb)` | `EXECUTE` to `monitoring`, with `slow_cause(jsonb, boolean)` | compare two supplied plans | refused |
| `slow_cause_findings` (view), `slow_cause_repeats(interval)`, `slow_cause_shapes(interval, boolean)` | `SELECT` on the view and `EXECUTE` on the functions to `monitoring` | the saved findings, plan shapes, repeat offenders and shapes per statement, with where each plan came from but no plan text; no grant on the tables is needed | refused |
| `slow_cause_save(jsonb, text, bigint, timestamptz, text, boolean, boolean)` | `EXECUTE` to `saver`, with `slow_cause(jsonb, boolean)` | analyse and save a plan | refused |
| `slow_cause_plan` | to `saver`: `INSERT (source, queryid, captured_at, label, same_source, has_actuals, planning_ms, execution_ms, plan, plan_cleared_at)` and `SELECT (plan_id)` | write the plan row and return its id; `saved_by` and `saved_at` are left out on purpose, so they always take their defaults; `plan_shape` is left out too, because a trigger fills it from the plan | refused |
| `slow_cause_finding` | `INSERT` to `saver` | write the findings | refused |
| `slow_cause_plan` | `SELECT` to `plan_reader` only | the saved plan text, which can hold literal values from queries; also needed by `slow_cause_compare(bigint, bigint)` | plan text and compare by id refused |
| `slow_cause_prune(interval, interval)` | `EXECUTE` to `pruner` | retention | refused |
| `slow_cause_plan` | to `pruner`: `DELETE`, `SELECT (saved_at, plan_cleared_at)` and `UPDATE (plan, plan_cleared_at)` | delete old analyses (their findings go with them) and clear old plan text, without reading it | prune refused |
| `pg_read_all_stats` | not needed | no live session or statistics view is read | no change |
| `pg_bloat_cause` reader | the caller needs its own `EXECUTE` when `same_source => true` | the optional sibling lookup | the sibling fields are `not established` |

For example:

```sql
GRANT EXECUTE ON FUNCTION slow_cause(jsonb, boolean), slow_cause_text(jsonb, boolean),
      slow_cause_compare(jsonb, jsonb), slow_cause_repeats(interval),
      slow_cause_shapes(interval, boolean) TO monitoring;
GRANT SELECT ON slow_cause_findings TO monitoring;

GRANT EXECUTE ON FUNCTION slow_cause(jsonb, boolean),
      slow_cause_save(jsonb, text, bigint, timestamptz, text, boolean, boolean) TO saver;
GRANT INSERT (source, queryid, captured_at, label, same_source, has_actuals, planning_ms,
              execution_ms, plan, plan_cleared_at), SELECT (plan_id) ON slow_cause_plan TO saver;
GRANT INSERT ON slow_cause_finding TO saver;

GRANT EXECUTE ON FUNCTION slow_cause_prune(interval, interval) TO pruner;
GRANT DELETE, SELECT (saved_at, plan_cleared_at), UPDATE (plan, plan_cleared_at)
   ON slow_cause_plan TO pruner;
```

Every function runs with the caller's rights, never `SECURITY DEFINER`, and pins
`search_path = pg_catalog, pg_temp`. Everything is revoked from `PUBLIC`. The view runs with its
owner's rights, like any view, which is what lets `monitoring` read the findings without reading the
plan table; it selects no plan text. A role with direct `INSERT` on the tables can write findings
that `slow_cause_save()` would not have made, so grant the saver role to trusted callers only.

## Saved plans: what they hold and how long

A saved plan keeps the `EXPLAIN` JSON as supplied. Its filter and index conditions can carry literal
values from the query, and a `VERBOSE` plan carries output column expressions. That text sits only
in `slow_cause_plan.plan`. The findings, the view and the repeat counts carry plan fields such as
row counts, times, node types, relation, index and trigger names, and the plan shape (the node
tree with node types, relation and index names and no values; none for a plan deeper than 1,000
levels or larger than 100,000 nodes), but not the plan text. The shape
names every relation and index in the plan, not only those with a finding.

- `slow_cause_save(plan, keep_plan => false)` saves the findings without the plan text.
- `slow_cause_prune(older_than => '180 days', plan_text_older_than => '7 days')` deletes analyses
  older than the first interval and clears the plan text of those older than the second, keeping
  their findings and plan shape. Those are the defaults. Nothing runs it on its own: schedule it, for example
  daily with `pg_cron` as the `pruner` role.
- `pg_dump` dumps both tables, so saved plans travel with a dump. Prune before a dump that leaves
  your control.

Where each plan came from is stored as the caller gives it: `source` is `explain`, `log`, `tool`,
`other` or empty; `queryid` and `captured_at` are empty unless given, except that a `VERBOSE` plan
made with `compute_query_id` on carries its own `Query Identifier`, which fills `queryid` (and a
different `queryid` passed alongside it is refused). Plans taken from server logs are better read by a
log tool; `source = 'log'`, the query id and the capture time let a report skip the plans it already
has from the logs.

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
make check-upgrade     # fresh 0.2.0 and 0.1.0 + ALTER EXTENSION UPDATE agree
make check-uninstall   # DROP EXTENSION and the script pair leave no objects
```

The benchmark uses a temporary 20,000-row external-sort plan; it does not create a permanent table.
The upgrade check uses scratch databases and removes exactly those by name. The uninstall check does
the same.

## Uninstall

```sql
DROP EXTENSION pg_slow_cause;
```

Dropping the extension deletes the saved analyses with it. `make check-uninstall` proves a clean
drop and a clean script pair.

## Update from 0.2.0

```sql
ALTER EXTENSION pg_slow_cause UPDATE TO '0.3.0';
```

`slow_cause()`, `slow_cause_save()` and `slow_cause_prune()` keep their signatures and grants; the
saver and pruner grants above are unchanged. Saved plans whose text is still kept get a plan shape
during the update; plans whose text was already cleared, or saved with `keep_plan => false`, stay
without one and are counted as `shape unknown` by `slow_cause_shapes()`. The default `older_than` of
`slow_cause_prune()` is now 180 days: a scheduled call that passes `older_than` behaves as before,
one that relies on the default keeps text-free analyses longer. Analyses deleted before the update
stay deleted. `node_share` below a parallel `Gather` is now a share of elapsed time, so shares saved
before the update can be higher than the same plan saved after it. `slow_cause_shapes()` is new and
needs the `monitoring` grant above.

## Update from 0.1.0

```sql
ALTER EXTENSION pg_slow_cause UPDATE TO '0.2.0';
```

`slow_cause()` keeps its signature and row shape and gains five causes; existing grants on it and on
`slow_cause_text()` are kept. The new tables, view and functions are revoked from `PUBLIC` and need
the grants above.

## What it never does

It never runs `EXPLAIN` or the query, never connects to the source database, never reads a log, and
never runs `auto_explain`. `EXPLAIN ANALYZE` executes the query; the caller decides whether that is
safe before supplying the plan.

# pg_slow_cause

**What in this plan is making the query slow?**

![Terminal output of pg_slow_cause on PostgreSQL 18: from an EXPLAIN ANALYZE plan, a sort spilled to disk and took 95% of the time, and a sequential scan removed 187,500 rows by filter, each with its evidence and suggested action.](https://github.com/apjapj/pg_incident_watch/raw/main/images/pg_slow_cause.png)

pg_slow_cause reads an `EXPLAIN (FORMAT JSON)` plan that you supply and returns the causes of the
slowness, worst first: the plan node, the evidence from the plan, the node's share of the measured
time, what to try and what that costs. It never runs `EXPLAIN` or the query, never connects to the
database the plan came from, and never reads a log. You can save an analysis to compare plans and
count repeat offenders later; nothing is stored unless you ask.

- PostgreSQL 14 or later. Pure SQL: no `shared_preload_libraries`, no restart.
- Installing needs a superuser for `CREATE EXTENSION`. Every function, table and view is revoked
  from `PUBLIC` until you grant it.
- Status: 0.3.0. Updates from 0.1.0 and 0.2.0 with `ALTER EXTENSION pg_slow_cause UPDATE`.

## Example

A query that filters 200,000 rows down to about 12,000 and sorts them, with `work_mem` set to 64 kB, planned with
`EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` and passed in as `jsonb` (PostgreSQL 18):

```sql
\set plan `cat plan.json`
SELECT rank, cause, node_type, relation_name, node_share, certainty, action
FROM slow_cause(:'plan'::jsonb);
```

```text
 rank |         cause          | node_type | relation_name | node_share | certainty |                                     action
------+------------------------+-----------+---------------+------------+-----------+--------------------------------------------------------------------------------
    1 | disk sort or hash      | Sort      |               |      97.84 | measured  | increase work_mem, reduce rows, or add an index that avoids the sort or hash
    2 | rows removed by filter | Seq Scan  | orders        |      46.27 | measured  | add an index or partial index, rewrite the predicate, or change the join order
(2 rows)
```

Each row also carries the plan evidence as `jsonb` (here `"Sort Method": "external merge"` and
`"Sort Space Used": 632`; for the scan, `"Rows Removed by Filter": 187591`), the cost of the
suggested change, and the `unknowns`: what a plan cannot show, such as locks, other sessions or
whether the parameters were representative. `slow_cause_text(plan)` renders the same rows as
sentences.

## What it reports

- a row estimate off by at least 10 times and at least 10 rows;
- an external sort or a multi-batch hash;
- lossy bitmap heap blocks;
- a shared-cache hit ratio below 90 percent (a candidate, not a cause by itself);
- rows removed by a filter or join filter;
- planning time at or above half of the planning plus execution time;
- JIT compilation taking at least a tenth of the execution time;
- a `Gather` that started fewer parallel workers than it planned;
- a step repeated at least 1,000 times: the inner side of a nested loop, or a correlated subquery;
- an index-only scan that still read the table at least 100 times and for at least a tenth of the
  rows it returned (heap fetches);
- a trigger taking at least a tenth of the execution time, with index advice for a foreign-key
  trigger.

The thresholds are fixed, not settings. Rows are ranked by the node's share of the measured time and
then by the size of the cause; the plan is not reduced to a score. Certainty is `measured` or
`not established`.

A plan without `ANALYZE` has no actual rows, times or buffers, so the measured causes are
`not established`. The result then carries one `what the plan does not show` row, and the text
function starts with `not established:`.

## Save an analysis, compare plans, find repeat offenders

`slow_cause()` stores nothing. When you want to keep an analysis, save it:

```sql
SELECT slow_cause_save(:'plan'::jsonb, source => 'explain', label => 'checkout, slow run');
```

It returns a `plan_id` and stores the plan, its findings and where it came from: `source`
(`explain`, `log`, `tool` or `other`), `queryid` and `captured_at` when you give them. Unknown values
stay empty; a `VERBOSE` plan made with `compute_query_id` on carries its own query id, so save
plans from `EXPLAIN (VERBOSE, ...)` or pass `queryid`: a plan without one cannot be grouped by
statement. Pass
`keep_plan => false` to keep the findings without the plan text, which can hold literal values from
the query.

- `slow_cause_findings` is a view of every saved finding with its plan's source, query id,
  capture time and plan shape, and no plan text. A monitoring role reads it with `SELECT` on the
  view alone. The shape (node types, relations and indexes, no values) is kept after the plan text
  is cleared.
- `slow_cause_shapes(since => '30 days')` lists the statements saved with more than one plan shape:
  one row per query id and shape, with plans that have actual timings kept apart from estimate-only
  plans, how many analyses, how many from logs, and the median and worst execution time of each
  shape. Several shapes are often normal (skewed values, partition pruning). Pass
  `only_several => false` for every shape. No plan text.
- `slow_cause_repeats(since => '30 days')` returns one row per cause and table across the saved
  analyses: how many analyses, findings and distinct query ids, how many came from logs, and the
  worst share. No plan text.
- `slow_cause_compare(before, after)` shows what changed between two plans of the same query, given
  as `jsonb` or as two saved `plan_id`s: planning and execution time, then every node matched in
  plan order by node type, strategy, relation and join type, with its own time, rows, loops and the
  causes found on each side. Nodes only in one plan are `added` or `removed`; a node of the same type
  that moved to another table or strategy in the same place is `changed`.
- `slow_cause_prune()` deletes analyses older than 180 days and clears plan text older than 7 days.
  Nothing runs it for you; schedule it.

When [pg_query_regress](https://github.com/apjapj/pg_query_regress) says a query got slower, its
`query_regress_command(queryid)` prints the `EXPLAIN` to run. Run it with `ANALYZE` (and `BUFFERS`)
where that is safe, save that plan next to an older one for the same query id, and compare them by
`plan_id`; `slow_cause_shapes()` shows whether that query id has been saved with other shapes. Who may read saved plans, and how long they are kept, is in
[INSTALL.md](INSTALL.md#saved-plans-what-they-hold-and-how-long).

## Optional: dead rows from pg_bloat_cause

With `same_source => true`, which says the plan came from this database, and
[pg_bloat_cause](https://github.com/apjapj/pg_bloat_cause) 0.7.0 or later installed in the same
database, each row also gets the dead rows, dead bytes and vacuum cause for the plan's relation. The
`bloat_state` field says `not installed`, `not supported`, `not established` or measured; zero is a
measured value. Without `same_source`, the plan is never joined to local catalogs. pg_bloat_cause is
optional; the report is complete without it.

## Install

From PGXN:

```bash
pgxn install pg_slow_cause
```

Or from source:

```bash
git clone https://github.com/apjapj/pg_slow_cause.git
cd pg_slow_cause
sudo make install
```

Then, in the database where you want it:

```sql
CREATE EXTENSION pg_slow_cause;
GRANT EXECUTE ON FUNCTION slow_cause(jsonb, boolean), slow_cause_text(jsonb, boolean),
      slow_cause_compare(jsonb, jsonb), slow_cause_repeats(interval),
      slow_cause_shapes(interval, boolean) TO monitoring;
GRANT SELECT ON slow_cause_findings TO monitoring;
```

That is the whole grant for a read-only reporting role: findings, shapes and repeat counts, never
plan text. On PostgreSQL 13 and older, `CREATE EXTENSION` refuses with a version error. The grants for saving
and pruning, and the accepted plan shapes, are in [INSTALL.md](INSTALL.md). The design is in [docs/design.md](docs/design.md).

<!-- BEGIN family section: generated from scripts/family.toml by scripts/family-section.py; edit the list, not this text -->
## The family

pg_slow_cause is one of a family of small, pure-SQL PostgreSQL extensions. Each one answers one question and installs on its own. Any combination can share a database. The family at the time of this release:

| Extension | Question it answers |
|---|---|
| [pg_lock_tree](https://github.com/apjapj/pg_lock_tree) | What is stuck right now? |
| [pg_bloat_cause](https://github.com/apjapj/pg_bloat_cause) | What is keeping dead rows from being cleaned up? |
| [pg_limit_runway](https://github.com/apjapj/pg_limit_runway) | Which hard limit will we hit next, and when? |
| [pg_migration_guard](https://github.com/apjapj/pg_migration_guard) | Will this change lock production? |
| [pg_config_risk](https://github.com/apjapj/pg_config_risk) | Which setting is putting my data at risk? |
| [pg_query_regress](https://github.com/apjapj/pg_query_regress) | What got slower since yesterday? |
| [pg_index_waste](https://github.com/apjapj/pg_index_waste) | Which indexes cost more than they give? |
| **pg_slow_cause** (this extension) | What in this plan is making the query slow? |
| [pg_wal_pressure](https://github.com/apjapj/pg_wal_pressure) | Why is WAL piling up? |
| [pg_lag_cause](https://github.com/apjapj/pg_lag_cause) | Why is the standby behind? |
| [pg_upgrade_ready](https://github.com/apjapj/pg_upgrade_ready) | What will break when I upgrade? |
| [pg_privilege_drift](https://github.com/apjapj/pg_privilege_drift) | Who can do more than they should? |
| [pg_connection_cause](https://github.com/apjapj/pg_connection_cause) | Who is using all the connections? |
| [pg_corruption_scope](https://github.com/apjapj/pg_corruption_scope) | What is damaged, and how far does it go? |

The current list, the shared alert format and the reference listener are in [pg_incident_watch](https://github.com/apjapj/pg_incident_watch). That repository also has the script that installs the extensions together in one database and runs their tests.
<!-- END family section -->

## Development

```bash
make lint              # database-free checks
make prove             # pgTAP, against a database with the extension installed
make scenarios         # the recorded sorts and filters, printed as an operator sees them
make check-upgrade     # fresh install and ALTER EXTENSION UPDATE agree
make check-uninstall   # DROP EXTENSION and the script pair leave no objects
```

Each recorded defect in `defects/` is re-applied by `scripts/check-defects.sh` to prove that the test
which caught it still fails.

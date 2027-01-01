# pg_slow_cause changes

## 0.3.0 (2027-01-01)

Abstract: "What in this plan is making the query slow?"

- Plan shapes: `slow_cause_plan.plan_shape` holds each saved plan's node tree without values (node
  type, strategy and join type in parentheses, relation and index per node, children in brackets,
  `Append` children sorted), for example
  `Aggregate (Plain) [Hash Join (Inner) [Seq Scan on orders, Hash [Index Scan on "Users" using users_pkey]]]`.
  Names are quoted where needed, so one shape string stands for one plan tree. The shape is built
  in one pass (a 10,000-node `Append` in about 0.1 s); a plan deeper than 1,000 levels or larger than
  100,000 nodes gets none. A trigger fills it from the plan text, also with `keep_plan => false`, and keeps it when
  `slow_cause_prune()` clears the text. No schema, so a `VERBOSE` and a plain plan of one statement
  match. The saver needs no new grant and cannot write it. `slow_cause_findings` shows it as its
  last column.
- `slow_cause_shapes(since, only_several)`: the shapes saved per query id, with plans that have
  actual timings kept apart from estimate-only plans, the analyses, plans from logs, median and
  worst execution time of each shape, and closing rows counting analyses with no query id or no
  shape. By default only statements seen with more than one shape of the same kind. Several shapes
  are often normal (skewed values, partition pruning); the rows say which, not why.
- `slow_cause_prune()` keeps its signature; the default `older_than` is now 180 days (was 30). After
  the 7 days of plan text an analysis holds no literal values, so it is kept longer by default.
- Privacy: a scheduled `slow_cause_prune()` that passes no `older_than` now keeps findings, labels
  and plan shapes for 180 days instead of 30. Pass `older_than => '30 days'` to keep the old
  retention.
- Fixed: `node_share` below a `Gather` or `Gather Merge` was time times loops summed over the
  parallel processes and could pass 100% (seen at 137 to 144% on PostgreSQL 16). It
  is now divided by the processes that ran the node: `Workers Launched` + 1, never more than the
  node's loops.
- Update script from 0.2.0: shapes are filled for saved plans whose text is still kept; plans whose
  text was cleared or never kept stay without a shape. Prune calls that pass `older_than` behave as
  before; calls that rely on the default now keep text-free analyses for 180 days.
- Four recorded defects: `shape-lost-on-prune`, `parallel-share-summed`, `shape-names-unquoted` and
  `shape-size-uncapped`.

## 0.2.0 (2026-12-31)

Abstract: "What in this plan is making the query slow?"

- Five more causes from the same plan, each with evidence, action, cost and unknowns:
  `slow JIT compilation` (JIT total at least a tenth of the execution time),
  `fewer parallel workers than planned` (a `Gather` or `Gather Merge` that launched fewer),
  `repeated inner step` (the inner side of a nested loop, or a correlated subquery, run at least
  1,000 times), `index-only scan reading the table` (at least 100 heap fetches and at least a tenth
  of the rows returned) and `slow trigger` (at least a tenth of the execution time; a foreign-key
  trigger gets index advice). `JIT`, `Triggers`, `Workers Planned`, `Workers Launched` and
  `Heap Fetches` are validated like the other fields; a malformed value is "not a plan" (22023).
- Saved analyses: `slow_cause_save()` analyses a plan and stores it, its findings and where it came
  from (`source`, `queryid`, `captured_at`; empty when unknown, never guessed; a `VERBOSE` plan's
  `Query Identifier` fills `queryid`). `keep_plan => false` keeps the findings only.
  `slow_cause()` itself still stores nothing.
- `slow_cause_findings`, a view of the saved findings with their source and no plan text, readable
  with a grant on the view alone.
- `slow_cause_prune()`: deletes analyses after 30 days and clears plan text after 7, by default.
- `slow_cause_compare()`: two plans, as `jsonb` or saved `plan_id`s, matched node by node in plan
  order by node type, strategy, relation and join type, with own time, rows, loops and causes on
  each side.
- `slow_cause_repeats()`: one row per cause and table across the saved analyses, with counts and
  no plan text.
- Update script from 0.1.0; existing grants on `slow_cause()` and `slow_cause_text()` are kept. The
  upgrade check now also compares tables, columns, constraints, indexes, the view and what
  `pg_dump` keeps, and checks that a 0.1.0 grant survives.
- Template re-synced: the update-aware contract check, the function `search_path` check, the
  planted-binding check and the release kit's private-name list.

## 0.1.0 (2026-12-28)

The first public release.

- Recorded defects, 2026-12-27: seven fixed bugs have a patch in `defects/` that puts each back,
  and CI requires the test that first caught it to fail again (`scripts/check-defects.sh`).

- Diagnose: `slow_cause(plan, same_source)` and `slow_cause_text(plan, same_source)`.
- Ranked row-estimate, disk sort or hash, lossy bitmap, low cache hit, filter-removed rows and
  excessive planning time, with evidence, node share, certainty, Act advice, cost and unknowns.
- A plan without actuals returns the not-established context row; malformed input is rejected with
  SQLSTATE 22023.
- Optional same-source `pg_bloat_cause` context; `not installed`, `not supported`, `not established`
  or measured, and no local join without the explicit assertion.
- `bloat_dead_rows_source` carries the sibling's source label (`estimated` or `measured`),
  plus `inferred` for a healthy local relation where the zero is derived locally; that relation is
  measured zero, not not-established.
- Malformed `Plans`, non-object children, negative measured fields and partial actuals are
  rejected with SQLSTATE 22023; prerelease or unparseable sibling versions are `not supported`.
- Local CI continues after a failing test, the failure helper keeps its token out of curl
  argv and names the failing job, lint covers scenario scripts, and the lint job reports failure.
- A benchmark with a stated 20,000-row external-sort plan and a self-check; an upgrade
  check for the 0.1.0 fresh/no-op path; and an uninstall check for `DROP EXTENSION` and the script
  pair.
- The sibling exception handler now catches only insufficient privilege, missing
  reader objects, and an unsupported reader shape; unexpected sibling errors propagate. Added the
  supported-version fixture that raises an unexpected error.
- CI: a single native failure-status job covers lint and every install job and names the failed
  jobs; the job containers no longer try to post the status themselves.
- Negative family contract: no `NOTIFY`, no channel, no history or alert table.

Security contact: security@slonik.vip.

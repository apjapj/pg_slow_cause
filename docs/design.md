# pg_slow_cause: design note

**Status: approved on 2026-10-24; v0.1 stages 2, 2.1 and 3 implemented on 2026-10-25/26; first released as 0.1.0.**
**0.2.0 (2026-12-30) adds five causes, saved analyses on request, plan comparison and repeat offenders; still no sampler or alerts.**

**It needs a supplied plan. `auto_explain` only writes to the log. `EXPLAIN ANALYZE` executes the query.**

## The question

**What in this plan is making the query slow?**

The input is an `EXPLAIN` plan as `jsonb`, not a live session. The tool never runs `EXPLAIN`, never
connects to the source database and never reads a log. It parses the plan as data, ranks the causes it
can see, and says what it cannot establish. It is pure SQL, PostgreSQL 14 and later, no restart and no
`shared_preload_libraries`.

The plan is supplied by the caller. It may come from `psql`, a monitoring tool, an `auto_explain` log
the caller has already extracted, or a file. The extension does not extract it. `EXPLAIN ANALYZE`
executes the query, so the caller must decide whether running it is safe; the extension never executes
it. `EXPLAIN` without `ANALYZE` has estimates but no actuals, and the actual-based causes are then not
established. A plan from another server or version is read as text and numbers; its objects, statistics
and settings are not resolved locally.

## Diagnose

`slow_cause(plan jsonb)` returns one row per cause, ranked worst first. It accepts either the full
`EXPLAIN (FORMAT JSON)` array or the `Plan` object. A malformed value, a non-plan JSON document or more
than one plan is rejected as "not a plan"; it is never guessed at. `slow_cause_text(plan jsonb)` renders
the same rows as short sentences.

Each row carries:

- the cause and the node where it was seen;
- the plan fields that prove it and the node's share of total time;
- a **certainty** column: `measured` or `not established`;
- what to try, with its cost and risk;
- the unknowns that stop the claim being stronger.

| Cause | What the plan shows | Certainty | What to try, and what it costs |
|---|---|---|---|
| **Row-estimate error** | `Plan Rows` against `Actual Rows × Actual Loops` at the same node | measured when actuals exist | `ANALYZE` the relation, extended statistics, or a query rewrite; `ANALYZE` reads a sample and changes statistics, a rewrite changes the query |
| **Disk sort or hash** | `Sort Method` external, `Sort Space Type` disk, `Hash Batches` above one | measured | more `work_mem`, fewer rows, or an index that avoids the sort; memory is taken from the server and concurrency multiplies it |
| **Lossy bitmap** | `Lossy Heap Blocks` above zero | measured | more `work_mem`, a better index, or a plain index scan; memory and the risk that the plan chooses the bitmaps differently next time |
| **Low cache hit** | shared hit against shared read blocks | measured ratio; low hit is a candidate, not a cause by itself | repeat the query, check storage, or reduce the blocks read with an index; a repeat executes the query and a warm cache may hide the problem |
| **Rows removed by filter** | `Rows Removed by Filter` on a scan or join | measured | an index or partial index, a predicate rewrite, or a different join order; an index costs writes and space, and the planner may not use it |
| **Excessive planning time** | `Planning Time` against `Execution Time` | measured; "excessive" is a fixed product label | prepared or generic plans, fewer partitions, or a simpler query; plan caching changes behaviour for other parameter values |
| **What the plan does not show** | no field | not established | not a cause row: locks, other sessions, operating-system I/O, cache state, statistics freshness, parameter values, data distribution and the plan's source |

A plan node is only one part of the query. The tool ranks a cause by its measured magnitude and the
node's share of total time, not by a single score. The fixed labels are product rules, not user
thresholds: a row estimate at least 10 times and at least 10 rows away from the actual is labelled an
error, a shared-cache hit below 90 percent is labelled low, and planning time at or above half of the
total is labelled excessive. They are stated in the output and are not configurable in v0.1.

**What the plan does not show, and the tool says so:**

- live locks, wait events, other sessions, or whether a concurrent query is the real cause;
- operating-system CPU, I/O, memory or filesystem cache state;
- whether the statistics are fresh, or why an estimate is wrong;
- parameter values, a generic versus custom plan, or whether this plan is representative;
- the query text unless the caller supplies it; the plan is not a SQL parser;
- the source server, version, extensions or settings, unless the JSON carries them;
- trigger, rule and function effects beyond what the plan reports;
- whether running `EXPLAIN ANALYZE` changed data, and what the execution cost.

`EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` is the input that makes the measured causes possible.
`EXPLAIN (FORMAT JSON)` alone leaves actual rows, buffers and timings out, so those causes are not
established. `auto_explain` is a way to write plans to the log; the extension does not read the log and
does not install or configure `auto_explain`.

## v0.1 is Diagnose only

`slow_cause(plan, same_source)` and `slow_cause_text(plan, same_source)` are the release. The
optional sibling fields and the `same_source` assertion are implemented in stage 2. There is no
`slow_cause_command()`: the plan
often carries only a relation name or alias, not a schema-qualified object the tool can safely act on,
and a printed command that guesses the object is worse than none. The Act column is advice text with
its cost and risk; it never runs. There is no sampler, history table, pruner, notifier or alert state,
and the tool writes nothing.

The v0.1 contract check is **negative**: no `NOTIFY`, no claimed channel, no history table.

Detect and Review are **v0.2**. A plan is a one-shot artifact supplied by a caller, not a standing
condition; a sampler would need a source of plans and a history of query shapes, which is a different
privacy and retention decision. The family's live-lock and table tools already cover the conditions a
plan cannot see. v0.2 may add the alert and review machinery, or a command function where a plan names
a safe object, after v0.1 has proved the diagnosis.

## 0.2.0: saved analyses, comparison, repeat offenders

The 0.1 note above ruled out a sampler and history because a plan is a one-shot artifact and
storing plans is a privacy and retention decision. 0.2.0 keeps that line: nothing collects plans.
A caller who wants to keep an analysis calls `slow_cause_save()`; `slow_cause()` still stores
nothing. That gives a report something to read and a comparison two plans to compare, without a
sampler.

- **What is stored.** `slow_cause_plan` holds one row per saved plan: `source` (`explain`, `log`,
  `tool`, `other` or empty), `queryid` and `captured_at` when the caller gives them (a `VERBOSE`
  plan's own `Query Identifier` fills `queryid`; a different value passed alongside is refused),
  who saved it and when, the plan's planning and execution time, and the plan text unless
  `keep_plan => false`. `slow_cause_finding` holds the `slow_cause()` rows as they were at save time.
  Unknown values stay empty, never guessed. `captured_at` more than five minutes in the future is
  refused.
- **Who reads what.** The plan text can hold literal values from the query, so it is only in
  `slow_cause_plan.plan`. `slow_cause_findings` is a view of the findings and the plan metadata with
  no plan text; as an ordinary view it runs with its owner's rights, so a monitoring role reads it
  with a grant on the view alone. The saver gets column-level `INSERT` that leaves out `saved_by` and
  `saved_at`, so they always take their defaults, and `SELECT (plan_id)` for `RETURNING`; it cannot
  read plan text. The pruner gets `DELETE`, `UPDATE (plan, plan_cleared_at)` and
  `SELECT (saved_at, plan_cleared_at)`; it cannot read plan text either. The cascade from
  `slow_cause_plan` deletes the findings without a grant on `slow_cause_finding`.
- **Retention.** `slow_cause_prune(older_than => '30 days', plan_text_older_than => '7 days')`
  (`older_than` defaults to 180 days from 0.3.0).
  Plan text goes first because the findings are what repeat counts need, and the text is what
  carries literals. Nothing runs it unprompted, as with the family's other prune functions.
  Both tables and the identity sequence are registered with `pg_extension_config_dump`, so a dump
  carries saved plans; the install notes say to prune before a dump that leaves your control.
- **Plans from logs.** A log reader already covers plans from server logs. A report reads
  pg_slow_cause findings for the plans saved here and skips any it already has from the logs, using
  `source = 'log'`, or `queryid` and `captured_at` for a plan copied from a log without a label.
- **Comparison.** `slow_cause_compare(before, after)` takes two plans as `jsonb` or two saved
  `plan_id`s. Each plan is flattened depth first; nodes are matched by the key (node type,
  strategy, relation name, join type) on the longest common subsequence, then, in each gap between
  matches, a before node is paired with the next unmatched after node of the same type (`changed`),
  and the rest are `removed` or `added`. Own time is a node's time over all loops less its
  non-InitPlan children's, clamped at zero; under parallel workers and CTE scans it is approximate,
  as it is in `EXPLAIN` itself. The time change uses fixed bands: below 0.05 ms on both sides is
  `tiny`, within 10 percent is `same`. At most a million node pairs are compared.
- **Repeat offenders.** `slow_cause_repeats(since)` groups the saved findings with a rank by cause,
  schema and relation, with distinct analyses, findings, query ids, analyses without a query id,
  analyses from logs and the worst share. It reads only the view.

The five new causes use fixed labels, like the 0.1 ones: JIT total at or above 10 percent of the
execution time; a `Gather` or `Gather Merge` whose `Workers Launched` is below `Workers Planned`; a
node with at least 1,000 loops on the inner side of a nested loop or under a `SubPlan` (not a CTE);
an `Index Only Scan` with at least 100 heap fetches and at least a tenth of its rows; a trigger at
or above 10 percent of the execution time. JIT `Timing.Generation` is a number before PostgreSQL 17
and an object from 17 (measured on 14, 17 and 19), so only `Timing.Total` is read. A trigger row's
relation has no schema in the plan, so `same_source` never joins it to the sibling.

## 0.3.0: plan shapes

- **Shape.** `slow_cause_plan.plan_shape` is the plan's node tree without values: per node the node
  type, strategy and join type in parentheses, relation name and index name, children in brackets,
  depth first. The children of `Append` and `Merge Append` are sorted by their own label, because
  their order follows partitions, not a plan choice (measured on PostgreSQL 17: a generic plan listed
  the partitions in reverse); children with the same label keep their plan order.
- **One reading only.** Node type, strategy and join type are written as they are when every word
  starts with a capital letter, as PostgreSQL writes them, and quoted otherwise; relation and index
  names go through `quote_ident()`; a field that is not a JSON string is left out. Without that, a
  relation named `a, Seq Scan on b` gave the same shape as two scans (found by the pre-release
  audit).
- **Cost.** The shape is built in one pass: a recursive walk gives each node a pre-order key (below an
  `Append`, the child's label in hex, then its position), one sort by that key, and brackets from the
  depth change between neighbours. Measured on 14 and 19: a 10,000-node `Append` 0.08 s, 20,000 nodes
  0.17 s, a 1,000-level plan 0.17 s (the first version, which rescanned the node list per level, took
  5 s and 3 s). A plan deeper than 1,000 levels or larger than 100,000 nodes gets no shape, which also
  bounds the 0.3.0 update's rewrite of kept plans under its table lock. Schema is
  left out so a `VERBOSE` plan and a plain plan of one statement give one shape. The key is the
  compare key plus the index name; `slow_cause_compare()` still pairs an index swap as `changed`.
- **Filled by a trigger, not by the caller.** A `BEFORE INSERT OR UPDATE OF plan` trigger computes
  the shape from the plan text and keeps the old shape when the text is set to empty. The saver's
  column grant does not include `plan_shape`, so it cannot forge one, and needs no new grant: column
  privileges apply to what the statement names, not to what a trigger sets. `slow_cause_save(keep_plan
  => false)` inserts the plan with `plan_cleared_at` set; the trigger takes the shape and drops the
  text before the row is stored. A row inserted without text (a restore) keeps the shape it carries.
  The trigger function is revoked from `PUBLIC` and cannot be called directly.
- **Shapes per statement.** `slow_cause_shapes(since, only_several)` groups the saved plans in the
  window by query id, by whether the plan has actual timings, and by shape. Estimate-only plans are
  kept apart because a generic plan and a real plan of one statement often differ (measured on 17:
  one query id gave a generic parallel index-only scan, a real index-only scan for a rare value and a
  real parallel sequential scan for a common one). Partition pruning gives one shape per pruned
  partition list. So the function lists shapes seen, not plan changes, and leaves the reason to
  `slow_cause_compare()`. Two closing rows count the analyses it cannot group: no query id, and no
  shape (saved before 0.3.0 with the text already cleared).
- **Retention.** The default `older_than` is 180 days. A third interval for text-free rows would
  duplicate `older_than`, since after `plan_text_older_than` a row holds no text; and adding an
  argument would make a second function beside the old one (calls become ambiguous) or drop it and
  lose its grants (measured on 17). Changing a default with `CREATE OR REPLACE` keeps the grants.
- **Not built: planning statements from pg_stat_statements.** Running `EXPLAIN` on query text other
  roles wrote plans it as the caller: an immutable function with no arguments is folded at plan
  time, and a stable one is called for the selectivity estimate, so its body runs with the caller's
  rights. Measured on 15 and 17: a role with no special rights became superuser when a superuser
  planned its statement; `SET ROLE` was escaped with `set_config('role', 'none', false)` inside the
  function; with a `pg_read_all_data` caller it copied a table it could not read. The statement's
  own role, database and `search_path` are also unknown. pg_slow_cause therefore still never runs
  `EXPLAIN`; plans come from callers and logs.

## Grants

Installing needs a superuser for `CREATE EXTENSION`. The readers are closed to `PUBLIC` and granted
`EXECUTE`; they run with the caller's rights and read only the supplied `jsonb`. No catalog privilege is
needed for the plan itself; if a later version resolves relations, it will say which grant it needs and
will not make one up. Nothing is `SECURITY DEFINER`; v0.1 writes no table and needs no write grant. The 0.2.0 grants for
saving, reading saved findings, reading plan text and pruning are in INSTALL.md.

## The fixture

One scratch PostgreSQL instance per major, 14 to 18 and 19.0 when listed, created for the run with a
unique name and a label and removed by exact name; no shared cluster, no prune. The fixture generates
each plan with `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` and passes the JSON to `slow_cause()`; the
extension never generates or executes a plan.

Cases: a stale or skewed estimate; a low-`work_mem` external sort and a multi-batch hash; a lossy
bitmap heap scan; a filter that removes many rows; a plan with enough partitions or joins to make
planning time material; a cold and a warm cache run; a plan without `ANALYZE`; a malformed or non-plan
JSON; a plan with loops, subplans and CTEs; and a plan carrying unknown fields from another version.
Each case asserts the cause, the certainty and the Act cost, and the no-actuals case asserts
`not established` rather than a lower rank. A second grants leg runs the readers as a role with no
grant (refused) and a role with the reader grant.

## The one risk

**A plan-only diagnosis is mistaken for a live cause.** A plan can show a spill, a bad estimate or a
filter, but not the lock, the other session, the cold cache or the OS that actually made the query slow.
The mitigation is the certainty column, the explicit "what the plan does not show" list, the Act advice
with its cost and risk, and no command or automatic change in v0.1. The tool never says "this is the
cause"; it says what the plan establishes.

## Name check

`pg_slow_cause` is not in the family's reserved list and is not on PGXN as of 2026-10-24. The
internal repository now exists; the name is still free on PGXN. No commercial product name appears in
this note.

## Stages

**v0.1**

1. Skeleton: control file, 0.1.0, install and uninstall scripts, grants matrix, lint, `pgxn.toml`, CI on
   14 to 18 (and 19.0 when listed), and the negative contract check: no `NOTIFY`, no claimed channel,
   no history table.
2. Diagnose: `slow_cause()`, `slow_cause_text()`, the causes, certainty, Act advice, the "not
   established" list; scenarios and a defects suite.
3. Benchmark script with a stated fixture and a self-check; upgrade check; uninstall check; tag v0.1.
   Stage 3 added `scripts/bench-overhead.sh`, `scripts/check-upgrade.sh` and
   `scripts/check-uninstall.sh`; the release tag is not cut by the agent.

**0.2.0**

4. Five more causes, saved analyses on request, the findings view, prune, compare and repeat
   offenders; update script from 0.1.0. Detect, Review and a command function are still not built.

## Out of scope

Executing `EXPLAIN` or the query; reading `auto_explain` logs; connecting to the source database; parsing
or rewriting SQL; collecting plans automatically; live locks, sessions and wait events; operating-system
and storage metrics; plan-regression detection across a workload (pg_query_regress does that;
0.2.0 compares two plans the caller picks); machine
learning; a UI or hosted app; and Detect or Review in v0.1. The extension reads the plan it is given and
says what the plan cannot show.

## What was checked while writing this

The name check above. Stage 2 ran the real-plan suite on PostgreSQL 14 and 18. It covers the
row-estimate, sort, multi-batch hash, filter, planning, cache-hit, lossy and no-actuals cases, the
malformed-input cases and the `same_source` false/true/absent-sibling states. Stage 2.1 added the
real-sibling and inferred-zero checks, and ran them on 14 and 18. Stage 3 ran the full install,
pgTAP, scenarios, upgrade, uninstall and benchmark checks on PostgreSQL 14, 15, 16, 17 and 18, one
major at a time. Stage 3.1 narrowed the sibling exception and ran the full matrix on PostgreSQL 19.0
in a local test image. CI covers 14 and 18 on PostgreSQL runners and 15 to 17 and 19.0 as job
containers; it does not pull a missing image. One native `failure-status` job waits on every lint
and install job and posts a single status naming the jobs that failed.

## Family contract

All objects are prefixed `slow_cause_*`. There is no custom setting; if one is added it is
`slow_cause.<setting>`.

**Optional sibling.** `pg_bloat_cause` may expand the report for the plan's relation. The documented
reader is `bloat_cause_findings()`; it adds the dead rows, dead bytes and the vacuum cause or holder for
that relation. `bloat_dead_rows_source` carries the sibling's own `dead_rows_source`; for the local
inferred zero it is `inferred`. The documented values are `estimated` and `measured` from the sibling,
plus `inferred` for the local zero. The expanded fields are `not installed` when `pg_bloat_cause` is
absent, `not supported` when it is older than 0.7.0 or its version is not an exact numeric release
version, `not established` when the reader's data or the caller's privilege cannot support the claim,
and a measured value otherwise; zero is a measured value, never "absent" or "cannot tell". A local
relation with no dead rows is measured zero even though the sibling omits that table from
`bloat_cause_findings()`. The sibling boundary catches only an unsupported reader shape, a missing
function/table and insufficient privilege; any other sibling error propagates instead of being
relabelled `not established`. The basic plan report is complete and identical without the sibling.

**Same-source assertion.** The expanded fields are joined to the local `pg_bloat_cause` only when the
caller asserts, through an explicit `same_source` argument (default false), that the supplied plan came
from the same database and cluster. Without that assertion the related fields are `not established`;
a plan from another server is never joined to local catalogs. If the plan's relation cannot be resolved
unambiguously, the fields are `not established` too.

Detection is through `pg_extension` by `extname`; the namespace is read from
`pg_extension.extnamespace` joined to `pg_namespace`; the version is `pg_extension.extversion` compared
with 0.7.0. The documented function is called read-only with the caller's rights; no sibling table is
read, nothing is written, and no sibling setting is changed.

Stage 2.1 tests `same_source` false, `same_source` true with no sibling installed, a cause with no
relation, a healthy relation with zero dead rows, a relation with dead rows, `bloat_dead_rows_source`
with values `inferred` and `estimated`, and a prerelease sibling version. The measured cases use a test-only `pg_bloat_cause` 0.7.0 fixture;
the real sibling and an older numeric sibling remain unverified in this pass. The basic rows are
identical, and the expanded fields differ only by state or value. A pair stack entry for
`pg_slow_cause + pg_bloat_cause` is added to the family stack manifest and the coexist run when both are
released.

**Deferred performance note.** Stage 2.1 does not cache the `pg_extension` lookup or relation-level
`bloat_cause_findings()` answers across cause rows. A plan with many relation-bearing causes repeats
those lookups. This is finding 5 from the review and is deferred; no behaviour changes now.

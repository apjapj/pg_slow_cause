# pg_slow_cause changes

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

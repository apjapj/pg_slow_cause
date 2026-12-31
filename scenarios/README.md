# Scenarios

These are the recorded plan questions behind the Diagnose tests, printed as an operator sees them.
They are not assertions; the assertions are in `test/`. Run them with the extension installed and a
superuser connection:

```bash
make scenarios
```

- `s1_causes.sql`: a real external sort and a real filter, showing the ranked causes, certainty,
  node share, Act advice and cost.

The fixture generates its plans with `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)`. That is a fixture
requirement, not a dependency of the extension: the extension receives the JSON and never runs the
plan or the query.

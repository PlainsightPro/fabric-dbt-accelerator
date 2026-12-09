---
name: dbt-testing
description: >
  Use when adding, reviewing, or debugging tests in a dbt project — generic tests
  (not_null, unique, accepted_values, relationships), singular tests, custom
  generic tests in tests/generic/, unit tests with fixtures, source freshness
  thresholds, contracts, and deciding how much coverage each layer needs.
  Applies Plainsight's testing ladder and per-layer coverage matrix.
---

# dbt Testing

Source of truth: [`docs/technical-guidelines/dbt/operations-and-testing.md`](../../../docs/technical-guidelines/dbt/operations-and-testing.md)

## Non-negotiable

**Ship nothing with failing tests.** CI pipelines and scheduled jobs must fail fast on any
broken test. A production deployment without a green `dbt test` (or `dbt build`) is not allowed.

## Aim for a suite that only fails when something is wrong

The goal is not maximum coverage. It is a suite where **a red build means a real
defect**, because that is the only kind of suite people keep acting on.

Two failure modes cost more than the tests save:

- **A test that can never fail** adds build time and review noise while proving
  nothing. A `not_null` on a column a contract already declares `not_null`, or an
  assertion restating a cast, is pure overhead.
- **A test that fails most weeks gets ignored** — and then the one failure that
  mattered gets ignored with it. A `relationships` test against a reference seed
  that legitimately lags the source will fail routinely; that one wants
  `severity: warn`, not an error that trains the team to click past red.

So coverage is deliberately uneven. Spend the budget where a defect is both
likely and expensive:

- **Test hard at bronze**, where the data enters and where you still have one
  model per source table. A bad value caught here never reaches a report.
- **Guard the gold keys and grain**, because that is what report relationships
  and every measure bind to.

| Layer | Core tests |
|---|---|
| Bronze staging | `not_null` + `unique` on the key, `accepted_values` on enums, source `freshness` |
| Silver intermediate | **Minimize.** Only genuinely high-risk models, and mostly during development |
| Silver ADS | Key uniqueness; `relationships` where the model establishes one |
| Gold (dims/facts) | Contracts, key `not_null` + `unique`, `relationships` fact→dim, metric assertions, SCD2 checks |

### What to skip, and why

- **`not_null` on a column that is nullable by design.** It guarantees a
  recurring false alarm. `dim_customer.email` is null for the unknown member and
  for customers who never gave one — that is the data, not a defect.
- **The same constraint at three layers.** Test uniqueness once, at the layer
  that *establishes* the grain. Re-asserting it downstream tests the `select`
  statement in between, which is not where bugs live.
- **Anything a contract already guarantees.** Gold enforces `data_type` and
  `constraints` on every column, so a test asserting a type is redundant. See
  [dbt-column-conventions](../dbt-column-conventions/SKILL.md).
- **A fresh test suite on a pass-through model.** If a silver model only renames
  and re-selects, its parent's tests already cover it.

The one case worth repeating a grain test: an **incremental** model whose parent
is a view. The test is checking the `merge`, which can introduce a duplicate the
parent cannot have — for example after a change to `unique_key`. Scope it to the
incremental window so a partial run does not fail it.

## The testing ladder

**1. Built-in data quality**

- `not_null` + `unique` on the `sk_` key in staging and ADS/Gold — this is what states the
  **grain**. Add them to intermediate models only when the model is genuinely high-risk.
- `relationships` from every `fk_` on a fact to the `sk_` of its dimension. Power BI hides
  referential-integrity violations in a blank row that quietly changes totals; dbt fails
  the build instead.
- `accepted_values` on every enum and status field — this is what catches silent drift.

**2. Business logic, anomaly tests & freshness**

- Reusable custom generic tests go in `tests/generic/`. The project's example is
  `test_non_negative.sql`, applied to the measure columns on `fact_sales` and
  `dim_product`:

  ```sql
  {% test non_negative(model, column_name, tolerance=0) %}
  select {{ column_name }} as offending_value
  from {{ model }}
  where {{ column_name }} < -1 * {{ tolerance }}
  {% endtest %}
  ```

  ```yaml
  - name: unit_price
    tests: [non_negative]
  ```

  Reach for a generic test the moment the same assertion applies to a second
  column — it is declared next to the column it guards, so the test travels with
  the documentation instead of living in a file that has to name the model
  itself. Keep one assertion per test: `non_negative` lets nulls pass on purpose,
  because "is this column populated" is `not_null`'s job and folding the two
  together makes a failure ambiguous.
- Scenario-specific checks go in singular tests — a SQL query that returns zero rows when
  healthy.
- Parameterize tests via macros so new models inherit the logic automatically rather than
  copying assertions.
- Configure `freshness` per critical source with both thresholds, e.g. warn after 18h,
  error after 26h.

**`freshness` and `loaded_at_field` go under `config:`.** The top-level form is
deprecated as of dbt 1.10 (this project pins 1.10.21). Test arguments go under
`arguments:`, also the 1.10 form — the older inline shape still parses but warns.

```yaml
sources:
  - name: sales
    config:
      loaded_at_field: _loaded_at
      freshness:
        warn_after: {count: 18, period: hour}
        error_after: {count: 26, period: hour}
    tables:
      - name: raw_sales_orders
        columns:
          - name: order_id
            tests: [not_null, unique]
          - name: status
            tests:
              - accepted_values:
                  arguments:
                    values: ['NEW', 'SHIPPED', 'CANCELLED']
```

Set a source-level default and tighten it per table where a table arrives more
often. Base `error_after` on the **agreed delivery SLA**, not on what the
pipeline usually manages — a threshold derived from observed behaviour just
re-encodes the status quo and fires whenever a normal day runs slightly late.
`warn_after` should fire early enough to investigate inside office hours.

`dbt source freshness` silently skips any source without a `freshness` block, so
the check only protects what declares one.

### Severity

The default is `error`. Use `severity: warn` for a test that flags a concern
rather than a defect — the canonical case being a `relationships` test from a
source column into a reference seed, where a new upstream value means the seed
needs updating and the pipeline can legitimately keep running.

```yaml
- relationships:
    arguments:
      to: ref('mdm_product_category_mapping')
      field: category_code
    config:
      severity: warn
```

## Singular tests

Generic tests check that the data has the shape you claim. Singular tests check
that the **arithmetic still works**. They live in `tests/` as a query that
returns zero rows when healthy, and they are named for the thing that must be
true: `assert_<what_must_be_true>.sql`, e.g.
`assert_sales_reconcile_to_order_lines.sql`.

Two are worth writing for a star schema like this one:

- **A reconciliation** between a fact's total and the sum of its lines, within a
  rounding tolerance. This is what catches a `left join` that became an `inner
  join` in a silver model — a change no `unique` or `not_null` test can see,
  because the surviving rows are all individually valid.
- **An SCD2 overlap check**: no entity has two versions valid at the same
  instant. Overlapping validity windows pass every `unique` test and
  double-count every as-was fact.

Scope both so a partial incremental run does not fail them.

## Unit tests

Generic and singular tests run against whatever is in the warehouse. **Unit
tests run against fixtures you write**, so they can cover cases that do not
exist in the data yet — and they run without touching warehouse data at all.

The project's examples live in `models/silver/intermediate/_models.yml`, against
`int_product_category_enriched`:

```yaml
unit_tests:
  - name: int_product_category_enriched_falls_back_when_category_unmapped
    model: int_product_category_enriched
    given:
      - input: ref('stg_sales__products')
        rows:
          - {product_pk: 1, product_id: 'P1', category_code: 'AAA'}
          - {product_pk: 2, product_id: 'P2', category_code: 'ZZZ'}   # no mapping
      - input: ref('stg_mdm__product_category_mapping')
        rows:
          - {product_category_pk: 900, category_code: 'AAA', category_name: 'Widgets'}
    expect:
      rows:
        - {product_pk: 1, product_category_pk: 900, category_name: 'Widgets'}
        - {product_pk: 2, product_category_pk: 0,   category_name: 'Unmapped'}
```

One fixture covers two risks: `P1` matches and must keep its mapped values, `P2`
matches nothing and must **survive the left join** with every fallback applied.
An inner join drops `P2` and the test fails on row count. That is a bug class no
`not_null` or `unique` test can see, because every surviving row is individually
valid — only the missing ones are wrong, and nothing counts the missing ones.

Prefer one fixture that exercises both the matching and non-matching path over
two tests that each do half. A second test asserting the same fallback with
different inputs adds build time and no coverage.

Note the model is a `view`, so no `is_incremental()` override is needed. Unit
testing an `incremental` model additionally requires
`overrides: {macros: {is_incremental: false}}`.

### Fixture values on Fabric (tsql)

dbt writes fixture rows into the generated SQL as literals, so the values have to
be literals **the warehouse dialect accepts** — not just valid YAML.

- **`bit` columns take `1` / `0`, never YAML `true` / `false`.** T-SQL has no
  boolean literal, and dbt renders YAML `true` as the bare token `True`, which
  SQL Server parses as an identifier. The test then fails with
  `Invalid column name 'True'` (42S22) — a database error that looks like a
  column problem rather than a fixture problem.
- `null` is fine and renders as `NULL`.
- Quote dates and timestamps (`'2025-01-15'`); an unquoted date is arithmetic.
- **`rows: []` does not work.** dbt builds an empty fixture with `limit 0`, which
  T-SQL does not support (it uses `TOP`), so an empty input fails with
  `Incorrect syntax near 'limit'` (42000). There is no workaround — express the
  "nothing matches" case with a row that cannot join instead, and if that
  duplicates an existing assertion, don't write the test at all.

The error surfaces as a **Runtime Error on the unit test, which then skips every
downstream node** — in a full build that is one bad fixture turning into ~50
skipped models and tests. Worth running `dbt test --select test_type:unit` on its
own after writing a fixture, rather than discovering it inside a full build.

If a stale `target/` makes a fixture change appear not to take effect, re-run
with `--no-partial-parse`.

Only the columns you name are compared, so a fixture stays readable as the model
grows. Write one when:

- the model has a `case`, a `coalesce`, or a window function **whose edge case
  you had to stop and think about** — that hesitation is the signal. The
  `country_code` → `country_name` mapping above is exactly this: what happens to
  an unmapped code, and to null?
- **you are fixing a bug.** The unit test encodes the broken input and becomes
  the regression guard. Write it before the fix so you can watch it go green.
- the logic is expensive or slow to verify by hand against real data.

Skip them on straight rename-and-cast bronze staging models. There is nothing
there to get wrong that a cast error would not surface immediately.

```sh
dbt test --select test_type:unit
```

Unit tests need no warehouse data, so they are the cheapest tests in CI — but
note that on this project `is_incremental()` models still need a connection to
compile.

## Storing failing rows

`store_failures` is off by default, and should stay off project-wide: enabled
globally it writes one table per test, and a few dozen tests bury the models
they protect.

For a one-off investigation, ask for it on the command line:

```sh
dbt test --select dim_customer --store-failures
```

For a test whose offending rows are *routinely* worth a look — a reconciliation,
or an `accepted_values` on a column that genuinely drifts — turn it on for that
test alone:

```yaml
- accepted_values:
    arguments:
      values: ['NEW', 'SHIPPED', 'CANCELLED']
    config:
      store_failures: true
```

Either way the rows land in a table named for the test, so debugging is a
`select *` rather than a reconstruction of the test's SQL.

## Running tests

| Goal | Command |
|---|---|
| Test a model and everything downstream | `dbt build --select my_model+` |
| Test only what changed (Slim CI) | `dbt build --select state:modified+` |
| Check source freshness | `dbt source freshness` |
| Unit tests only | `dbt test --select test_type:unit` |
| Rerun only failures | `dbt build --select result:fail+ --state <path>` |

`dbt build` interleaves runs and tests in DAG order, so a failing test stops bad data from
reaching children. Prefer it over separate `dbt run` + `dbt test`.

### Where each kind runs

| Stage | What runs |
|---|---|
| Pre-commit (automatic) | Offline hygiene only — whitespace, YAML/JSON validity, merge markers, branch protection. **No dbt, no warehouse connection**, so a commit is never blocked for an unrelated reason. |
| Pre-commit (`--hook-stage manual`) | `dbt parse` and `dbt-bouncer`. Needs `.env` exported; run before pushing. |
| CI (PR and main) | `dbt build --select state:modified+` — generic, singular and unit tests plus contracts, for changed models and everything downstream. Freshness does **not** run in CI. |
| Scheduled production | `dbt source freshness` first, then `dbt build`. Everything else runs inside that build. |

Freshness is deliberately absent from CI: a PR has no control over when
ingestion last ran, so a freshness failure there blocks a merge for a reason
unrelated to the change.

## Debugging a failing test

1. `dbt test --select <test_name> --store-failures` — materialize failing rows to inspect.
2. Check whether the failure is a **data** problem (upstream regression → fix the source or
   add a staging filter) or a **contract** problem (the test encodes an assumption that's no
   longer true → change the test *and* the model description together).
3. Never widen or delete a test to make CI green. If a model is legitimately broken and
   blocking the pipeline, tag it `quarantined` and exclude it via a selector rather than
   weakening the assertion.

## Checklist

- [ ] Every bronze staging model has key `not_null` + `unique`, and `accepted_values` on enums.
- [ ] Every critical source has `freshness` under `config:` with both thresholds, `error_after` set from the SLA.
- [ ] Gold facts have `relationships` tests against their dimensions.
- [ ] Repeated assertions were extracted into `tests/generic/` or a macro.
- [ ] No test restates a type a gold contract already enforces, and no `not_null` sits on a by-design-nullable column.
- [ ] A unit test exists for every `case`/`coalesce`/window edge case that needed thought, and for every bug being fixed.
- [ ] Any test expected to fail routinely carries `severity: warn` rather than training the team to ignore red.
- [ ] Descriptions in `_models.yml` agree with what the tests enforce.
- [ ] `dbt build` is green locally before opening the PR.

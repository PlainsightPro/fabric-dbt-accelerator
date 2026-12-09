---
name: dbt-run-and-selectors
description: >
  Use when choosing or writing dbt run commands, node selection syntax, or
  orchestration config — Slim CI with state:modified, exposure: selectors,
  reusable named selectors in selectors.yml, tag-based cadence separation,
  backfills, and performance/cost tuning of materializations. Applies
  Plainsight's run vocabulary and orchestration conventions.
---

# dbt Runs, Selectors & Orchestration

Source of truth: [`docs/technical-guidelines/dbt/operations-and-testing.md`](../../../docs/technical-guidelines/dbt/operations-and-testing.md)

Keep dbt operations boring. Treat runs as production software pipelines — even when
analysts write the SQL.

## Run vocabulary

- **Development** — local, iterative, fast feedback.
- **Pre-Prod** — automated validation on feature branches or staging datasets.
- **Production** — scheduled jobs that own SLAs and downstream contracts.

## Run types

| Scenario | Trigger | Command | Scope / notes |
|---|---|---|---|
| Local development | Developer CLI / IDE | `dbt build --select my_model+` | Fast feedback on a model plus its dependencies |
| Pull request (Slim CI) | CI runner | `dbt build --select state:modified+` | Touch only changed models + children; upload artifacts for review |
| Scheduled production | Orchestrator | `dbt build --selector full_build --target prod` | The whole project; no cadence tags on this project |
| Backfill / replay | Manual CLI / job | `dbt build --select fact_sales --full-refresh` | Recompute history or recover from an upstream issue |
| Exposure-driven refresh | Downstream refresh dependency | `dbt build --selector sales_dashboard_refresh` | Rebuild only what a report depends on, ahead of its own refresh |

Document selectors, targets, threads, and variables for each scenario so operators rerun
them consistently. Prefer `dbt build` over separate `run` + `test` — it interleaves tests in
DAG order so failures stop bad data reaching children.

## Exposures as selectors

Exposures aren't just documentation. The `exposure:` selector method lets an orchestrator
target exactly the models a downstream consumer needs, instead of a full run or a best-guess tag.

```sh
# rebuild everything upstream of one exposure before its scheduled refresh
dbt build --select +exposure:sales_performance_semantic_model

# dry-run the scope for impact analysis before changing a shared model
dbt list --select +exposure:sales_performance_semantic_model

# which exposures does this model feed? run before merging a rename
dbt ls --select fact_sales+ --resource-type exposure
```

### Naming an exposure

Name it after **the consumer**, not the data or the team: `<subject>_<artifact>`,
lowercase `snake_case`, matching what the thing is actually called in Power BI or
the notebook that holds it.

| Do | Don't |
|---|---|
| `sales_performance_semantic_model` | `gold_sales` (names the data, not the consumer) |
| `customer_churn_analysis` | `powerbi_report_1`, `finance_stuff` |

Include the `type` (`dashboard`, `analysis`, `ml`, `application`) in the metadata
rather than in the name — `..._dashboard_dashboard` is the usual result of
duplicating it. **Names are contracts:** once a selector or a pipeline references
one, renaming it silently breaks that job, so pick the name as carefully as you'd
pick a table name.

## Reusable named selectors

Define selection criteria **once** in `selectors.yml` and reference them by name, so
scheduled jobs and CI stay consistent instead of hardcoding long `--select` strings across
environments.

The project's selectors live in `dbt/selectors.yml`. Each one is a documented,
referenceable name rather than a selection string copy-pasted into a pipeline:

| Selector | Selects | Used by |
|---|---|---|
| `full_build` | the whole project (`default: true`) | `build-dev`, accept and prod deploys |
| `ci_modified` | `state:modified` plus children | slim CI, with `--state --defer --favor-state` |
| `bronze` | `tag:bronze` | ad-hoc ingestion refresh |
| `silver_and_upstream` | `tag:silver` and its parents | ad-hoc |
| `gold_star_schema` | `tag:gold` and its parents | ad-hoc |
| `sales_dashboard_refresh` | the `sales_performance_semantic_model` exposure and its parents | exposure-driven refresh |

A selector definition composes methods, so a selection can be narrowed without a
new tag. `exclude` carves models back out — useful for skipping a known-broken
model so one failure doesn't block a whole build:

```yaml
selectors:
  - name: sales_dashboard_refresh
    description: >
      Everything the sales_performance_semantic_model exposure depends on,
      instead of a full build.
    definition:
      method: exposure
      value: sales_performance_semantic_model
      parents: true
```

Pipelines then call `dbt build --selector <name>`, so changing what a job builds
is a reviewed edit to `selectors.yml` rather than a change to pipeline YAML.

!!! warning "Names are contracts"
    Once orchestrator or CI configs reference an exposure name or selector name, **keep it
    stable**. Renaming one silently breaks a scheduled job.

## Scoping a run: selectors and exposures, not cadence tags

**This project scopes runs with named selectors and exposures.** Tags exist for
layer (`bronze`, `silver`, `gold`, `ads`, `intermediate`) and domain (`sales`,
`hr`, `masterdata`) only — there is deliberately **no cadence tag** such as
`daily` or `weekly`, and scheduled runs use `--selector full_build`.

So when you need to run a subset, reach for these in order:

1. **An existing named selector** in `selectors.yml` — `full_build`,
   `ci_modified`, `bronze`, `silver_and_upstream`, `gold_star_schema`,
   `sales_dashboard_refresh`.
2. **An exposure**, when the subset is defined by who consumes it:
   `--select +exposure:sales_performance_semantic_model`. This is the honest way
   to express "everything that report needs" — a tag is a guess that drifts the
   moment lineage changes.
3. **A new named selector**, if the selection is worth repeating. Add it to
   `selectors.yml` with a description; don't paste a long `--select` string into
   a pipeline.

Layer and domain tags remain the right tool for a *slice* rather than a
schedule — `--select tag:sales` to rebuild one domain, `tag:bronze` to refresh
ingestion-adjacent models.

**If a genuine cadence split is ever needed**, it takes three steps and the third
is the one people miss: give the model its own cadence tag, add a scheduled task
running `--select tag:<cadence>`, **and add `--exclude tag:<cadence>` to the
existing full build**. Without the exclude the model builds twice and nothing
fails — double compute on a `table`, and on an `incremental` two overlapping
merges that can produce a duplicate its grain test already passed.

## Incremental models: filter for late changes, not just new rows

The silver ADS models are `incremental` with `incremental_strategy: merge` on a
`unique_key`. The filter is the part that goes wrong.

The naive high-watermark reads the maximum timestamp back from `{{ this }}`:

```sql
{% if is_incremental() %}
    where updated_at > (select coalesce(max(updated_at), '1900-01-01') from {{ this }})
{% endif %}
```

That is correct **only if a row never changes after the run that first loaded
it**. Where rows do change later — an order whose status moves to `SHIPPED` three
days on — a strict `>` watermark misses the update: the row's `updated_at` may
still predate the watermark set by a *later-created* row in the same batch. The
row is never revisited, no test fails, and the fact quietly disagrees with the
source.

Two fixes, in order of preference:

- **A lookback window.** Re-process a few days either side of the watermark and
  let `merge` deduplicate on `unique_key`. Put the window in a project `var`
  (e.g. `incremental_lookback_days`, default 3) rather than hardcoding it, so it
  is tunable without a model edit. You trade a few days of re-processing for
  catching late changes.

  ```sql
  {% if is_incremental() %}
      where updated_at >= (
          select dateadd(day, -{{ var('incremental_lookback_days', 3) }},
                         coalesce(max(updated_at), '1900-01-01'))
          from {{ this }}
      )
  {% endif %}
  ```

- **`append` is not an option here.** With late-changing rows it produces
  duplicates rather than missing updates — a worse failure, because the grain
  test fails *after* the bad rows are already written.

Changes older than the lookback window need an explicit
`dbt build --select <model> --full-refresh`. Nothing detects them for you, which
is why the window is a stated assumption about the source rather than a default
to leave unexamined.

## Lineage & metadata visibility

- Publish `dbt docs generate` artifacts on every production deployment so the DAG, schema
  catalog, and test results stay current.
- Feed `manifest.json` and `run_results.json` into the data catalog or lineage tooling so
  business users can trace dependencies without reading SQL.

## Trimming source volume in CI: `limit_ci_rows`

A high-volume bronze staging model does not need to read full history on every
PR. `macros/limit_ci_rows.sql` emits a windowing predicate that applies **only on
the `ci` target**, so CI stays fast while dev, accept and prod read everything:

```sql
with source_data as (

    select * from {{ source('sales', 'raw_sales_order_lines') }}
    {{ limit_ci_rows('updated_at', 30) }}

)
```

Use it when adding a staging model over a large source — currently only
`stg_sales__order_lines` does. Two cautions:

- **Put it in bronze, in the import CTE, and nowhere else.** Downstream models
  inherit the trim through the DAG; a second filter in silver just makes the
  effective window unclear.
- **It changes what CI validates.** A row-count or reconciliation test that
  assumes full history will behave differently in CI than in production. Scope
  such tests to the window, or accept that CI only proves the transformation
  shape and not the totals.

## Performance & cost

- Prefer incremental models for large tables; verify `is_incremental()` filters actually
  limit processing to new partitions.
- Profile slow queries against the warehouse query plan and refactor heavy constructs
  (e.g. `COUNT DISTINCT`) into pre-aggregations.
- Revisit materializations periodically. Intermediate models default to `view`, which is
  free to store but re-runs its work on every read — promoting one that several gold models
  scan repeatedly to `table` or `incremental` can cut both runtime and spend.

## Checklist

- [ ] The command matches the scenario in the run-types table — no ad-hoc full `dbt build` in CI.
- [ ] Repeated `--select` strings were promoted into a named selector in `selectors.yml`.
- [ ] Scheduled jobs reference selector names, not inline selection syntax.
- [ ] Exposure and selector names referenced by orchestrators were not renamed.
- [ ] Backfills pass their window via `--vars`, not by editing the model.
- [ ] Incremental models were checked for a working `is_incremental()` filter.
- [ ] An incremental model whose source rows change after creation has a lookback
      window, not a bare `>` high-watermark.
- [ ] A new cadence tag got all three steps — including `--exclude` on the daily
      build, so nothing builds twice.
